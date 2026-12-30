import Fuse
import Fuse.Provider
import Fuse.Mem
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

-- DYN1 ------------------------------------------------------------------------------------------

def dyn1Scope : UserScope := { uid := 1000, gid := 2000 }

def dyn1Group : CheckGroup :=
  let scopeA := dyn1Scope
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeEntry : Entry := { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let aV1 : Entry :=
    { path := ["store", "a"], kind := .backing 11, attr := backingAttr 11 100 10,
      contentVersion := 1 }
  let aV2 : Entry :=
    { path := ["store", "a"], kind := .backing 11, attr := backingAttr 11 101 10,
      contentVersion := 2 }
  let bV2 : Entry :=
    { path := ["store", "b"], kind := .backing 12, attr := backingAttr 12 200 11,
      contentVersion := 2 }
  let newEntry : Entry :=
    { path := ["store", "new"], kind := .backing 13, attr := backingAttr 13 300 12,
      contentVersion := 1 }
  let state0 := putBaseEntry ({} : State) rootEntry
  let state1 := putBaseEntry state0 storeEntry
  let state2 := putBaseEntry state1 aV1
  let state := putBaseEntry state2 bV2
  let desired : State :=
    { baseEntries := [rootEntry, storeEntry, aV2, newEntry] }
  let snap := Snapshot.ofState state scopeA 10
  let (snapUnchanged, reportUnchanged) := Snapshot.refresh snap state
  let expectedUnchangedReport : RefreshReport :=
    { generation := 10, changed := [], removed := [], rebuiltDirectories := 0,
      copiedEntries := 0, invalidatedCache := [] }
  let (snapNext, reportNext) := Snapshot.refresh snap desired
  let (newA?, _) := Snapshot.lookup snapNext ["store", "a"]
  let (newNew?, _) := Snapshot.lookup snapNext ["store", "new"]
  let (newB?, _) := Snapshot.lookup snapNext ["store", "b"]
  let (newCVa?, _) := Snapshot.contentVersion? snapNext ["store", "a"]
  let (oldA?, _) := Snapshot.lookup snap ["store", "a"]
  let (oldB?, _) := Snapshot.lookup snap ["store", "b"]
  let cases : List CheckCase :=
    [ checkBool "unchanged refresh returns input snapshot" (snapUnchanged == snap)
    , checkEq "unchanged refresh generation remains 10" (10 : UInt64) snapUnchanged.generation
    , checkEq "unchanged refresh report is empty at generation 10" expectedUnchangedReport
        reportUnchanged
    , checkEq "changed refresh generation advances to 11" (11 : UInt64) reportNext.generation
    , checkEq "changed refresh lists added and changed paths in order"
        ([["store", "a"], ["store", "new"]] : List Path) reportNext.changed
    , checkEq "changed refresh lists removed path" ([["store", "b"]] : List Path)
        reportNext.removed
    , checkEq "changed refresh reports no invalidated cache" ([] : List Path)
        reportNext.invalidatedCache
    , checkBool "changed refresh rebuilds at least one directory"
        (reportNext.rebuiltDirectories > 0)
    , checkBool "changed refresh copies at least one child slot"
        (reportNext.copiedEntries > 0)
    , checkEq "new snapshot generation advances to 11" (11 : UInt64) snapNext.generation
    , checkEq "new lookup binds changed entry content version 2" (some aV2) newA?
    , checkEq "new lookup binds added entry" (some newEntry) newNew?
    , checkEq "new lookup removed path is none" (none : Option Entry) newB?
    , checkEq "new contentVersion reports 2" (some (2 : UInt64)) newCVa?
    , checkEq "old snapshot retains changed entry version 1" (some aV1) oldA?
    , checkEq "old snapshot retains removed entry version 2" (some bV2) oldB?
    ]
  { name := "DYN1", cases := cases }

-- DYN5 ------------------------------------------------------------------------------------------

def dyn5Group : CheckGroup :=
  let state := dyn4State
  let totalEntries := state.baseEntries.length
  let originalLeaf := leafEntry 7 33
  let changedLeaf : Entry := { originalLeaf with contentVersion := 99 }
  let desiredLeaves : List Entry :=
    (List.range 16).flatMap fun i =>
      (List.range 64).map fun j =>
        if i == 7 && j == 33 then changedLeaf else leafEntry i j
  let desired : State :=
    { baseEntries := (List.range 16).map dirEntry ++ desiredLeaves }
  let snap := Snapshot.ofState state dyn4Scope 7
  let (snapUnchanged, reportUnchanged) := Snapshot.refresh snap state
  let expectedUnchangedReport : RefreshReport := { generation := 7 }
  let (snapNext, reportNext) := Snapshot.refresh snap desired
  let (newChanged?, _) := Snapshot.lookup snapNext ["d7", "e33"]
  let (oldChanged?, _) := Snapshot.lookup snap ["d7", "e33"]
  let (newUntouched?, _) := Snapshot.lookup snapNext ["d0", "e0"]
  let cases : List CheckCase :=
    [ checkEq "state entry count binds 16*(1+64)" (1040 : Nat) totalEntries
    , checkBool "unchanged refresh returns input snapshot" (snapUnchanged == snap)
    , checkEq "unchanged refresh generation remains 7" (7 : UInt64) snapUnchanged.generation
    , checkEq "unchanged refresh report is empty at generation 7" expectedUnchangedReport
        reportUnchanged
    , checkEq "single-path refresh generation advances to 8" (8 : UInt64)
        reportNext.generation
    , checkEq "single-path refresh lists changed leaf" ([["d7", "e33"]] : List Path)
        reportNext.changed
    , checkEq "single-path refresh lists no removed path" ([] : List Path)
        reportNext.removed
    , checkEq "single-path refresh rebuilds only ancestors" (2 : Nat)
        reportNext.rebuiltDirectories
    , checkEq "single-path refresh copies ancestor child slots" (80 : Nat)
        reportNext.copiedEntries
    , checkBool "single-path refresh copies far below state size"
        (reportNext.copiedEntries * 8 < totalEntries)
    , checkEq "new lookup binds changed leaf version 99" (some changedLeaf) newChanged?
    , checkEq "old lookup retains leaf version 34" (some originalLeaf) oldChanged?
    , checkEq "new lookup still finds untouched leaf" (some (leafEntry 0 0)) newUntouched?
    ]
  { name := "DYN5", cases := cases }

-- DYN19 -----------------------------------------------------------------------------------------

/-- A refresh with many changes must install the same index as a snapshot built from scratch, and
rebuild each affected directory once however many of its children change. -/
def dyn19Group : CheckGroup :=
  let dir (path : Path) : Entry := { path := path, kind := .directory, attr := dirAttr 1 1 }
  let file (path : Path) (version : UInt64) : Entry :=
    { path := path, kind := .backing 1, attr := backingAttr 1 10 10, contentVersion := version }
  let state (entries : List Entry) : State := { baseEntries := entries }
  let old := state
    [ dir ["a"], file ["a", "drop"] 1, file ["a", "keep"] 1, file ["a", "swap"] 1,
      dir ["gone"], dir ["gone", "sub"], file ["gone", "sub", "f"] 1,
      file ["implied", "deep", "f"] 1, dir ["same"], file ["same", "f"] 1, dir ["top"],
      file ["top", "f"] 1 ]
  let new := state
    [ file ["a", "first"] 1, dir ["a"], file ["a", "keep"] 1, file ["a", "swap"] 2,
      file ["a", "zlast", "deep", "f"] 1, file ["b", "f"] 1, dir ["same"], file ["same", "f"] 1,
      file ["top", "f"] 1, file ["top", "g"] 1 ]
  let agrees (source target : State) : Bool :=
    (Snapshot.refresh (Snapshot.ofState source dyn4Scope 1) target).1 ==
      Snapshot.ofState target dyn4Scope 2
  let count := 20000
  let large := state (dir ["d"] :: (List.range count).flatMap fun i =>
    [dir ["d", s!"n{i}"], file ["d", s!"n{i}", "f"] 1])
  let (_, grown) := Snapshot.refresh (Snapshot.ofState (state [dir ["d"]]) dyn4Scope 1) large
  let cases : List CheckCase :=
    [ checkBool "mixed refresh equals rebuilt snapshot" (agrees old new)
    , checkBool "reverse refresh equals rebuilt snapshot" (agrees new old)
    , checkBool "refresh from empty equals rebuilt snapshot" (agrees (state []) new)
    , checkBool "refresh to empty equals rebuilt snapshot" (agrees new (state []))
    , checkBool "large refresh equals rebuilt snapshot"
        (agrees (state [dir ["d"]]) large && agrees large (state [dir ["d"]]))
    , checkBool "inserted entries equal rebuilt snapshot"
        (Snapshot.insertEntries (Snapshot.ofState old dyn4Scope 1)
            [file ["top", "new", "g"] 1, file ["a", "swap"] 2] ==
          Snapshot.ofState (state (file ["top", "new", "g"] 1 :: old.baseEntries.map fun entry =>
            if entry.path == ["a", "swap"] then file ["a", "swap"] 2 else entry)) dyn4Scope 1)
    , checkEq "large refresh rebuilds each directory once" (count + 2)
        grown.rebuiltDirectories
    , checkEq "large refresh copies only existing children" (1 : Nat) grown.copiedEntries ]
  { name := "DYN19", cases := cases }

-- DYN8 ------------------------------------------------------------------------------------------

def dyn8ScopeA : UserScope := { uid := 1000, gid := 2000 }
def dyn8ScopeB : UserScope := { uid := 1001, gid := 2001 }

def dyn8Group : CheckGroup :=
  let scopeA := dyn8ScopeA
  let scopeB := dyn8ScopeB
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeEntry : Entry := { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let otherEntry : Entry := { path := ["other"], kind := .directory, attr := dirAttr 20 3 }
  let aV1 : Entry :=
    { path := ["store", "a"], kind := .backing 11, attr := backingAttr 11 100 10,
      contentVersion := 1 }
  let bV1 : Entry :=
    { path := ["store", "b"], kind := .backing 12, attr := backingAttr 12 100 10,
      contentVersion := 1 }
  let cV1 : Entry :=
    { path := ["store", "c"], kind := .backing 13, attr := backingAttr 13 100 10,
      contentVersion := 1 }
  let xV1 : Entry :=
    { path := ["other", "x"], kind := .backing 21, attr := backingAttr 21 100 10,
      contentVersion := 1 }
  let aV2 : Entry := { aV1 with contentVersion := 2 }
  let state0 := putBaseEntry ({} : State) rootEntry
  let state1 := putBaseEntry state0 storeEntry
  let state2 := putBaseEntry state1 otherEntry
  let state3 := putBaseEntry state2 aV1
  let state4 := putBaseEntry state3 bV1
  let state5 := putBaseEntry state4 cV1
  let stateCore := putBaseEntry state5 xV1
  let cachedPaths : List Path :=
    [["store", "a"], ["store", "b"], ["store", "c"], ["other", "x"]]
  let stateCachedA :=
    cachedPaths.foldl (fun s path => markCached s scopeA path 1) stateCore
  let stateCached :=
    cachedPaths.foldl (fun s path => markCached s scopeB path 1) stateCachedA
  let desired : State :=
    { baseEntries := [rootEntry, storeEntry, otherEntry, aV2, cV1, xV1] }
  let snapA := Snapshot.ofState stateCached scopeA 5
  let snapB := Snapshot.ofState stateCached scopeB 5
  let (snapA1, reportA) := Snapshot.refresh snapA desired
  let (snapB1, _) := Snapshot.refresh snapB desired
  let cases : List CheckCase :=
    [ checkEq "refresh A generation advances to 6" (6 : UInt64) reportA.generation
    , checkEq "refresh A lists changed path" ([["store", "a"]] : List Path) reportA.changed
    , checkEq "refresh A lists removed path" ([["store", "b"]] : List Path) reportA.removed
    , checkEq "refresh A invalidates cache for changed and removed paths"
        ([["store", "a"], ["store", "b"]] : List Path) reportA.invalidatedCache
    , checkEq "refreshed A drops changed path cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 ["store", "a"])
    , checkEq "refreshed A drops removed path cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 ["store", "b"])
    , checkEq "refreshed A retains unrelated store cache"
        (some ({ scope := scopeA, path := ["store", "c"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapA1 ["store", "c"])
    , checkEq "refreshed A retains other directory path cache"
        (some ({ scope := scopeA, path := ["other", "x"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapA1 ["other", "x"])
    , checkBool "refreshing A leaves snapshot B equal to pre-refresh value"
        (snapB == Snapshot.ofState stateCached scopeB 5)
    , checkEq "snapshot B caches store a"
        (some ({ scope := scopeB, path := ["store", "a"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB ["store", "a"])
    , checkEq "snapshot B caches store b"
        (some ({ scope := scopeB, path := ["store", "b"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB ["store", "b"])
    , checkEq "snapshot B caches store c"
        (some ({ scope := scopeB, path := ["store", "c"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB ["store", "c"])
    , checkEq "snapshot B caches other x"
        (some ({ scope := scopeB, path := ["other", "x"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB ["other", "x"])
    , checkEq "refreshed B drops changed path cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapB1 ["store", "a"])
    , checkEq "refreshed B drops removed path cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapB1 ["store", "b"])
    , checkEq "refreshed B retains unrelated store cache"
        (some ({ scope := scopeB, path := ["store", "c"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB1 ["store", "c"])
    , checkEq "refreshed B retains other path cache"
        (some ({ scope := scopeB, path := ["other", "x"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapB1 ["other", "x"])
    , checkEq "refreshing B leaves refreshed A cache unchanged"
        (some ({ scope := scopeA, path := ["store", "c"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapA1 ["store", "c"])
    , checkEq "refreshing B leaves refreshed A other path cache unchanged"
        (some ({ scope := scopeA, path := ["other", "x"], version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapA1 ["other", "x"])
    ]
  { name := "DYN8", cases := cases }

-- DYN9 ------------------------------------------------------------------------------------------

def dyn9Scope : UserScope := { uid := 1000, gid := 2000 }

def dyn9Group : CheckGroup :=
  let scopeA := dyn9Scope
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeEntry : Entry := { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let aAttr := backingAttr 11 100 10
  let aV7 : Entry :=
    { path := ["store", "a"], kind := .backing 11, attr := aAttr, contentVersion := 7 }
  let aV8 : Entry := { aV7 with contentVersion := 8 }
  let bAttr := backingAttr 12 50 11
  let bV3 : Entry :=
    { path := ["store", "b"], kind := .backing 12, attr := bAttr, contentVersion := 3 }
  let state0 := putBaseEntry ({} : State) rootEntry
  let state1 := putBaseEntry state0 storeEntry
  let state2 := putBaseEntry state1 aV7
  let state := putBaseEntry state2 bV3
  let desired : State :=
    { baseEntries := [rootEntry, storeEntry, aV8, bV3] }
  let snap0 := Snapshot.ofState state scopeA 5
  let (snapStale, acceptedStale) := Snapshot.fillCache snap0 4 ["store", "a"] 7
  let (snapA, acceptedA) := Snapshot.fillCache snapStale 5 ["store", "a"] 7
  let (snapAB, acceptedB) := Snapshot.fillCache snapA 5 ["store", "b"] 99
  let (resolveA, _) := Snapshot.resolve snapAB ["store", "a"]
  let (resolveB, _) := Snapshot.resolve snapAB ["store", "b"]
  let resolveAExpected : Resolution :=
    .found
      { kind := .backing 11, attr := aAttr, openPolicy := .mode }
      .none
  let resolveBExpected : Resolution :=
    .found
      { kind := .backing 12, attr := bAttr, openPolicy := .mode }
      (.fetchBacking ["store", "b"] 12 50)
  let (snapR, _) := Snapshot.refresh snapAB desired
  let (snapRStale, acceptedRStale) := Snapshot.fillCache snapR 5 ["store", "a"] 8
  let (snapR2, acceptedR2) := Snapshot.fillCache snapRStale 6 ["store", "a"] 8
  let (resolveR2, _) := Snapshot.resolve snapR2 ["store", "a"]
  let resolveR2Expected : Resolution :=
    .found
      { kind := .backing 11, attr := aAttr, openPolicy := .mode }
      .none
  let cases : List CheckCase :=
    [ checkEq "stale generation 4 fill rejected" false acceptedStale
    , checkBool "stale generation 4 fill returns input snapshot" (snapStale == snap0)
    , checkEq "stale generation 4 fill leaves cache empty" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapStale ["store", "a"])
    , checkEq "current generation 5 fill accepted" true acceptedA
    , checkEq "accepted fill binds scope path version and generation"
        (some ({ scope := scopeA, path := ["store", "a"], version := 7,
                 generation := 5 } : CacheEntry))
        (Snapshot.cacheEntry? snapA ["store", "a"])
    , checkEq "matching version cache resolves with hit miss" resolveAExpected resolveA
    , checkEq "version 99 fill accepted" true acceptedB
    , checkEq "mismatched version cache resolves as backing miss" resolveBExpected resolveB
    , checkEq "refresh advances to generation 6" (6 : UInt64) snapR.generation
    , checkEq "refresh drops changed path cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapR ["store", "a"])
    , checkEq "stale generation 5 fill rejected after refresh" false acceptedRStale
    , checkBool "stale generation 5 fill returns generation 6 snapshot unchanged"
        (snapRStale == snapR)
    , checkEq "stale fill does not resurrect cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapRStale ["store", "a"])
    , checkEq "generation 6 fill accepted" true acceptedR2
    , checkEq "generation 6 fill binds refreshed version and generation"
        (some ({ scope := scopeA, path := ["store", "a"], version := 8,
                 generation := 6 } : CacheEntry))
        (Snapshot.cacheEntry? snapR2 ["store", "a"])
    , checkEq "refreshed content version cache resolves with hit miss" resolveR2Expected
        resolveR2
    ]
  { name := "DYN9", cases := cases }

-- DYN10 -----------------------------------------------------------------------------------------

def dyn10ScopeA : UserScope := { uid := 1000, gid := 2000 }
def dyn10ScopeB : UserScope := { uid := 1001, gid := 2001 }

def dyn10Group : CheckGroup :=
  let scopeA := dyn10ScopeA
  let scopeB := dyn10ScopeB
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeEntry : Entry := { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let fEntry : Entry :=
    { path := ["store", "f"], kind := .backing 21, attr := backingAttr 21 100 10,
      contentVersion := 1 }
  let meta4 : Metadata := { version := 4, entries := [("zeta", "z"), ("alpha", "a")] }
  let meta4Reordered : Metadata :=
    { version := 4, entries := [("alpha", "a"), ("zeta", "z")] }
  let meta5 : Metadata := { version := 5, entries := [("alpha", "a2"), ("zeta", "z")] }
  let meta5Reordered : Metadata :=
    { version := 5, entries := [("zeta", "z"), ("alpha", "a2")] }
  let metaB : Metadata := { version := 9, entries := [("beta", "b")] }
  let state0 := putBaseEntry ({} : State) rootEntry
  let state1 := putBaseEntry state0 storeEntry
  let state2 := putBaseEntry state1 fEntry
  let state3 := putMetadata state2 scopeA ["store"] meta4
  let state4 := putMetadata state3 scopeB ["store"] metaB
  let state5 := markCached state4 scopeA ["store", metadataFileName] 4
  let stateCached := markCached state5 scopeB ["store", metadataFileName] 9
  let desired := putMetadata stateCached scopeA ["store"] meta5
  let snapA := Snapshot.ofState stateCached scopeA 5
  let snapB := Snapshot.ofState stateCached scopeB 5
  let render4 := Metadata.renderJson meta4
  let render4Reordered := Metadata.renderJson meta4Reordered
  let render5 := Metadata.renderJson meta5
  let render5Reordered := Metadata.renderJson meta5Reordered
  let renderB := Metadata.renderJson metaB
  let metaPath : Path := ["store", metadataFileName]
  let metaContent4 : VirtualContent := { version := 4, data := render4 }
  let metaAttrA4 : NodeAttr :=
    { ino := 0, size := metaContent4.size, mode := 0x124, nlink := 1,
      uid := scopeA.uid, gid := scopeA.gid, mtime := 4, mtimeNsec := 0 }
  let resolveA4Expected : Resolution :=
    .found
      { kind := .virtual metaContent4, attr := metaAttrA4, openPolicy := .mode }
      .none
  let metaContentB : VirtualContent := { version := 9, data := renderB }
  let metaAttrB : NodeAttr :=
    { ino := 0, size := metaContentB.size, mode := 0x124, nlink := 1,
      uid := scopeB.uid, gid := scopeB.gid, mtime := 9, mtimeNsec := 0 }
  let resolveBExpected : Resolution :=
    .found
      { kind := .virtual metaContentB, attr := metaAttrB, openPolicy := .mode }
      .none
  let (resolveA0, _) := Snapshot.resolve snapA metaPath
  let (resolveB0, _) := Snapshot.resolve snapB metaPath
  let (cvA0?, _) := Snapshot.contentVersion? snapA metaPath
  let (cvB0?, _) := Snapshot.contentVersion? snapB metaPath
  let (snapA1, reportA) := Snapshot.refresh snapA desired
  let expectedReportA : RefreshReport :=
    { generation := 6, changed := [metaPath], removed := [], rebuiltDirectories := 0,
      copiedEntries := 0, invalidatedCache := [metaPath] }
  let metaContent5 : VirtualContent := { version := 5, data := render5 }
  let metaAttrA5 : NodeAttr :=
    { ino := 0, size := metaContent5.size, mode := 0x124, nlink := 1,
      uid := scopeA.uid, gid := scopeA.gid, mtime := 5, mtimeNsec := 0 }
  let resolveA5Expected : Resolution :=
    .found
      { kind := .virtual metaContent5, attr := metaAttrA5, openPolicy := .mode }
      (.generateMetadata scopeA ["store"])
  let (resolveA1, _) := Snapshot.resolve snapA1 metaPath
  let (resolveAOld, _) := Snapshot.resolve snapA metaPath
  let (cvA1?, _) := Snapshot.contentVersion? snapA1 metaPath
  let (cvAOld?, _) := Snapshot.contentVersion? snapA metaPath
  let (resolveBAfter, _) := Snapshot.resolve snapB metaPath
  let (cvBAfter?, _) := Snapshot.contentVersion? snapB metaPath
  let cases : List CheckCase :=
    [ checkBool "render version 4 is independent of entry order"
        (render4 == render4Reordered)
    , checkBool "render version 5 is independent of entry order"
        (render5 == render5Reordered)
    , checkBool "render differs between metadata versions" (render4 != render5)
    , checkEq "initial A metadata resolves version 4 exact resolution" resolveA4Expected
        resolveA0
    , checkEq "initial A metadata content version is 4" (some (4 : UInt64)) cvA0?
    , checkEq "initial B metadata resolves version 9 exact resolution" resolveBExpected
        resolveB0
    , checkEq "initial B metadata content version is 9" (some (9 : UInt64)) cvB0?
    , checkEq "refresh A report binds generation changed and invalidation"
        expectedReportA reportA
    , checkEq "refreshed A drops metadata cache entry" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 metaPath)
    , checkEq "refreshed A metadata content version is 5" (some (5 : UInt64)) cvA1?
    , checkEq "refreshed A metadata resolves version 5 and requires regeneration"
        resolveA5Expected resolveA1
    , checkEq "old A metadata content version remains 4" (some (4 : UInt64)) cvAOld?
    , checkEq "old A metadata still resolves version 4 content" resolveA4Expected resolveAOld
    , checkEq "snapshot B metadata content version remains 9" (some (9 : UInt64)) cvBAfter?
    , checkEq "snapshot B metadata resolves version 9 exact resolution" resolveBExpected
        resolveBAfter
    , checkEq "snapshot B metadata cache entry intact"
        (some ({ scope := scopeB, path := metaPath, version := 9 } : CacheEntry))
        (Snapshot.cacheEntry? snapB metaPath)
    ]
  { name := "DYN10", cases := cases }

-- DYN2–DYN11 Mem/session helpers -----------------------------------------------------------------

def checkBytesEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    { label, passed := true, detail := "" }
  else
    { label, passed := false
      detail := s!"expected {repr expected.toList}, observed {repr observed.toList}" }

def memHeader (unique nodeid : UInt64) (uid gid : UInt32) : InHeader :=
  { len := 0, opcode := 0, unique := unique, nodeid := nodeid, uid := uid, gid := gid,
    pid := 1234, totalExtlen := 0, padding := 0 }

def initRequest (unique : UInt64) : Request :=
  { header := memHeader unique 0 0 0,
    body := .init { major := 7, minor := 50, maxReadahead := 0, flags := Fuse.setxattrExt, flags2 := 0 } }

def lookupRequest (unique nodeid : UInt64) (uid gid : UInt32) (name : String) : Request :=
  { header := memHeader unique nodeid uid gid, body := .lookup name.toUTF8 }

def getattrRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .getattr { getattrFlags := 0, dummy := 0, fh := 0 } }

def openRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .open { flags := 0, openFlags := 0 } }

def readRequest (unique fh offset : UInt64) (size : UInt32) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.read
      { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } }

def releaseRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 } }

def opendirRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .opendir { flags := 0, openFlags := 0 } }

def readdirRequest (unique fh offset : UInt64) (size : UInt32) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.readdir
      { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } }

def accessRequest (unique nodeid : UInt64) (uid gid mask : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .access { mask := mask, padding := 0 } }

def outHeaderChecks (label : String) (unique : UInt64) (expectedLen : Nat)
    (result : Except Errno Reply) : List CheckCase :=
  let bytes := Fuse.encodeReply unique result
  match Fuse.decodeOutHeader bytes with
  | .ok header =>
    let expectedError : Int32 :=
      match result with
      | .ok _ => 0
      | .error errno => errno.toInt32
    [ checkEq s!"{label} out header unique" unique header.unique
    , checkEq s!"{label} out header error" expectedError header.error
    , checkEq s!"{label} out header len" (UInt32.ofNat expectedLen) header.len
    , checkEq s!"{label} encoded reply size binds header len" expectedLen bytes.size
    ]
  | .error err =>
    [ failCase s!"{label} out header"
        s!"expected decodable out header, observed {repr err}" ]

structure InitRun where
  session : Fuse.Session.State
  result : Except Errno Reply
  checks : List CheckCase

def driveInit (request : Request) : InitRun :=
  let step := Fuse.Session.onMessage
    (Fuse.Session.init { supportedFlags := Fuse.setxattrExt })
    (Fuse.encodeRequest request)
  match step.actions with
  | [Fuse.Session.Action.reply unique result] =>
    let actionChecks : List CheckCase :=
      [ checkEq "INIT reply action binds unique and result"
          [Fuse.Session.Action.reply request.header.unique result] step.actions
      , checkEq "INIT phase initialized" Fuse.Session.Phase.initialized
          (Fuse.Session.phase step.state)
      , checkEq "INIT pending uniques empty" ([] : List UInt64)
          (Fuse.Session.pendingUniques step.state)
      , checkEq "INIT reply unique binds request unique" request.header.unique unique
      ]
    let payloadChecks : List CheckCase :=
      match result with
      | .ok (.init out) =>
        [ checkEq "INIT negotiated major binds kernel version" Fuse.kernelVersion out.major
        , checkEq "INIT negotiated minor binds requested minor"
            (min (50 : UInt32) Fuse.kernelMinorVersion) out.minor
        ]
      | .ok other =>
        [ failCase "INIT reply payload" s!"expected init reply, observed {repr other}" ]
      | .error errno =>
        [ failCase "INIT reply payload" s!"expected init reply, observed error {repr errno}" ]
    { session := step.state
      result := result
      checks := actionChecks ++ payloadChecks
        ++ outHeaderChecks "INIT" unique (Fuse.outHeaderSize + Fuse.initOutSize) result }
  | other =>
    { session := step.state
      result := .error .inval
      checks := [ failCase "INIT reply action"
          s!"expected one reply action, observed {repr other}" ] }

structure KernelRun where
  session : Fuse.Session.State
  mem : Fuse.Mem.State
  result : Except Errno Reply
  checks : List CheckCase

def decodedRequestOf (request : Request) : Request :=
  match Fuse.decodeRequest (Fuse.encodeRequest request) Fuse.setxattrExt with
  | .ok parsed => parsed
  | .error _ => request

def driveRequest (sess : Fuse.Session.State) (mem : Fuse.Mem.State)
    (request : Request) : KernelRun :=
  let expectedRequest := decodedRequestOf request
  let dispatchStep := Fuse.Session.onMessage sess (Fuse.encodeRequest request)
  let (mem', result) := Fuse.Mem.handleRequest mem expectedRequest
  let replyStep := Fuse.Session.onReply dispatchStep.state
    expectedRequest.header.unique result
  let dispatchChecks : List CheckCase :=
    [ checkEq s!"request {request.header.unique} dispatches decoded request"
        [Fuse.Session.Action.dispatch expectedRequest] dispatchStep.actions
    ]
  let replyChecks : List CheckCase :=
    [ checkEq s!"reply {request.header.unique} binds unique and result"
        [Fuse.Session.Action.reply expectedRequest.header.unique result] replyStep.actions
    ]
  { session := replyStep.state
    mem := mem'
    result := result
    checks := dispatchChecks ++ replyChecks }

def replyEntry? (result : Except Errno Reply) : Option EntryOut :=
  match result with
  | .ok (.entry entry) => some entry
  | _ => none

def replyAttr? (result : Except Errno Reply) : Option AttrOut :=
  match result with
  | .ok (.attr attr) => some attr
  | _ => none

def replyOpen? (result : Except Errno Reply) : Option OpenOut :=
  match result with
  | .ok (.open openOut) => some openOut
  | _ => none

def replyData? (result : Except Errno Reply) : Option ByteArray :=
  match result with
  | .ok (.data bytes) => some bytes
  | _ => none

def replyDirectory? (result : Except Errno Reply) : Option (List Dirent) :=
  match result with
  | .ok (.directory entries) => some entries
  | _ => none

def entryNodeIdOf (result : Except Errno Reply) : UInt64 :=
  match replyEntry? result with
  | some entry => entry.nodeid
  | none => 0

def openFhOf (result : Except Errno Reply) : UInt64 :=
  match replyOpen? result with
  | some openOut => openOut.fh
  | none => 0

def dataBytesOf (result : Except Errno Reply) : ByteArray :=
  (replyData? result).getD (ByteArray.mk #[])

def okEntryChecks (label : String) (result : Except Errno Reply)
    (f : EntryOut → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.entry entry) => f entry
  | other =>
    [ failCase s!"{label} entry reply"
        s!"expected ok entry reply, observed {repr other}" ]

def okAttrChecks (label : String) (result : Except Errno Reply)
    (f : AttrOut → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.attr attr) => f attr
  | other =>
    [ failCase s!"{label} attr reply"
        s!"expected ok attr reply, observed {repr other}" ]

def okOpenChecks (label : String) (result : Except Errno Reply)
    (f : OpenOut → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.open openOut) => f openOut
  | other =>
    [ failCase s!"{label} open reply"
        s!"expected ok open reply, observed {repr other}" ]

def okDataChecks (label : String) (result : Except Errno Reply)
    (f : ByteArray → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.data bytes) => f bytes
  | other =>
    [ failCase s!"{label} data reply"
        s!"expected ok data reply, observed {repr other}" ]

def okDirectoryChecks (label : String) (result : Except Errno Reply)
    (f : List Dirent → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.directory entries) => f entries
  | other =>
    [ failCase s!"{label} directory reply"
        s!"expected ok directory reply, observed {repr other}" ]

def okEmptyChecks (label : String) (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .ok reply => [ checkEq s!"{label} reply binds empty" Reply.empty reply ]
  | .error errno =>
    [ failCase s!"{label} reply" s!"expected ok empty reply, observed error {repr errno}" ]

def errorReplyChecks (label : String) (expected : Errno)
    (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .error errno => [ checkEq s!"{label} error binds errno" expected errno ]
  | .ok reply =>
    [ failCase s!"{label} error reply"
        s!"expected error {repr expected}, observed ok {repr reply}" ]

def direntNames (entries : List Dirent) : List String :=
  entries.map (fun entry => (String.fromUTF8? entry.name).getD "")

def isErrorResult (result : Except Errno Reply) (expected : Errno) : Bool :=
  match result with
  | .error errno => errno == expected
  | _ => false

def isOkEmpty (result : Except Errno Reply) : Bool :=
  match result with
  | .ok .empty => true
  | _ => false

def checkDataEq (label : String) (expected : ByteArray)
    (result : Except Errno Reply) : CheckCase :=
  match replyData? result with
  | some bytes => checkBytesEq label expected bytes
  | none => failCase label "expected data reply, observed non-data reply"

def memFoundNode? : Fuse.Mem.ResolveResult → Option Node
  | .found node _ => some node
  | _ => none

def memResultMiss? : Fuse.Mem.ResolveResult → Option CacheMissAction
  | .found _ miss => some miss
  | _ => none

def memRootEntry : Entry :=
  { path := [], kind := .directory, openPolicy := .mode,
    attr := { ino := 1, size := 0, mode := 0x1ed, nlink := 2, uid := 0, gid := 0,
              mtime := 0, mtimeNsec := 0 } }

-- DYN2 ------------------------------------------------------------------------------------------

def dyn2ScopeA : UserScope := { uid := 1000, gid := 2000 }
def dyn2ScopeB : UserScope := { uid := 1001, gid := 2001 }

def dyn2Group : CheckGroup :=
  let scopeA := dyn2ScopeA
  let scopeB := dyn2ScopeB
  let storeEntry : Entry :=
    { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let noteV1Content : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let noteV1Attr := backingAttr 11 3 13
  let noteV1 : Entry :=
    { path := ["store", "note"], kind := .virtual noteV1Content, attr := noteV1Attr }
  let noteV2Content : VirtualContent := { version := 2, data := bytesOf [4, 5] }
  let noteV2Attr := backingAttr 12 2 14
  let noteV2 : Entry :=
    { path := ["store", "note"], kind := .virtual noteV2Content, attr := noteV2Attr }
  let newTxtEntry : Entry :=
    { path := ["store", "new.txt"], kind := .backing 30, attr := backingAttr 30 0 15,
      contentVersion := 1 }
  let noteV3Content : VirtualContent := { version := 3, data := bytesOf [6] }
  let noteV3Attr := backingAttr 13 1 15
  let noteV3 : Entry :=
    { path := ["store", "note"], kind := .virtual noteV3Content, attr := noteV3Attr }
  let stateV1 := Fuse.Mem.putBaseEntry
    (Fuse.Mem.putBaseEntry Fuse.Mem.empty storeEntry) noteV1
  let providerV2 : Fuse.Provider.State :=
    let s0 := putBaseEntry ({} : Fuse.Provider.State) memRootEntry
    let s1 := putBaseEntry s0 storeEntry
    let s2 := putBaseEntry s1 noteV2
    putBaseEntry s2 newTxtEntry
  let providerV3 : Fuse.Provider.State :=
    let s0 := putBaseEntry ({} : Fuse.Provider.State) memRootEntry
    let s1 := putBaseEntry s0 storeEntry
    let s2 := putBaseEntry s1 noteV3
    putBaseEntry s2 newTxtEntry
  let snapV2 := Snapshot.ofState providerV2 scopeA 3
  let stateInstalled := Fuse.Mem.installSnapshot stateV1 snapV2
  let snapScopeA? := Fuse.Mem.snapshotFor? stateInstalled scopeA
  let snapScopeB? := Fuse.Mem.snapshotFor? stateInstalled scopeB
  let resolverA := Fuse.Mem.resolveNode stateInstalled scopeA ["store", "note"]
  let resolvedNodeA? := memFoundNode? resolverA.2
  let reqLookupStore := lookupRequest 1 1 1000 2000 "store"
  let (state1, resLookupStore) := Fuse.Mem.handleRequest stateInstalled reqLookupStore
  let storeNode := entryNodeIdOf resLookupStore
  let (state2, resLookupNote) :=
    Fuse.Mem.handleRequest state1 (lookupRequest 2 storeNode 1000 2000 "note")
  let noteNode := entryNodeIdOf resLookupNote
  let (state3, resLookupStoreB) :=
    Fuse.Mem.handleRequest state2 (lookupRequest 3 1 1001 2001 "store")
  let storeNodeB := entryNodeIdOf resLookupStoreB
  let (state4, resLookupNoteB) :=
    Fuse.Mem.handleRequest state3 (lookupRequest 4 storeNodeB 1001 2001 "note")
  let noteNodeB := entryNodeIdOf resLookupNoteB
  let (state5, resOpenA) :=
    Fuse.Mem.handleRequest state4 (openRequest 5 noteNode 1000 2000)
  let fhNoteA := openFhOf resOpenA
  let (state6, resReadA) :=
    Fuse.Mem.handleRequest state5 (readRequest 6 fhNoteA 0 16 1000 2000)
  let (state7, resOpendirA) :=
    Fuse.Mem.handleRequest state6 (opendirRequest 7 storeNode 1000 2000)
  let dirFhA := openFhOf resOpendirA
  let (state8, resReaddirA) :=
    Fuse.Mem.handleRequest state7 (readdirRequest 8 dirFhA 0 4096 1000 2000)
  let (state9, resGetattrNoteA) :=
    Fuse.Mem.handleRequest state8 (getattrRequest 9 noteNode 1000 2000)
  let (state10, resGetattrStoreA) :=
    Fuse.Mem.handleRequest state9 (getattrRequest 10 storeNode 1000 2000)
  let (state11, resAccessA) :=
    Fuse.Mem.handleRequest state10 (accessRequest 11 noteNode 1000 2000 4)
  let (state12, resOpenB) :=
    Fuse.Mem.handleRequest state11 (openRequest 12 noteNodeB 1001 2001)
  let fhNoteB := openFhOf resOpenB
  let (state13, resReadB) :=
    Fuse.Mem.handleRequest state12 (readRequest 13 fhNoteB 0 16 1001 2001)
  let (state14, resOpendirB) :=
    Fuse.Mem.handleRequest state13 (opendirRequest 14 storeNodeB 1001 2001)
  let dirFhB := openFhOf resOpendirB
  let (state15, resReaddirB) :=
    Fuse.Mem.handleRequest state14 (readdirRequest 15 dirFhB 0 4096 1001 2001)
  let snapA1List := (Snapshot.list snapV2 ["store"]).1
  let snapA1Names : List String :=
    match snapA1List with
    | .ok entries => entries.map (fun entry => entry.name)
    | .error _ => []
  let expectedV1Names : List String := [metadataFileName, "note"]
  let (stateRefreshed, report) :=
    Fuse.Mem.refreshSnapshot state15 scopeA providerV3
  let snapInstalledA? := Fuse.Mem.snapshotFor? stateInstalled scopeA
  let snapRefreshedA? := Fuse.Mem.snapshotFor? stateRefreshed scopeA
  let snapshotGen3 :=
    match snapRefreshedA? with
    | some _ => match snapInstalledA? with
      | some s => s.generation
      | none => 0
    | none => 0
  let (stateReadOld, resReadOld) :=
    Fuse.Mem.handleRequest stateRefreshed (readRequest 20 fhNoteA 0 8 1000 2000)
  let (stateNewLookup, resNewLookup) :=
    Fuse.Mem.handleRequest stateReadOld (lookupRequest 21 storeNode 1000 2000 "note")
  let newNoteNode := entryNodeIdOf resNewLookup
  let (stateNewOpen, resNewOpen) :=
    Fuse.Mem.handleRequest stateNewLookup (openRequest 22 newNoteNode 1000 2000)
  let fhNewNote := openFhOf resNewOpen
  let (_, resNewRead) :=
    Fuse.Mem.handleRequest stateNewOpen (readRequest 23 fhNewNote 0 8 1000 2000)
  let refreshedResolve := Fuse.Mem.resolveNode stateRefreshed scopeA ["store", "note"]
  let refreshedResolvedNode? := memFoundNode? refreshedResolve.2
  let cases : List CheckCase :=
    [ checkEq "scope A installed snapshot equals v2 snapshot at generation 3"
        (some snapV2) snapScopeA?
    , checkEq "installed scope A snapshot binds scope A" scopeA
        (match snapScopeA? with | some s => s.scope | none => scopeB)
    , checkEq "installed scope A snapshot generation binds 3" (3 : UInt64)
        (match snapScopeA? with | some s => s.generation | none => 0)
    , checkEq "scope B has no installed snapshot" (none : Option Snapshot) snapScopeB?
    , checkBool "single request leaves snapshots unchanged"
        (state1.snapshots == stateInstalled.snapshots)
    , checkEq "scope A lookup store returns directory node id" true
        (storeNode != 0 &&
          match replyEntry? resLookupStore with
          | some entry =>
            entry.nodeid == storeNode && entry.attr.ino == storeNode &&
              entry.attr.mode == 0x41ed && entry.attr.nlink == 2 &&
              entry.attr.mtime == 2
          | none => false)
    , checkEq "scope A lookup note wire attr size binds v2 size 2"
        (some (2 : UInt64)) ((replyEntry? resLookupNote).map (fun entry => entry.attr.size))
    , checkEq "scope A lookup note wire attr ino binds node id"
        (some noteNode) ((replyEntry? resLookupNote).map (fun entry => entry.attr.ino))
    , checkEq "resolveNode of v2 note binds provider attr ino 12 size 2"
        (some (12, 2)) (resolvedNodeA?.map (fun node => (node.attr.ino, node.attr.size)))
    , checkEq "scope A open note grants handle" true (fhNoteA != 0)
    , checkEq "scope A open note pins v2 virtual content"
        (some { fh := fhNoteA, nodeId := noteNode, payload := .virtual noteV2Content })
        (state5.handles.findHandle? fhNoteA)
    , checkDataEq "scope A read note returns v2 bytes"
        (bytesOf [4, 5]) resReadA
    , checkBool "scope A open note reply binds virtual backing zero"
        (match replyOpen? resOpenA with
         | some out => out.fh == fhNoteA && out.backingId == 0
         | none => false)
    , checkEq "scope A getattr note binds v2 size 2"
        (some (2 : UInt64)) ((replyAttr? resGetattrNoteA).map (fun out => out.attr.size))
    , checkEq "scope A getattr store binds directory mode bits"
        (some (0x41ed : UInt32)) ((replyAttr? resGetattrStoreA).map (fun out => out.attr.mode))
    , checkEq "scope A access R_OK succeeds" true (isOkEmpty resAccessA)
    , checkEq "scope A readdir listing matches v2 snapshot list including new.txt"
        (snapA1Names)
        (direntNames ((replyDirectory? resReaddirA).getD ([] : List Dirent)))
    , checkBool "scope A readdir contains new.txt"
        ((direntNames
          ((replyDirectory? resReaddirA).getD ([] : List Dirent))).contains "new.txt")
    , checkEq "scope B lookup note wire attr size binds v1 size 3"
        (some (3 : UInt64)) ((replyEntry? resLookupNoteB).map (fun entry => entry.attr.size))
    , checkEq "scope B open note pins v1 virtual content"
        (some { fh := fhNoteB, nodeId := noteNodeB, payload := .virtual noteV1Content })
        (state12.handles.findHandle? fhNoteB)
    , checkDataEq "scope B read note returns v1 bytes"
        (bytesOf [1, 2, 3]) resReadB
    , checkEq "scope B readdir listing binds v1 entries without new.txt"
        (expectedV1Names)
        (direntNames ((replyDirectory? resReaddirB).getD ([] : List Dirent)))
    , checkEq "scope A refresh advances generation to 4" (4 : UInt64) report.generation
    , checkEq "scope A refresh changed path binds note"
        ([["store", "note"]] : List Path) report.changed
    , checkEq "scope A refresh removes nothing" ([] : List Path) report.removed
    , checkEq "prior state retains generation 3 snapshot" (3 : UInt64) snapshotGen3
    , checkEq "refreshed state snapshot generation binds 4" (some (4 : UInt64))
        (snapRefreshedA?.map (fun s => s.generation))
    , checkDataEq "old open handle still reads pinned v2 bytes on refreshed state"
        (bytesOf [4, 5]) resReadOld
    , checkEq "new lookup on refreshed state binds v3 size 1"
        (some (1 : UInt64)) ((replyEntry? resNewLookup).map (fun entry => entry.attr.size))
    , checkBool "new lookup allocates fresh id distinct from retired note id"
        (newNoteNode != noteNode && newNoteNode != 0 &&
          !Fuse.Mem.isRetiredNodeId stateNewLookup newNoteNode)
    , checkDataEq "new read on refreshed state returns v3 bytes"
        (bytesOf [6]) resNewRead
    , checkEq "refresh state resolveNode note binds provider attr ino 13 size 1"
        (some (13, 1)) (refreshedResolvedNode?.map (fun node => (node.attr.ino, node.attr.size)))
    ]
  { name := "DYN2", cases := cases }

-- DYN6 ------------------------------------------------------------------------------------------

def dyn6ScopeA : UserScope := { uid := 1000, gid := 2000 }

def dyn6Group : CheckGroup :=
  let scopeA := dyn6ScopeA
  let storeEntry : Entry :=
    { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let keepPath : Path := ["store", "keep"]
  let changePath : Path := ["store", "change"]
  let removePath : Path := ["store", "remove"]
  let newPath : Path := ["store", "new"]
  let added2Path : Path := ["store", "added2"]
  let keepEntry : Entry :=
    { path := keepPath, kind := .backing 31, attr := backingAttr 31 100 10,
      contentVersion := 1 }
  let changeEntry : Entry :=
    { path := changePath, kind := .backing 32, attr := backingAttr 32 200 11,
      contentVersion := 1 }
  let removeEntry : Entry :=
    { path := removePath, kind := .backing 33, attr := backingAttr 33 300 12,
      contentVersion := 1 }
  let newEntry : Entry :=
    { path := newPath, kind := .backing 34, attr := backingAttr 34 400 13,
      contentVersion := 1 }
  let changeV2 : Entry :=
    { changeEntry with contentVersion := 2, attr := backingAttr 32 222 21 }
  let keepV2 : Entry :=
    { keepEntry with contentVersion := 2, attr := backingAttr 31 111 22 }
  let added2Entry : Entry :=
    { path := added2Path, kind := .backing 35, attr := backingAttr 35 500 23,
      contentVersion := 1 }
  let providerV1 : Fuse.Provider.State :=
    let s0 := putBaseEntry ({} : Fuse.Provider.State) memRootEntry
    let s1 := putBaseEntry s0 storeEntry
    let s2 := putBaseEntry s1 keepEntry
    let s3 := putBaseEntry s2 changeEntry
    putBaseEntry s3 removeEntry
  let state0 :=
    let s0 := Fuse.Mem.putBaseEntry Fuse.Mem.empty storeEntry
    let s1 := Fuse.Mem.putBaseEntry s0 keepEntry
    let s2 := Fuse.Mem.putBaseEntry s1 changeEntry
    Fuse.Mem.putBaseEntry s2 removeEntry
  let snap1 := Snapshot.ofState providerV1 scopeA 1
  let stateInstalled := Fuse.Mem.installSnapshot state0 snap1
  let (sStore, rStore) := Fuse.Mem.resolveNode stateInstalled scopeA ["store"]
  let storeId := (Fuse.Mem.nodeId? sStore ["store"]).getD 0
  let (sKeep, rKeep) := Fuse.Mem.resolveNode sStore scopeA keepPath
  let keepId := (Fuse.Mem.nodeId? sKeep keepPath).getD 0
  let (sChange, rChange) := Fuse.Mem.resolveNode sKeep scopeA changePath
  let changeId := (Fuse.Mem.nodeId? sChange changePath).getD 0
  let (sRemove, rRemove) := Fuse.Mem.resolveNode sChange scopeA removePath
  let removeId := (Fuse.Mem.nodeId? sRemove removePath).getD 0
  let nextBefore := sRemove.nextNodeId
  let providerV2 : Fuse.Provider.State :=
    { baseEntries := [memRootEntry, storeEntry, keepEntry, changeV2, newEntry] }
  let (stateRefreshed, report) :=
    Fuse.Mem.refreshSnapshot sRemove scopeA providerV2
  let keepResolve := Fuse.Mem.resolveNode stateRefreshed scopeA keepPath
  let keepResolvedId? := Fuse.Mem.nodeId? keepResolve.1 keepPath
  let changeResolve := Fuse.Mem.resolveNode keepResolve.1 scopeA changePath
  let newChangeId := (Fuse.Mem.nodeId? changeResolve.1 changePath).getD 0
  let newResolve := Fuse.Mem.resolveNode changeResolve.1 scopeA newPath
  let newNewId := (Fuse.Mem.nodeId? newResolve.1 newPath).getD 0
  let providerV3 : Fuse.Provider.State :=
    { baseEntries :=
        [memRootEntry, storeEntry, keepV2, changeV2, newEntry, added2Entry] }
  let (stateRef2, report2) :=
    Fuse.Mem.refreshSnapshot newResolve.1 scopeA providerV3
  let keepResolve2 := Fuse.Mem.resolveNode stateRef2 scopeA keepPath
  let keep2Id := (Fuse.Mem.nodeId? keepResolve2.1 keepPath).getD 0
  let addedResolve2 := Fuse.Mem.resolveNode keepResolve2.1 scopeA added2Path
  let added2Id := (Fuse.Mem.nodeId? addedResolve2.1 added2Path).getD 0
  let allPreviousIds : List NodeId := [storeId, keepId, changeId, removeId,
    newChangeId, newNewId, keep2Id]
  let cases : List CheckCase :=
    [ checkEq "initial resolves are found" true
        ((memFoundNode? rStore).isSome && (memFoundNode? rKeep).isSome &&
          (memFoundNode? rChange).isSome && (memFoundNode? rRemove).isSome)
    , checkEq "first refresh generation advances to 2" (2 : UInt64) report.generation
    , checkEq "first refresh changed paths bind change and new"
        ([changePath, newPath] : List Path) report.changed
    , checkEq "first refresh removed path binds remove" ([removePath] : List Path)
        report.removed
    , checkEq "root id remains 1" (some (1 : NodeId)) (Fuse.Mem.nodeId? stateRefreshed [])
    , checkEq "store directory id unchanged" (some storeId)
        (Fuse.Mem.nodeId? stateRefreshed ["store"])
    , checkEq "keep survivor id unchanged" (some keepId)
        (Fuse.Mem.nodeId? stateRefreshed keepPath)
    , checkEq "nodePath maps keep id to keep path" (some keepPath)
        (Fuse.Mem.nodePath? stateRefreshed keepId)
    , checkEq "changed path binding dropped" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateRefreshed changePath)
    , checkEq "removed path binding dropped" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateRefreshed removePath)
    , checkEq "old change id retired" true
        (Fuse.Mem.isRetiredNodeId stateRefreshed changeId)
    , checkEq "old remove id retired" true
        (Fuse.Mem.isRetiredNodeId stateRefreshed removeId)
    , checkEq "keep id not retired" false
        (Fuse.Mem.isRetiredNodeId stateRefreshed keepId)
    , checkEq "resolving keep returns same node id" (some keepId) keepResolvedId?
    , checkBool "resolving changed path is found" (memFoundNode? changeResolve.2).isSome
    , checkEq "resolving changed path binds new node id" (some newChangeId)
        (Fuse.Mem.nodeId? changeResolve.1 changePath)
    , checkEq "fresh changed id is not the old change id" true
        (newChangeId != changeId && newChangeId != 0)
    , checkEq "fresh changed id distinct from old ids" true
        (newChangeId != keepId && newChangeId != removeId && newChangeId != storeId)
    , checkEq "fresh changed id not retired" false
        (Fuse.Mem.isRetiredNodeId changeResolve.1 newChangeId)
    , checkEq "nodePath maps fresh changed id to path" (some changePath)
        (Fuse.Mem.nodePath? changeResolve.1 newChangeId)
    , checkBool "nextNodeId after changed allocation exceeds allocated id"
        (changeResolve.1.nextNodeId > newChangeId &&
          changeResolve.1.nextNodeId >= nextBefore)
    , checkBool "resolving added path allocates fresh id" (memFoundNode? newResolve.2).isSome
    , checkEq "added path binds new node id" (some newNewId)
        (Fuse.Mem.nodeId? newResolve.1 newPath)
    , checkEq "nodePath maps added id to added path" (some newPath)
        (Fuse.Mem.nodePath? newResolve.1 newNewId)
    , checkEq "added id distinct from all earlier ids" true
        (newNewId != 0 && newNewId != newChangeId && newNewId != changeId &&
          newNewId != keepId && newNewId != removeId && newNewId != storeId)
    , checkEq "added id not retired" false
        (Fuse.Mem.isRetiredNodeId newResolve.1 newNewId)
    , checkBool "nextNodeId after added allocation exceeds allocated id"
        (newResolve.1.nextNodeId > newNewId &&
          newResolve.1.nextNodeId >= changeResolve.1.nextNodeId)
    , checkEq "second refresh generation advances to 3" (3 : UInt64) report2.generation
    , checkEq "second refresh retires old keep id" true
        (Fuse.Mem.isRetiredNodeId stateRef2 keepId)
    , checkEq "second refresh drops keep path binding" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateRef2 keepPath)
    , checkEq "second refresh preserves change id" (some newChangeId)
        (Fuse.Mem.nodeId? stateRef2 changePath)
    , checkEq "second refresh preserves new id" (some newNewId)
        (Fuse.Mem.nodeId? stateRef2 newPath)
    , checkEq "old change id still retired after second refresh" true
        (Fuse.Mem.isRetiredNodeId stateRef2 changeId)
    , checkEq "old remove id still retired after second refresh" true
        (Fuse.Mem.isRetiredNodeId stateRef2 removeId)
    , checkBool "resolving keep after second refresh allocates fresh non-retired id"
        ((memFoundNode? keepResolve2.2).isSome && keep2Id != 0 &&
          keep2Id != keepId && keep2Id != changeId && keep2Id != removeId &&
          keep2Id != newChangeId && keep2Id != newNewId &&
          !Fuse.Mem.isRetiredNodeId keepResolve2.1 keep2Id)
    , checkBool "resolving added2 allocates fresh non-retired distinct id"
        ((memFoundNode? addedResolve2.2).isSome && added2Id != 0 &&
          allPreviousIds.all (fun id => id != added2Id) &&
          !Fuse.Mem.isRetiredNodeId addedResolve2.1 added2Id)
    , checkBool "nextNodeId monotone after second refresh"
        (addedResolve2.1.nextNodeId > added2Id &&
          addedResolve2.1.nextNodeId >= keepResolve2.1.nextNodeId &&
          keepResolve2.1.nextNodeId >= newResolve.1.nextNodeId)
    , checkEq "no retired id is bound to a path on final state" true
        (stateRef2.nodes.all (fun binding =>
          !Fuse.Mem.isRetiredNodeId stateRef2 binding.2))
    ]
  { name := "DYN6", cases := cases }

-- DYN7 ------------------------------------------------------------------------------------------

def dyn7ScopeA : UserScope := { uid := 1000, gid := 2000 }

def dyn7Group : CheckGroup :=
  let scopeA := dyn7ScopeA
  let credA : Credential := { uid := 1000, gid := 2000, pid := 1234 }
  let storeEntry : Entry :=
    { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let noteContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30, 40] }
  let noteEntry : Entry :=
    { path := ["store", "note"], kind := .virtual noteContent,
      attr := backingAttr 11 4 10 }
  let state0 :=
    Fuse.Mem.putBaseEntry (Fuse.Mem.putBaseEntry Fuse.Mem.empty storeEntry) noteEntry
  let snap1 := Snapshot.ofState state0.provider scopeA 1
  let stateInstalled := Fuse.Mem.installSnapshot state0 snap1
  let (state1, resLookupStore) :=
    Fuse.Mem.handleRequest stateInstalled (lookupRequest 1 1 1000 2000 "store")
  let storeNode := entryNodeIdOf resLookupStore
  let (state2, resLookupNote) :=
    Fuse.Mem.handleRequest state1 (lookupRequest 2 storeNode 1000 2000 "note")
  let noteNode := entryNodeIdOf resLookupNote
  let (state3, resOpen) :=
    Fuse.Mem.handleRequest state2 (openRequest 3 noteNode 1000 2000)
  let fh1 := openFhOf resOpen
  let (state4, resRead0) :=
    Fuse.Mem.handleRequest state3 (readRequest 4 fh1 0 16 1000 2000)
  let desiredProvider : Fuse.Provider.State :=
    { stateInstalled.provider with
      baseEntries :=
        stateInstalled.provider.baseEntries.filter
          (fun entry => entry.path != ["store", "note"]) }
  let (stateRefreshed, report) :=
    Fuse.Mem.refreshSnapshot state4 scopeA desiredProvider
  let nextAfterRefresh := stateRefreshed.nextNodeId
  let (stateAfterLookup, resLookupRemoved) :=
    Fuse.Mem.handleRequest stateRefreshed (lookupRequest 5 storeNode 1000 2000 "note")
  let nextFhBeforeOldOpen := stateAfterLookup.handles.nextFh
  let handlesBeforeOldOpen := stateAfterLookup.handles.handles
  let (stateAfterOldOpen, resOldOpen) :=
    Fuse.Mem.handleRequest stateAfterLookup (openRequest 6 noteNode 1000 2000)
  let openPathResult := Fuse.Mem.openPath stateRefreshed scopeA credA ["store", "note"]
  let payloadAfterRefresh := stateRefreshed.handles.findHandle? fh1
  let (_, resReadFull) :=
    Fuse.Mem.handleRequest stateRefreshed (readRequest 7 fh1 0 16 1000 2000)
  let (_, resReadWindow) :=
    Fuse.Mem.handleRequest stateRefreshed (readRequest 8 fh1 1 2 1000 2000)
  let (stateReleased, resRelease) :=
    Fuse.Mem.handleRequest stateRefreshed (releaseRequest 9 fh1 1000 2000)
  let (stateAfterBad, resReadBad) :=
    Fuse.Mem.handleRequest stateReleased (readRequest 10 fh1 0 16 1000 2000)
  let (stateAfterRelookup, resRelookup) :=
    Fuse.Mem.handleRequest stateAfterBad (lookupRequest 11 storeNode 1000 2000 "note")
  let (stateAfterReopen, resReopen) :=
    Fuse.Mem.handleRequest stateAfterRelookup (openRequest 12 noteNode 1000 2000)
  let cases : List CheckCase :=
    [ checkEq "initial lookup note binds size 4"
        (some (4 : UInt64)) ((replyEntry? resLookupNote).map (fun entry => entry.attr.size))
    , checkEq "initial open note grants fh1" true (fh1 != 0)
    , checkDataEq "initial read returns v1 bytes"
        (bytesOf [10, 20, 30, 40]) resRead0
    , checkEq "refresh advances generation to 2" (2 : UInt64) report.generation
    , checkEq "refresh reports removed note" ([["store", "note"]] : List Path)
        report.removed
    , checkEq "refresh changes nothing else" ([] : List Path) report.changed
    , checkEq "old note id retired" true (Fuse.Mem.isRetiredNodeId stateRefreshed noteNode)
    , checkEq "removed path stays unbound" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateRefreshed ["store", "note"])
    , checkEq "old note id has no path binding" (none : Option Path)
        (Fuse.Mem.nodePath? stateRefreshed noteNode)
    , checkEq "new lookup of removed note returns noent" true
        (isErrorResult resLookupRemoved .noent)
    , checkEq "failed lookup leaves path unbound" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateAfterLookup ["store", "note"])
    , checkEq "failed lookup leaves nextNodeId unchanged"
        nextAfterRefresh stateAfterLookup.nextNodeId
    , checkEq "open of old retired id returns noent" true
        (isErrorResult resOldOpen .noent)
    , checkEq "failed open leaves nextFh unchanged" nextFhBeforeOldOpen
        stateAfterOldOpen.handles.nextFh
    , checkEq "failed open leaves handles unchanged" handlesBeforeOldOpen
        stateAfterOldOpen.handles.handles
    , checkEq "openPath of removed path denies noent" (OpenOutcome.denied .noent)
        openPathResult.outcome
    , checkEq "openPath of removed path grants no handle" (none : Option UInt64)
        openPathResult.fh
    , checkEq "openPath of removed path leaves nextFh unchanged"
        stateRefreshed.handles.nextFh openPathResult.state.handles.nextFh
    , checkEq "existing handle remains after refresh"
        (some { fh := fh1, nodeId := noteNode, payload := .virtual noteContent })
        payloadAfterRefresh
    , checkDataEq "existing handle reads pinned v1 full bytes"
        (bytesOf [10, 20, 30, 40]) resReadFull
    , checkDataEq "existing handle reads pinned v1 offset window"
        (bytesOf [20, 30]) resReadWindow
    , checkEq "release returns ok empty" true (isOkEmpty resRelease)
    , checkEq "release removes handle" (none : Option Handle)
        (stateReleased.handles.findHandle? fh1)
    , checkEq "read after release returns badf" true
        (isErrorResult resReadBad .badf)
    , checkEq "relookup after release returns noent" true
        (isErrorResult resRelookup .noent)
    , checkEq "reopen after release returns noent" true
        (isErrorResult resReopen .noent)
    , checkEq "path still unbound after failed reopen" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateAfterReopen ["store", "note"])
    , checkEq "old note id still retired after release" true
        (Fuse.Mem.isRetiredNodeId stateAfterReopen noteNode)
    , checkEq "nextNodeId never reused note id" true
        (stateAfterReopen.nextNodeId == nextAfterRefresh &&
          stateAfterReopen.nextNodeId > noteNode)
    , checkEq "note path never rebound in final state" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateAfterReopen ["store", "note"])
    ]
  { name := "DYN7", cases := cases }

-- DYN11 -----------------------------------------------------------------------------------------

def dyn11ScopeA : UserScope := { uid := 1000, gid := 2000 }
def dyn11ScopeB : UserScope := { uid := 1001, gid := 2001 }

def dyn11Group : CheckGroup :=
  let scopeA := dyn11ScopeA
  let scopeB := dyn11ScopeB
  let credA : Credential := { uid := 1000, gid := 2000, pid := 1234 }
  let dataPath : Path := ["data"]
  let blobPath : Path := ["data", "blob.bin"]
  let notePath : Path := ["data", "note.txt"]
  let keepPath : Path := ["data", "keep.bin"]
  let addedPath : Path := ["data", "added.bin"]
  let metaPath : Path := ["data", metadataFileName]
  let dataEntry : Entry :=
    { path := dataPath, kind := .directory, attr := dirAttr 5 1 }
  let blobV1Attr := backingAttr 11 100 10
  let blobV1 : Entry :=
    { path := blobPath, kind := .backing 7, attr := blobV1Attr, contentVersion := 1 }
  let noteContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let noteEntry : Entry :=
    { path := notePath, kind := .virtual noteContent, attr := backingAttr 12 3 11 }
  let keepEntry : Entry :=
    { path := keepPath, kind := .backing 8, attr := backingAttr 13 50 12,
      contentVersion := 1 }
  let blobV2Attr := backingAttr 11 120 20
  let blobV2 : Entry :=
    { path := blobPath, kind := .backing 7, attr := blobV2Attr, contentVersion := 2 }
  let addedEntry : Entry :=
    { path := addedPath, kind := .backing 9, attr := backingAttr 14 70 21,
      contentVersion := 1 }
  let metaA4 : Metadata := { version := 4, entries := [("k", "v1")] }
  let metaB9 : Metadata := { version := 9, entries := [("b", "x")] }
  let metaA5 : Metadata := { version := 5, entries := [("k", "v2")] }
  let renderedA4 := Metadata.renderJson metaA4
  let renderedB9 := Metadata.renderJson metaB9
  let renderedA5 := Metadata.renderJson metaA5
  let baseState :=
    let s0 := Fuse.Mem.putBaseEntry Fuse.Mem.empty dataEntry
    let s1 := Fuse.Mem.putBaseEntry s0 blobV1
    let s2 := Fuse.Mem.putBaseEntry s1 noteEntry
    Fuse.Mem.putBaseEntry s2 keepEntry
  let stateWithMeta :=
    let s1 := Fuse.Mem.putMetadata baseState scopeA dataPath metaA4
    Fuse.Mem.putMetadata s1 scopeB dataPath metaB9
  let stateCached :=
    let s1 := Fuse.Mem.markCached stateWithMeta scopeA blobPath 1
    let s2 := Fuse.Mem.markCached s1 scopeA notePath 1
    let s3 := Fuse.Mem.markCached s2 scopeA keepPath 1
    let s4 := Fuse.Mem.markCached s3 scopeA metaPath 4
    let s5 := Fuse.Mem.markCached s4 scopeB blobPath 1
    Fuse.Mem.markCached s5 scopeB metaPath 9
  let snapA0 := Snapshot.ofState stateCached.provider scopeA 1
  let snapB0 := Snapshot.ofState stateCached.provider scopeB 1
  let stateAB :=
    Fuse.Mem.installSnapshot (Fuse.Mem.installSnapshot stateCached snapA0) snapB0
  let desiredProvider : Fuse.Provider.State :=
    let s0 := putBaseEntry ({} : Fuse.Provider.State) memRootEntry
    let s1 := putBaseEntry s0 dataEntry
    let s2 := putBaseEntry s1 blobV2
    let s3 := putBaseEntry s2 keepEntry
    let s4 := putBaseEntry s3 addedEntry
    let s5 := putMetadata s4 scopeA dataPath metaA5
    putMetadata s5 scopeB dataPath metaB9
  let initRun := driveInit (initRequest 1)
  let r2 := driveRequest initRun.session stateAB
    (lookupRequest 2 1 1000 2000 "data")
  let dataNode := entryNodeIdOf r2.result
  let r3 := driveRequest r2.session r2.mem
    (lookupRequest 3 dataNode 1000 2000 "note.txt")
  let noteNode := entryNodeIdOf r3.result
  let r4 := driveRequest r3.session r3.mem
    (lookupRequest 4 dataNode 1000 2000 "blob.bin")
  let blobNode := entryNodeIdOf r4.result
  let r5 := driveRequest r4.session r4.mem
    (lookupRequest 5 dataNode 1000 2000 "keep.bin")
  let keepNode := entryNodeIdOf r5.result
  let r6 := driveRequest r5.session r5.mem
    (getattrRequest 6 dataNode 1000 2000)
  let r7 := driveRequest r6.session r6.mem
    (openRequest 7 noteNode 1000 2000)
  let fhNote := openFhOf r7.result
  let r8 := driveRequest r7.session r7.mem
    (readRequest 8 fhNote 0 16 1000 2000)
  let r9 := driveRequest r8.session r8.mem
    (lookupRequest 9 dataNode 1000 2000 metadataFileName)
  let metaNode := entryNodeIdOf r9.result
  let r10 := driveRequest r9.session r9.mem
    (openRequest 10 metaNode 1000 2000)
  let fhMetaA4 := openFhOf r10.result
  let r11 := driveRequest r10.session r10.mem
    (readRequest 11 fhMetaA4 0 1000 1000 2000)
  let r12 := driveRequest r11.session r11.mem
    (lookupRequest 12 1 1001 2001 "data")
  let dataNodeB := entryNodeIdOf r12.result
  let r13 := driveRequest r12.session r12.mem
    (lookupRequest 13 dataNodeB 1001 2001 metadataFileName)
  let metaNodeB := entryNodeIdOf r13.result
  let r14 := driveRequest r13.session r13.mem
    (openRequest 14 metaNodeB 1001 2001)
  let fhMetaB := openFhOf r14.result
  let r15 := driveRequest r14.session r14.mem
    (readRequest 15 fhMetaB 0 1000 1001 2001)
  let snapBeforeA? := Fuse.Mem.snapshotFor? r15.mem scopeA
  let snapBeforeB? := Fuse.Mem.snapshotFor? r15.mem scopeB
  let (stateA1, report) :=
    Fuse.Mem.refreshSnapshot r15.mem scopeA desiredProvider
  let snapA1? := Fuse.Mem.snapshotFor? stateA1 scopeA
  let snapA1 :=
    match snapA1? with
    | some snapshot => snapshot
    | none => snapA0
  let snapB1? := Fuse.Mem.snapshotFor? stateA1 scopeB
  let blobFetchExpected : Resolution :=
    .found
      { kind := .backing 7, attr := blobV2Attr, openPolicy := .mode }
      (.fetchBacking blobPath 7 blobV2Attr.size)
  let metaContent5 : VirtualContent := { version := 5, data := renderedA5 }
  let metaAttr5 : NodeAttr :=
    { ino := 0, size := metaContent5.size, mode := 0x124, nlink := 1,
      uid := scopeA.uid, gid := scopeA.gid, mtime := 5, mtimeNsec := 0 }
  let metaResolveExpected : Resolution :=
    .found
      { kind := .virtual metaContent5, attr := metaAttr5, openPolicy := .mode }
      (.generateMetadata scopeA dataPath)
  let blobResolveMem := Fuse.Mem.resolveNode stateA1 scopeA blobPath
  let freshBlobId := (Fuse.Mem.nodeId? blobResolveMem.1 blobPath).getD 0
  let r16 := driveRequest r15.session blobResolveMem.1
    (lookupRequest 16 dataNode 1000 2000 "note.txt")
  let r17 := driveRequest r16.session r16.mem
    (lookupRequest 17 dataNode 1000 2000 "added.bin")
  let addedNode := entryNodeIdOf r17.result
  let r18 := driveRequest r17.session r17.mem
    (openRequest 18 addedNode 1000 2000)
  let fhAdded := openFhOf r18.result
  let r19 := driveRequest r18.session r18.mem
    (lookupRequest 19 dataNode 1000 2000 metadataFileName)
  let metaNode5 := entryNodeIdOf r19.result
  let r20 := driveRequest r19.session r19.mem
    (openRequest 20 metaNode5 1000 2000)
  let fhMetaA5 := openFhOf r20.result
  let r21 := driveRequest r20.session r20.mem
    (readRequest 21 fhMetaA5 0 1000 1000 2000)
  let r22 := driveRequest r21.session r21.mem
    (readRequest 22 fhMetaA4 0 1000 1000 2000)
  let r23 := driveRequest r22.session r22.mem
    (readRequest 23 fhNote 0 16 1000 2000)
  let r24 := driveRequest r23.session r23.mem
    (readRequest 24 fhMetaB 0 1000 1001 2001)
  let nextFhBeforeRemovedOpen := r24.mem.handles.nextFh
  let handlesBeforeRemovedOpen := r24.mem.handles.handles
  let r25 := driveRequest r24.session r24.mem
    (openRequest 25 noteNode 1000 2000)
  let r26 := driveRequest r25.session r25.mem
    (lookupRequest 26 dataNode 1001 2001 metadataFileName)
  let r27 := driveRequest r26.session r26.mem
    (lookupRequest 27 dataNode 1001 2001 "note.txt")
  let noteNodeB := entryNodeIdOf r27.result
  let r28 := driveRequest r27.session r27.mem
    (openRequest 28 noteNodeB 1001 2001)
  let fhNoteB := openFhOf r28.result
  let r29 := driveRequest r28.session r28.mem
    (readRequest 29 fhNoteB 0 16 1001 2001)
  let (snapAStale, staleAccepted) := Snapshot.fillCache snapA1 1 blobPath 2
  let (snapAFilled, filledAccepted) := Snapshot.fillCache snapA1 2 blobPath 2
  let blobHitExpected : Resolution :=
    .found
      { kind := .backing 7, attr := blobV2Attr, openPolicy := .mode }
      .none
  let filledResolve := (Snapshot.resolve snapAFilled blobPath).1
  let stateFilled := Fuse.Mem.installSnapshot r29.mem snapAFilled
  let installedSnapA? := Fuse.Mem.snapshotFor? stateFilled scopeA
  let openBlob := Fuse.Mem.openPath stateFilled scopeA credA blobPath
  let filledBlobResolve := Fuse.Mem.resolveNode stateFilled scopeA blobPath
  let r30 := driveRequest r29.session stateFilled
    (releaseRequest 30 fhNote 1000 2000)
  let r31 := driveRequest r30.session r30.mem
    (readRequest 31 fhNote 0 16 1000 2000)
  let replyChecks :=
    initRun.checks
      ++ r2.checks ++ outHeaderChecks "lookup data A" 2
          (Fuse.outHeaderSize + Fuse.entryOutSize) r2.result
      ++ r3.checks ++ outHeaderChecks "lookup note A" 3
          (Fuse.outHeaderSize + Fuse.entryOutSize) r3.result
      ++ r4.checks ++ outHeaderChecks "lookup blob A" 4
          (Fuse.outHeaderSize + Fuse.entryOutSize) r4.result
      ++ r5.checks ++ outHeaderChecks "lookup keep A" 5
          (Fuse.outHeaderSize + Fuse.entryOutSize) r5.result
      ++ r6.checks ++ outHeaderChecks "getattr data A" 6
          (Fuse.outHeaderSize + Fuse.attrOutSize) r6.result
      ++ r7.checks ++ outHeaderChecks "open note A" 7
          (Fuse.outHeaderSize + Fuse.openOutSize) r7.result
      ++ r8.checks ++ outHeaderChecks "read note A" 8
          (Fuse.outHeaderSize + 3) r8.result
      ++ r9.checks ++ outHeaderChecks "lookup metadata A" 9
          (Fuse.outHeaderSize + Fuse.entryOutSize) r9.result
      ++ r10.checks ++ outHeaderChecks "open metadata A" 10
          (Fuse.outHeaderSize + Fuse.openOutSize) r10.result
      ++ r11.checks ++ outHeaderChecks "read metadata A" 11
          (Fuse.outHeaderSize + renderedA4.size) r11.result
      ++ r12.checks ++ outHeaderChecks "lookup data B" 12
          (Fuse.outHeaderSize + Fuse.entryOutSize) r12.result
      ++ r13.checks ++ outHeaderChecks "lookup metadata B" 13
          (Fuse.outHeaderSize + Fuse.entryOutSize) r13.result
      ++ r14.checks ++ outHeaderChecks "open metadata B" 14
          (Fuse.outHeaderSize + Fuse.openOutSize) r14.result
      ++ r15.checks ++ outHeaderChecks "read metadata B" 15
          (Fuse.outHeaderSize + renderedB9.size) r15.result
      ++ r16.checks ++ outHeaderChecks "lookup removed note A" 16
          Fuse.outHeaderSize r16.result
      ++ r17.checks ++ outHeaderChecks "lookup added A" 17
          (Fuse.outHeaderSize + Fuse.entryOutSize) r17.result
      ++ r18.checks ++ outHeaderChecks "open added A" 18
          (Fuse.outHeaderSize + Fuse.openOutSize) r18.result
      ++ r19.checks ++ outHeaderChecks "lookup metadata A5" 19
          (Fuse.outHeaderSize + Fuse.entryOutSize) r19.result
      ++ r20.checks ++ outHeaderChecks "open metadata A5" 20
          (Fuse.outHeaderSize + Fuse.openOutSize) r20.result
      ++ r21.checks ++ outHeaderChecks "read metadata A5" 21
          (Fuse.outHeaderSize + renderedA5.size) r21.result
      ++ r22.checks ++ outHeaderChecks "read old metadata A4" 22
          (Fuse.outHeaderSize + renderedA4.size) r22.result
      ++ r23.checks ++ outHeaderChecks "read old note handle" 23
          (Fuse.outHeaderSize + 3) r23.result
      ++ r24.checks ++ outHeaderChecks "read old metadata B handle" 24
          (Fuse.outHeaderSize + renderedB9.size) r24.result
      ++ r25.checks ++ outHeaderChecks "open removed note A" 25
          Fuse.outHeaderSize r25.result
      ++ r26.checks ++ outHeaderChecks "lookup metadata B after refresh" 26
          (Fuse.outHeaderSize + Fuse.entryOutSize) r26.result
      ++ r27.checks ++ outHeaderChecks "lookup note B after refresh" 27
          (Fuse.outHeaderSize + Fuse.entryOutSize) r27.result
      ++ r28.checks ++ outHeaderChecks "open note B after refresh" 28
          (Fuse.outHeaderSize + Fuse.openOutSize) r28.result
      ++ r29.checks ++ outHeaderChecks "read note B after refresh" 29
          (Fuse.outHeaderSize + 3) r29.result
      ++ r30.checks ++ outHeaderChecks "release old note handle" 30
          Fuse.outHeaderSize r30.result
      ++ r31.checks ++ outHeaderChecks "read released note handle" 31
          Fuse.outHeaderSize r31.result
  let cases : List CheckCase := replyChecks ++
    [ checkEq "initial scope A snapshot binds generation 1" (some snapA0) snapBeforeA?
    , checkEq "initial scope B snapshot binds generation 1" (some snapB0) snapBeforeB?
    , checkEq "refresh report generation advances to 2" (2 : UInt64) report.generation
    , checkEq "refresh report changed paths bind metadata added blob"
        ([metaPath, addedPath, blobPath] : List Path) report.changed
    , checkEq "refresh report removed paths bind note" ([notePath] : List Path)
        report.removed
    , checkEq "refresh report invalidated cache binds cached changed and removed paths"
        ([metaPath, blobPath, notePath] : List Path) report.invalidatedCache
    , checkEq "refreshed scope A snapshot binds generation 2" (some (2 : UInt64))
        (snapA1?.map (fun snapshot => snapshot.generation))
    , checkEq "refreshed scope A snapshot binds scope A" (some scopeA)
        (snapA1?.map (fun snapshot => snapshot.scope))
    , checkBool "scope B snapshot remains unchanged at generation 1"
        (snapB1? == some snapB0)
    , checkEq "refreshed scope A retains keep cache"
        (some ({ scope := scopeA, path := keepPath, version := 1 } : CacheEntry))
        (Snapshot.cacheEntry? snapA1 keepPath)
    , checkEq "refreshed scope A drops blob cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 blobPath)
    , checkEq "refreshed scope A drops note cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 notePath)
    , checkEq "refreshed scope A drops metadata cache" (none : Option CacheEntry)
        (Snapshot.cacheEntry? snapA1 metaPath)
    , checkEq "refreshed state keeps keep node id stable" (some keepNode)
        (Fuse.Mem.nodeId? stateA1 keepPath)
    , checkEq "refreshed state drops old blob node binding" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateA1 blobPath)
    , checkEq "refreshed state drops old note node binding" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateA1 notePath)
    , checkEq "refreshed state drops old metadata node binding" (none : Option NodeId)
        (Fuse.Mem.nodeId? stateA1 metaPath)
    , checkEq "old blob node id retired" true
        (Fuse.Mem.isRetiredNodeId stateA1 blobNode)
    , checkEq "old note node id retired" true
        (Fuse.Mem.isRetiredNodeId stateA1 noteNode)
    , checkEq "old metadata node id retired" true
        (Fuse.Mem.isRetiredNodeId stateA1 metaNode)
    , checkEq "keep node id not retired" false
        (Fuse.Mem.isRetiredNodeId stateA1 keepNode)
    , checkEq "data directory node id stable" (some dataNode)
        (Fuse.Mem.nodeId? stateA1 dataPath)
    , checkEq "refreshed snapshot blob resolves version 2 with fetch miss"
        blobFetchExpected (Snapshot.resolve snapA1 blobPath).1
    , checkEq "refreshed snapshot metadata resolves version 5 with generate miss"
        metaResolveExpected (Snapshot.resolve snapA1 metaPath).1
    , checkBool "Mem.resolveNode on refreshed blob returns fetch miss"
        (match blobResolveMem.2 with
         | .found node miss =>
           node.kind == .backing 7 && node.attr == blobV2Attr &&
             miss == .fetchBacking blobPath 7 blobV2Attr.size
         | _ => false)
    , checkBool "fresh blob node id is distinct and non-retired"
        (freshBlobId != 0 && freshBlobId != blobNode && freshBlobId != noteNode &&
          freshBlobId != metaNode && freshBlobId != keepNode &&
          !Fuse.Mem.isRetiredNodeId blobResolveMem.1 freshBlobId)
    , checkEq "new lookup removed note A returns noent" true
        (isErrorResult r16.result .noent)
    , checkEq "new lookup removed note A binds no path" (none : Option NodeId)
        (Fuse.Mem.nodeId? r16.mem notePath)
    , checkEq "lookup added A binds entry size 70" (some (70 : UInt64))
        ((replyEntry? r17.result).map (fun entry => entry.attr.size))
    , checkEq "added node id is fresh and non-retired" true
        (addedNode != 0 && addedNode != blobNode && addedNode != noteNode &&
          addedNode != metaNode && addedNode != freshBlobId &&
          !Fuse.Mem.isRetiredNodeId r17.mem addedNode)
    , checkEq "open added A succeeds passthrough backing 9"
        (some (9 : Int32)) ((replyOpen? r18.result).map (fun out => out.backingId))
    , checkEq "open added A grants fresh handle" true (fhAdded != 0)
    , checkEq "new metadata lookup A binds version 5 size"
        (some (UInt64.ofNat renderedA5.size))
        ((replyEntry? r19.result).map (fun entry => entry.attr.size))
    , checkEq "new metadata node id is fresh and non-retired" true
        (metaNode5 != 0 && metaNode5 != metaNode &&
          !Fuse.Mem.isRetiredNodeId r19.mem metaNode5)
    , checkEq "open metadata A5 grants fresh handle" true (fhMetaA5 != 0)
    , checkDataEq "new metadata A5 read returns version 5 rendered bytes"
        renderedA5 r21.result
    , checkDataEq "old metadata A4 handle still reads version 4 bytes"
        renderedA4 r22.result
    , checkDataEq "old note handle still reads pinned v1 bytes"
        (bytesOf [1, 2, 3]) r23.result
    , checkDataEq "old metadata B handle still reads version 9 bytes"
        renderedB9 r24.result
    , checkEq "open removed note by old id returns noent" true
        (isErrorResult r25.result .noent)
    , checkEq "failed open of removed note leaves nextFh unchanged"
        nextFhBeforeRemovedOpen r25.mem.handles.nextFh
    , checkEq "failed open of removed note leaves handles unchanged"
        handlesBeforeRemovedOpen r25.mem.handles.handles
    , checkEq "scope B metadata lookup after refresh binds rendered size"
        (some (UInt64.ofNat renderedB9.size))
        ((replyEntry? r26.result).map (fun entry => entry.attr.size))
    , checkEq "scope B metadata lookup after refresh binds scope UID"
        (some scopeB.uid) ((replyEntry? r26.result).map (fun entry => entry.attr.uid))
    , checkEq "scope B metadata lookup after refresh binds scope GID"
        (some scopeB.gid) ((replyEntry? r26.result).map (fun entry => entry.attr.gid))
    , checkEq "scope B metadata lookup after refresh binds version 9 mtime"
        (some (9 : UInt64)) ((replyEntry? r26.result).map (fun entry => entry.attr.mtime))
    , checkEq "scope B note lookup after refresh binds size 3"
        (some (3 : UInt64))
        ((replyEntry? r27.result).map (fun entry => entry.attr.size))
    , checkBool "scope B note lookup allocates non-retired fresh id distinct from old"
        (noteNodeB != 0 && noteNodeB != noteNode &&
          !Fuse.Mem.isRetiredNodeId r27.mem noteNodeB)
    , checkEq "scope B note open after refresh grants handle" true (fhNoteB != 0)
    , checkDataEq "scope B note read after refresh returns v1 bytes"
        (bytesOf [1, 2, 3]) r29.result
    , checkEq "stale generation 1 fill rejected" false staleAccepted
    , checkBool "stale generation 1 fill returns snapshot unchanged"
        (snapAStale == snapA1)
    , checkEq "stale generation 1 fill leaves blob cache none"
        (none : Option CacheEntry) (Snapshot.cacheEntry? snapAStale blobPath)
    , checkEq "generation 2 fill accepted" true filledAccepted
    , checkEq "accepted fill binds scope path version generation"
        (some ({ scope := scopeA, path := blobPath, version := 2, generation := 2 } :
          CacheEntry))
        (Snapshot.cacheEntry? snapAFilled blobPath)
    , checkEq "filled snapshot blob resolves with hit miss"
        blobHitExpected filledResolve
    , checkEq "installed filled snapshot binds generation 2" (some (2 : UInt64))
        (installedSnapA?.map (fun snapshot => snapshot.generation))
    , checkEq "installed filled snapshot retains blob cache entry"
        (some ({ scope := scopeA, path := blobPath, version := 2, generation := 2 } :
          CacheEntry))
        (match installedSnapA? with
         | some snapshot => Snapshot.cacheEntry? snapshot blobPath
         | none => none)
    , checkEq "openPath on installed filled snapshot succeeds passthrough backing 7"
        (OpenOutcome.passthrough 7) openBlob.outcome
    , checkEq "openPath on installed filled snapshot reports hit miss"
        CacheMissAction.none openBlob.miss
    , checkBool "openPath on installed filled snapshot grants handle"
        (match openBlob.fh with | some _ => true | none => false)
    , checkBool "Mem.resolveNode on installed filled snapshot reports hit miss"
        (match filledBlobResolve.2 with
         | .found node miss => node.kind == .backing 7 && miss == .none
         | _ => false)
    , checkEq "release old note handle returns ok empty" true
        (isOkEmpty r30.result)
    , checkEq "old note handle removed after release" (none : Option Handle)
        (r30.mem.handles.findHandle? fhNote)
    , checkEq "read released note handle returns badf" true
        (isErrorResult r31.result .badf)
    ]
  { name := "DYN11", cases := cases }

-- DYN12 -----------------------------------------------------------------------------------------

def dyn12Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let state0 : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
  let symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name target : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.symlink name target }
  let readlinkRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique nodeid uid gid, body := .readlink }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem
    (symlinkRequest 3 2 uid gid "link1".toUTF8 "t1".toUTF8)
  let run4 := driveRequest run3.session run3.mem (readlinkRequest 4 3 uid gid)
  let snapA := Fuse.Provider.Snapshot.ofState run4.mem.provider scopeA 3
  let stateInstalled := Fuse.Mem.installSnapshot run4.mem snapA
  let run5 := driveRequest run4.session stateInstalled (readlinkRequest 5 3 uid gid)
  let run6 := driveRequest run5.session run5.mem (getattrRequest 6 3 uid gid)
  let run7 := driveRequest run6.session run6.mem
    (symlinkRequest 7 2 uid gid "link2".toUTF8 "t2".toUTF8)
  let run8 := driveRequest run7.session run7.mem (lookupRequest 8 2 uid gid "link2")
  let run9 := driveRequest run8.session run8.mem (readlinkRequest 9 4 uid gid)
  let run10 := driveRequest run9.session run9.mem (readlinkRequest 10 3 uid gid)
  let run11 := driveRequest run10.session run10.mem (getattrRequest 11 3 uid gid)
  let oldSnap := snapA
  let (lookupOldLink2?, _) := Fuse.Provider.Snapshot.lookup oldSnap ["data", "link2"]
  let (lookupOldLink1?, _) := Fuse.Provider.Snapshot.lookup oldSnap ["data", "link1"]
  let oldSnapList := (Fuse.Provider.Snapshot.list oldSnap ["data"]).1
  let oldSnapNames : List String :=
    match oldSnapList with
    | .ok entries => entries.map (fun entry => entry.name)
    | .error _ => []
  let (stateRefreshed, report) :=
    Fuse.Mem.refreshSnapshot run11.mem scopeA run11.mem.provider
  let (postOldLookupLink2?, _) := Fuse.Provider.Snapshot.lookup oldSnap ["data", "link2"]
  let (postOldLookupLink1?, _) := Fuse.Provider.Snapshot.lookup oldSnap ["data", "link1"]
  let run12 := driveRequest run11.session stateRefreshed
    (lookupRequest 12 2 uid gid "link2")
  let run13 := driveRequest run12.session run12.mem (readlinkRequest 13 5 uid gid)
  let run14 := driveRequest run13.session run13.mem (readlinkRequest 14 4 uid gid)
  let run15 := driveRequest run14.session run14.mem (readlinkRequest 15 3 uid gid)
  let link1Attr : Attr :=
    { ino := 3, size := 2, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let link1EntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := link1Attr }
  let link1AttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := link1Attr }
  let link2EntryOut : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0,
      attr :=
        { ino := 4, size := 2, blocks := 0, atime := 2, mtime := 2, ctime := 2,
          atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
          uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 } }
  let refreshedLink2EntryOut : EntryOut :=
    { nodeid := 5, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0,
      attr :=
        { ino := 5, size := 2, blocks := 0, atime := 2, mtime := 2, ctime := 2,
          atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
          uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 } }
  let link1StoredAttr : NodeAttr :=
    { ino := 3, size := 2, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let link2StoredAttr : NodeAttr :=
    { ino := 4, size := 2, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0, atime := 2, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let snapLink1Checks : List CheckCase :=
    match lookupOldLink1? with
    | some entry =>
      [ checkEq "DYN12 snapshot link1 path" ["data", "link1"] entry.path
      , checkEq "DYN12 snapshot link1 kind"
          (NodeKind.virtual { version := 1, data := emptyBytes }) entry.kind
      , checkEq "DYN12 snapshot link1 attr" link1StoredAttr entry.attr
      , checkEq "DYN12 snapshot link1 openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq "DYN12 snapshot link1 writable" false entry.writable
      , checkEq "DYN12 snapshot link1 contentVersion" (0 : UInt64) entry.contentVersion ]
    | none =>
      [ failCase "DYN12 snapshot link1" "expected entry at [data,link1], observed none" ]
  let liveLink2Checks : List CheckCase :=
    match Fuse.Provider.findEntry? run7.mem.provider ["data", "link2"] with
    | some entry =>
      [ checkEq "DYN12 live link2 path" ["data", "link2"] entry.path
      , checkEq "DYN12 live link2 kind"
          (NodeKind.virtual { version := 1, data := emptyBytes }) entry.kind
      , checkEq "DYN12 live link2 attr" link2StoredAttr entry.attr
      , checkEq "DYN12 live link2 openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq "DYN12 live link2 writable" false entry.writable
      , checkEq "DYN12 live link2 contentVersion" (0 : UInt64) entry.contentVersion ]
    | none =>
      [ failCase "DYN12 live link2" "expected live entry at [data,link2], observed none" ]
  let cases : List CheckCase :=
    [ checkEq "DYN12 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "DYN12 setup nextNodeId 3" (3 : NodeId) run2.mem.nextNodeId
    , checkEq "DYN12 setup clock 0" (0 : UInt64) run2.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ okEntryChecks "DYN12 symlink link1" run3.result (fun entry =>
        [ checkEq "DYN12 symlink link1 entryOut binds exact" link1EntryOut entry ])
    ++ outHeaderChecks "DYN12 symlink link1" 3
        (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
    ++ [ checkEq "DYN12 symlink link1 clock binds 1" (1 : UInt64) run3.mem.clock
       , checkEq "DYN12 symlink link1 nextNodeId binds 4" (4 : NodeId)
           run3.mem.nextNodeId
       , checkEq "DYN12 symlink link1 nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "link1"])
       , checkEq "DYN12 symlink link1 nodePath binds path" (some ["data", "link1"])
           (Fuse.Mem.nodePath? run3.mem 3) ]
    ++ run4.checks
    ++ [ checkDataEq "DYN12 readlink link1 returns t1" "t1".toUTF8 run4.result ]
    ++ outHeaderChecks "DYN12 readlink link1" 4 (Fuse.outHeaderSize + 2) run4.result
    ++ [ checkEq "DYN12 readlink link1 leaves state unchanged" run3.mem run4.mem ]
    ++ [ checkEq "DYN12 snapshotFor binds generation 3" (some (3 : UInt64))
           ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map (fun snapshot =>
             snapshot.generation))
       , checkEq "DYN12 snapshotFor binds ofState snapshot" (some snapA)
           (Fuse.Mem.snapshotFor? stateInstalled scopeA) ]
    ++ snapLink1Checks
    ++ run5.checks
    ++ [ checkDataEq "DYN12 readlink link1 under snapshot returns t1" "t1".toUTF8
          run5.result ]
    ++ outHeaderChecks "DYN12 readlink link1 under snapshot" 5
        (Fuse.outHeaderSize + 2) run5.result
    ++ [ checkEq "DYN12 readlink under snapshot leaves state unchanged"
          stateInstalled run5.mem ]
    ++ run6.checks
    ++ okAttrChecks "DYN12 getattr link1 under snapshot" run6.result (fun out =>
        [ checkEq "DYN12 getattr link1 attrOut binds exact" link1AttrOut out ])
    ++ outHeaderChecks "DYN12 getattr link1 under snapshot" 6
        (Fuse.outHeaderSize + Fuse.attrOutSize) run6.result
    ++ [ checkEq "DYN12 getattr under snapshot leaves state unchanged"
          run5.mem run6.mem
       , checkEq "DYN12 getattr leaves snapshot set unchanged"
          stateInstalled.snapshots run6.mem.snapshots ]
    ++ run7.checks
    ++ okEntryChecks "DYN12 symlink link2 live" run7.result (fun entry =>
        [ checkEq "DYN12 symlink link2 entryOut binds exact" link2EntryOut entry ])
    ++ outHeaderChecks "DYN12 symlink link2 live" 7
        (Fuse.outHeaderSize + Fuse.entryOutSize) run7.result
    ++ [ checkEq "DYN12 symlink link2 clock binds 2" (2 : UInt64) run7.mem.clock
       , checkEq "DYN12 symlink link2 nextNodeId binds 5" (5 : NodeId)
           run7.mem.nextNodeId
       , checkEq "DYN12 symlink link2 nodeId binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run7.mem ["data", "link2"])
       , checkEq "DYN12 symlink link2 nodePath binds path" (some ["data", "link2"])
           (Fuse.Mem.nodePath? run7.mem 4)
       , checkEq "DYN12 live provider retains link1" true
           ((Fuse.Provider.findEntry? run7.mem.provider ["data", "link1"]).isSome)
       , checkEq "DYN12 live symlink keeps installed snapshot set unchanged"
           stateInstalled.snapshots run7.mem.snapshots ]
    ++ liveLink2Checks
    ++ run8.checks
    ++ errorReplyChecks "DYN12 lookup link2 hidden by snapshot" .noent run8.result
    ++ outHeaderChecks "DYN12 lookup link2 hidden by snapshot" 8
        Fuse.outHeaderSize run8.result
    ++ [ checkEq "DYN12 hidden lookup leaves state unchanged" run7.mem run8.mem ]
    ++ run9.checks
    ++ errorReplyChecks "DYN12 readlink node 4 hidden by snapshot" .noent run9.result
    ++ outHeaderChecks "DYN12 readlink node 4 hidden by snapshot" 9
        Fuse.outHeaderSize run9.result
    ++ [ checkEq "DYN12 hidden readlink leaves state unchanged" run8.mem run9.mem ]
    ++ run10.checks
    ++ [ checkDataEq "DYN12 readlink link1 still returns t1" "t1".toUTF8
          run10.result ]
    ++ outHeaderChecks "DYN12 readlink link1 still" 10 (Fuse.outHeaderSize + 2)
        run10.result
    ++ [ checkEq "DYN12 readlink link1 still leaves state unchanged"
          run9.mem run10.mem ]
    ++ run11.checks
    ++ okAttrChecks "DYN12 getattr link1 still" run11.result (fun out =>
        [ checkEq "DYN12 getattr link1 still attrOut binds exact" link1AttrOut out ])
    ++ outHeaderChecks "DYN12 getattr link1 still" 11
        (Fuse.outHeaderSize + Fuse.attrOutSize) run11.result
    ++ [ checkEq "DYN12 getattr link1 still leaves state unchanged"
          run10.mem run11.mem
       , checkEq "DYN12 pre-refresh snapshot set unchanged"
          stateInstalled.snapshots run11.mem.snapshots ]
    ++ [ checkEq "DYN12 old snapshot lookup link2 none" (none : Option Entry)
           lookupOldLink2?
       , checkEq "DYN12 old snapshot lookup link1 some" true
           lookupOldLink1?.isSome
       , checkBool "DYN12 old snapshot list includes link1"
           (oldSnapNames.contains "link1")
       , checkBool "DYN12 old snapshot list excludes link2"
           (!oldSnapNames.contains "link2") ]
    ++ [ checkEq "DYN12 refresh generation binds 4" (4 : UInt64) report.generation
       , checkEq "DYN12 refresh changed binds added link2"
           ([["data", "link2"]] : List Path) report.changed
       , checkEq "DYN12 refresh removed empty" ([] : List Path) report.removed
       , checkEq "DYN12 refresh invalidatedCache empty" ([] : List Path)
           report.invalidatedCache
       , checkBool "DYN12 refresh rebuiltDirectories positive"
           (report.rebuiltDirectories > 0)
       , checkBool "DYN12 refresh copiedEntries positive"
           (report.copiedEntries > 0) ]
    ++ [ checkEq "DYN12 refreshed snapshot binds generation 4"
           (some (4 : UInt64))
           ((Fuse.Mem.snapshotFor? stateRefreshed scopeA).map (fun snapshot =>
             snapshot.generation))
       , checkEq "DYN12 refresh retains link1 binding path" (some (3 : NodeId))
           (Fuse.Mem.nodeId? stateRefreshed ["data", "link1"])
       , checkEq "DYN12 refresh retains link1 nodePath" (some ["data", "link1"])
           (Fuse.Mem.nodePath? stateRefreshed 3)
       , checkEq "DYN12 refresh link1 not retired" false
           (Fuse.Mem.isRetiredNodeId stateRefreshed 3)
       , checkEq "DYN12 refresh drops link2 binding" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateRefreshed ["data", "link2"])
       , checkEq "DYN12 refresh drops node 4 path" (none : Option Path)
           (Fuse.Mem.nodePath? stateRefreshed 4)
       , checkEq "DYN12 refresh retires node 4" true
           (Fuse.Mem.isRetiredNodeId stateRefreshed 4) ]
    ++ [ checkEq "DYN12 old snapshot link2 remains none" (none : Option Entry)
           postOldLookupLink2?
       , checkEq "DYN12 old snapshot link1 remains present" true
           postOldLookupLink1?.isSome
       , checkEq "DYN12 old snapshot value unchanged" (some snapA)
           (some oldSnap) ]
    ++ run12.checks
    ++ okEntryChecks "DYN12 refreshed lookup link2" run12.result (fun entry =>
        [ checkEq "DYN12 refreshed lookup entryOut binds exact"
            refreshedLink2EntryOut entry ])
    ++ outHeaderChecks "DYN12 refreshed lookup link2" 12
        (Fuse.outHeaderSize + Fuse.entryOutSize) run12.result
    ++ [ checkEq "DYN12 refreshed lookup binds fresh node 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? run12.mem ["data", "link2"])
       , checkEq "DYN12 refreshed lookup nodePath binds path"
           (some ["data", "link2"]) (Fuse.Mem.nodePath? run12.mem 5)
       , checkEq "DYN12 fresh node 5 not retired" false
           (Fuse.Mem.isRetiredNodeId run12.mem 5)
       , checkEq "DYN12 fresh node 4 still retired" true
           (Fuse.Mem.isRetiredNodeId run12.mem 4)
       , checkBool "DYN12 nextNodeId monotone after refresh"
           (run12.mem.nextNodeId > stateRefreshed.nextNodeId)
       , checkEq "DYN12 refreshed lookup nextNodeId binds 6" (6 : NodeId)
           run12.mem.nextNodeId ]
    ++ run13.checks
    ++ [ checkDataEq "DYN12 readlink fresh node 5 returns t2" "t2".toUTF8
          run13.result ]
    ++ outHeaderChecks "DYN12 readlink fresh node 5" 13 (Fuse.outHeaderSize + 2)
        run13.result
    ++ [ checkEq "DYN12 readlink fresh node leaves state unchanged"
          run12.mem run13.mem ]
    ++ run14.checks
    ++ errorReplyChecks "DYN12 readlink old node 4 noent" .noent run14.result
    ++ outHeaderChecks "DYN12 readlink old node 4 noent" 14 Fuse.outHeaderSize
        run14.result
    ++ [ checkEq "DYN12 readlink old node leaves state unchanged"
          run13.mem run14.mem ]
    ++ run15.checks
    ++ [ checkDataEq "DYN12 readlink link1 node 3 still returns t1" "t1".toUTF8
          run15.result ]
    ++ outHeaderChecks "DYN12 readlink link1 node 3 still" 15
        (Fuse.outHeaderSize + 2) run15.result
    ++ [ checkEq "DYN12 readlink link1 still leaves state unchanged"
          run14.mem run15.mem ]
  { name := "DYN12", cases := cases }

-- DYN13 -----------------------------------------------------------------------------------------

def dyn13Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "orig"], kind := .virtual origContent, attr := origAttr,
        openPolicy := .mode, writable := true }
  let linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let mknodRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (m : MknodIn) (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.mknod m name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "orig")
  let linkRun := driveRequest run3.session run3.mem
    (linkRequest 4 2 3 uid gid "alias".toUTF8)
  let snapA := Fuse.Provider.Snapshot.ofState linkRun.mem.provider scopeA 5
  let stateInstalled := Fuse.Mem.installSnapshot linkRun.mem snapA
  let desired1 := Fuse.Provider.removeEntry stateInstalled.provider ["data", "alias"]
  let (stateR1, report1) := Fuse.Mem.refreshSnapshot stateInstalled scopeA desired1
  let snapR1 : Fuse.Provider.Snapshot :=
    (Fuse.Mem.snapshotFor? stateR1 scopeA).getD snapA
  let (lookupR1Alias?, _) := Fuse.Provider.Snapshot.lookup snapR1 ["data", "alias"]
  let (lookupR1Orig?, _) := Fuse.Provider.Snapshot.lookup snapR1 ["data", "orig"]
  let lookupAliasRun := driveRequest linkRun.session stateR1
    (lookupRequest 10 2 uid gid "alias")
  let desired2 := Fuse.Provider.removeEntry stateR1.provider ["data", "orig"]
  let (stateR2, report2) := Fuse.Mem.refreshSnapshot stateR1 scopeA desired2
  let lookupOrigRun := driveRequest lookupAliasRun.session stateR2
    (lookupRequest 11 2 uid gid "orig")
  let mknodRun := driveRequest lookupOrigRun.session stateR2
    (mknodRequest 20 2 uid gid
      { mode := 0o100644, rdev := 0, umask := 0, padding := 0 } "fresh".toUTF8)
  let linkedAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let linkedWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let linkedEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := linkedWireAttr }
  let freshAttr : Attr :=
    { ino := 4, size := 0, blocks := 0, atime := 2, mtime := 2, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let freshEntryOut : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := freshAttr }
  let snapshotEntryChecks (label : String) (entry? : Option Entry) :
      List CheckCase :=
    match entry? with
    | some entry =>
      [ checkEq s!"{label} path binds orig" ["data", "orig"] entry.path
      , checkEq s!"{label} kind binds content"
          (NodeKind.virtual origContent) entry.kind
      , checkEq s!"{label} attr binds linked attrs" linkedAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected snapshot entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "DYN13 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "DYN13 setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "DYN13 setup nextNodeId 4" (4 : NodeId) run3.mem.nextNodeId
    , checkEq "DYN13 setup clock 0" (0 : UInt64) run3.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ linkRun.checks
    ++ okEntryChecks "DYN13 link alias" linkRun.result (fun entry =>
        [ checkEq "DYN13 link entryOut binds exact" linkedEntryOut entry ])
    ++ outHeaderChecks "DYN13 link alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ [ checkEq "DYN13 link clock binds 1" (1 : UInt64) linkRun.mem.clock
       , checkEq "DYN13 link nextNodeId stays 4" (4 : NodeId)
           linkRun.mem.nextNodeId
       , checkEq "DYN13 link nodeId orig binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? linkRun.mem ["data", "orig"])
       , checkEq "DYN13 link nodeId alias binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? linkRun.mem ["data", "alias"])
       , checkEq "DYN13 link nodePath 3 binds orig" (some ["data", "orig"])
           (Fuse.Mem.nodePath? linkRun.mem 3) ]
    ++ [ checkEq "DYN13 snapshot A installed generation 5" (some (5 : UInt64))
           ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN13 snapshot A binds ofState value" (some snapA)
           (Fuse.Mem.snapshotFor? stateInstalled scopeA) ]
    ++ [ checkEq "DYN13 refresh1 generation binds 6" (6 : UInt64) report1.generation
       , checkEq "DYN13 refresh1 changed empty" ([] : List Path) report1.changed
       , checkEq "DYN13 refresh1 removed binds alias"
           ([["data", "alias"]] : List Path) report1.removed
       , checkEq "DYN13 refresh1 invalidatedCache empty" ([] : List Path)
           report1.invalidatedCache
       , checkBool "DYN13 refresh1 rebuiltDirectories positive"
           (report1.rebuiltDirectories > 0)
       , checkBool "DYN13 refresh1 copiedEntries positive"
           (report1.copiedEntries > 0) ]
    ++ [ checkEq "DYN13 stateR1 snapshot generation binds 6" (some (6 : UInt64))
           ((Fuse.Mem.snapshotFor? stateR1 scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN13 stateR1 snapshot value is refreshed snapshot" (some snapR1)
           (Fuse.Mem.snapshotFor? stateR1 scopeA)
       , checkEq "DYN13 stateR1 lookup alias none" (none : Option Entry)
           lookupR1Alias?
       , checkEq "DYN13 stateR1 lookup orig path some" true lookupR1Orig?.isSome ]
    ++ snapshotEntryChecks "DYN13 stateR1 snapshot orig" lookupR1Orig?
    ++ [ checkEq "DYN13 stateR1 orig nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? stateR1 ["data", "orig"])
       , checkEq "DYN13 stateR1 orig nodePath binds orig" (some ["data", "orig"])
           (Fuse.Mem.nodePath? stateR1 3)
       , checkEq "DYN13 stateR1 id 3 not retired" false
           (Fuse.Mem.isRetiredNodeId stateR1 3)
       , checkEq "DYN13 stateR1 retired list empty" ([] : List NodeId)
           stateR1.retiredNodeIds
       , checkEq "DYN13 stateR1 alias nodeId absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR1 ["data", "alias"])
       , checkEq "DYN13 stateR1 nextNodeId stays 4" (4 : NodeId)
           stateR1.nextNodeId ]
    ++ lookupAliasRun.checks
    ++ errorReplyChecks "DYN13 lookup alias through refresh" .noent
        lookupAliasRun.result
    ++ outHeaderChecks "DYN13 lookup alias through refresh" 10 Fuse.outHeaderSize
        lookupAliasRun.result
    ++ [ checkEq "DYN13 lookup alias leaves state unchanged"
          stateR1 lookupAliasRun.mem
       , checkEq "DYN13 lookup alias allocates no binding"
          stateR1.nodes lookupAliasRun.mem.nodes
       , checkEq "DYN13 lookup alias keeps nextNodeId 4" (4 : NodeId)
           lookupAliasRun.mem.nextNodeId ]
    ++ [ checkEq "DYN13 refresh2 generation binds 7" (7 : UInt64)
           report2.generation
       , checkEq "DYN13 refresh2 removed binds orig"
           ([["data", "orig"]] : List Path) report2.removed ]
    ++ [ checkEq "DYN13 stateR2 id 3 retired" true
           (Fuse.Mem.isRetiredNodeId stateR2 3)
       , checkEq "DYN13 stateR2 retired list binds 3" ([3] : List NodeId)
           stateR2.retiredNodeIds
       , checkEq "DYN13 stateR2 orig nodeId absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR2 ["data", "orig"])
       , checkEq "DYN13 stateR2 nodePath 3 none" (none : Option Path)
           (Fuse.Mem.nodePath? stateR2 3)
       , checkEq "DYN13 stateR2 nextNodeId stays 4" (4 : NodeId)
           stateR2.nextNodeId
       , checkEq "DYN13 stateR2 snapshot generation binds 7"
           (some (7 : UInt64))
           ((Fuse.Mem.snapshotFor? stateR2 scopeA).map
             (fun snapshot => snapshot.generation)) ]
    ++ lookupOrigRun.checks
    ++ errorReplyChecks "DYN13 lookup orig through refresh" .noent
        lookupOrigRun.result
    ++ outHeaderChecks "DYN13 lookup orig through refresh" 11 Fuse.outHeaderSize
        lookupOrigRun.result
    ++ [ checkEq "DYN13 lookup orig leaves state unchanged"
          stateR2 lookupOrigRun.mem ]
    ++ mknodRun.checks
    ++ okEntryChecks "DYN13 fresh mknod" mknodRun.result (fun entry =>
        [ checkEq "DYN13 fresh mknod entryOut binds exact" freshEntryOut entry ])
    ++ outHeaderChecks "DYN13 fresh mknod" 20
        (Fuse.outHeaderSize + Fuse.entryOutSize) mknodRun.result
    ++ [ checkEq "DYN13 fresh clock binds 2" (2 : UInt64) mknodRun.mem.clock
       , checkEq "DYN13 fresh nextNodeId binds 5" (5 : NodeId)
           mknodRun.mem.nextNodeId
       , checkEq "DYN13 fresh nodeId fresh binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? mknodRun.mem ["data", "fresh"])
       , checkEq "DYN13 fresh nodePath 4 binds fresh" (some ["data", "fresh"])
           (Fuse.Mem.nodePath? mknodRun.mem 4)
       , checkEq "DYN13 fresh id 3 retired" true
           (Fuse.Mem.isRetiredNodeId mknodRun.mem 3)
       , checkEq "DYN13 fresh id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId mknodRun.mem 4)
       , checkEq "DYN13 fresh id 3 never bound" (none : Option Path)
           (Fuse.Mem.nodePath? mknodRun.mem 3) ]
  { name := "DYN13", cases := cases }

-- DYN14 -----------------------------------------------------------------------------------------

def dyn14Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "orig"], kind := .virtual origContent, attr := origAttr,
        openPolicy := .mode, writable := true }
  let linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let openFlagsRequest (unique nodeid : UInt64) (flags : UInt32)
      (uid gid : UInt32) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := .open { flags := flags, openFlags := 0 } }
  let writeRequest (unique fh offset : UInt64) (size : UInt32) (data : ByteArray)
      (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := RequestBody.write
        { fh := fh, offset := offset, size := size, writeFlags := 0, lockOwner := 0,
          flags := 0, padding := 0 } data }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "orig")
  let linkRun := driveRequest run3.session run3.mem
    (linkRequest 4 2 3 uid gid "alias".toUTF8)
  let snapA := Fuse.Provider.Snapshot.ofState linkRun.mem.provider scopeA 5
  let stateInstalled := Fuse.Mem.installSnapshot linkRun.mem snapA
  let openRead := driveRequest linkRun.session stateInstalled
    (openFlagsRequest 5 3 0x0 uid gid)
  let openWrite := driveRequest openRead.session openRead.mem
    (openFlagsRequest 6 3 0x1 uid gid)
  let writeRun := driveRequest openWrite.session openWrite.mem
    (writeRequest 7 2 1 1 (bytesOf [9]) uid gid)
  let (oldOrig?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "orig"]
  let (oldAlias?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "alias"]
  let getattrRun := driveRequest writeRun.session writeRun.mem
    (getattrRequest 8 3 uid gid)
  let readPinned := driveRequest getattrRun.session getattrRun.mem
    (readRequest 9 1 0 16 uid gid)
  let openSnap := driveRequest readPinned.session readPinned.mem
    (openFlagsRequest 10 3 0x0 uid gid)
  let readSnap := driveRequest openSnap.session openSnap.mem
    (readRequest 11 3 0 16 uid gid)
  let (stateR, report) := Fuse.Mem.refreshSnapshot readSnap.mem scopeA
    readSnap.mem.provider
  let snapR : Fuse.Provider.Snapshot :=
    (Fuse.Mem.snapshotFor? stateR scopeA).getD snapA
  let (newOrig?, _) := Fuse.Provider.Snapshot.lookup snapR ["data", "orig"]
  let (newAlias?, _) := Fuse.Provider.Snapshot.lookup snapR ["data", "alias"]
  let (postOldOrig?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "orig"]
  let (postOldAlias?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "alias"]
  let lookupOrigRun := driveRequest openSnap.session stateR
    (lookupRequest 12 2 uid gid "orig")
  let lookupAliasRun := driveRequest lookupOrigRun.session lookupOrigRun.mem
    (lookupRequest 13 2 uid gid "alias")
  let getattr4Run := driveRequest lookupAliasRun.session lookupAliasRun.mem
    (getattrRequest 14 4 uid gid)
  let open4Run := driveRequest getattr4Run.session getattr4Run.mem
    (openFlagsRequest 15 4 0x0 uid gid)
  let read4Run := driveRequest open4Run.session open4Run.mem
    (readRequest 16 4 0 16 uid gid)
  let linkedAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let content2 : VirtualContent := { version := 2, data := bytesOf [1, 9, 3] }
  let updatedAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let oldWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let oldAttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := oldWireAttr }
  let updatedWireAttr4 : Attr :=
    { ino := 4, size := 3, blocks := 0, atime := 0, mtime := 2, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let updatedEntryOut4 : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := updatedWireAttr4 }
  let updatedAttrOut4 : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := updatedWireAttr4 }
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State) :
      List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds updated content"
          (NodeKind.virtual content2) entry.kind
      , checkEq s!"{label} attr binds updated attrs" updatedAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let snapshotEntryChecks (label : String) (entry? : Option Entry)
      (path : Path) (content : VirtualContent) (attr : NodeAttr) : List CheckCase :=
    match entry? with
    | some entry =>
      [ checkEq s!"{label} path binds expected" path entry.path
      , checkEq s!"{label} kind binds content" (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} attr binds stored attr" attr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected snapshot entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "DYN14 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "DYN14 setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "DYN14 setup nextNodeId 4" (4 : NodeId) run3.mem.nextNodeId
    , checkEq "DYN14 setup clock 0" (0 : UInt64) run3.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ linkRun.checks
    ++ okEntryChecks "DYN14 link alias" linkRun.result (fun entry =>
        [ checkEq "DYN14 link nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "DYN14 link nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "DYN14 link ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "DYN14 link alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ [ checkEq "DYN14 link clock binds 1" (1 : UInt64) linkRun.mem.clock
       , checkEq "DYN14 link nodeId orig binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? linkRun.mem ["data", "orig"])
       , checkEq "DYN14 link nodeId alias binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? linkRun.mem ["data", "alias"]) ]
    ++ [ checkEq "DYN14 snapshot A installed generation 5" (some (5 : UInt64))
           ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN14 snapshot A binds ofState value" (some snapA)
           (Fuse.Mem.snapshotFor? stateInstalled scopeA) ]
    ++ openRead.checks
    ++ okOpenChecks "DYN14 open read fh 1" openRead.result (fun out =>
        [ checkEq "DYN14 open read fh 1" (1 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN14 open read fh 1" 5
        (Fuse.outHeaderSize + Fuse.openOutSize) openRead.result
    ++ [ checkEq "DYN14 open read handle 1 binds snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual origContent })
          (openRead.mem.handles.findHandle? 1) ]
    ++ openWrite.checks
    ++ okOpenChecks "DYN14 open write fh 2" openWrite.result (fun out =>
        [ checkEq "DYN14 open write fh 2" (2 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN14 open write fh 2" 6
        (Fuse.outHeaderSize + Fuse.openOutSize) openWrite.result
    ++ [ checkEq "DYN14 open write handle 2 binds writable"
          (some { fh := 2, nodeId := 3, payload := .writableVirtual false })
          (openWrite.mem.handles.findHandle? 2)
       , checkEq "DYN14 open write nextFh binds 3" (3 : UInt64)
           openWrite.mem.handles.nextFh ]
    ++ writeRun.checks
    ++ match writeRun.result with
       | .ok (.write out) =>
         [ checkEq "DYN14 write reply size binds 1" (1 : UInt32) out.size
         , checkEq "DYN14 write reply padding zero" (0 : UInt32) out.padding ]
       | other => [ failCase "DYN14 write reply"
                      s!"expected ok write reply, observed {repr other}" ]
    ++ outHeaderChecks "DYN14 write" 7 (Fuse.outHeaderSize + Fuse.writeOutSize)
        writeRun.result
    ++ [ checkEq "DYN14 write clock binds 2" (2 : UInt64) writeRun.mem.clock
       , checkEq "DYN14 write handles unchanged" openWrite.mem.handles
           writeRun.mem.handles ]
    ++ storedChecks "DYN14 live write orig stored" ["data", "orig"] writeRun.mem
    ++ storedChecks "DYN14 live write alias stored" ["data", "alias"] writeRun.mem
    ++ snapshotEntryChecks "DYN14 old snapshot orig" oldOrig? ["data", "orig"]
        origContent linkedAttr
    ++ snapshotEntryChecks "DYN14 old snapshot alias" oldAlias? ["data", "alias"]
        origContent linkedAttr
    ++ getattrRun.checks
    ++ okAttrChecks "DYN14 getattr through snapshot A" getattrRun.result (fun out =>
        [ checkEq "DYN14 getattr snapshot A attrOut binds old" oldAttrOut out ])
    ++ outHeaderChecks "DYN14 getattr through snapshot A" 8
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattrRun.result
    ++ [ checkEq "DYN14 getattr through snapshot A leaves state unchanged"
          writeRun.mem getattrRun.mem ]
    ++ readPinned.checks
    ++ okDataChecks "DYN14 read pinned fh 1" readPinned.result (fun bytes =>
        [ checkBytesEq "DYN14 read pinned bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN14 read pinned fh 1" 9 (Fuse.outHeaderSize + 3)
        readPinned.result
    ++ [ checkEq "DYN14 read pinned leaves state unchanged"
          getattrRun.mem readPinned.mem ]
    ++ openSnap.checks
    ++ okOpenChecks "DYN14 new read open under snapshot" openSnap.result (fun out =>
        [ checkEq "DYN14 new read open fh 3" (3 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN14 new read open under snapshot" 10
        (Fuse.outHeaderSize + Fuse.openOutSize) openSnap.result
    ++ [ checkEq "DYN14 new read open handle 3 pins old snapshot"
          (some { fh := 3, nodeId := 3, payload := .virtual origContent })
          (openSnap.mem.handles.findHandle? 3)
       , checkEq "DYN14 new read open nextFh binds 4" (4 : UInt64)
           openSnap.mem.handles.nextFh
       , checkEq "DYN14 new read open clock stays 2" (2 : UInt64)
           openSnap.mem.clock ]
    ++ readSnap.checks
    ++ okDataChecks "DYN14 read fh 3 old snapshot" readSnap.result (fun bytes =>
        [ checkBytesEq "DYN14 read fh 3 old bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN14 read fh 3 old snapshot" 11 (Fuse.outHeaderSize + 3)
        readSnap.result
    ++ [ checkEq "DYN14 read fh 3 leaves state unchanged" openSnap.mem readSnap.mem ]
    ++ [ checkEq "DYN14 refresh generation binds 6" (6 : UInt64) report.generation
       , checkEq "DYN14 refresh changed binds both group paths"
           ([["data", "alias"], ["data", "orig"]] : List Path) report.changed
       , checkEq "DYN14 refresh removed empty" ([] : List Path) report.removed
       , checkEq "DYN14 refresh invalidatedCache empty" ([] : List Path)
           report.invalidatedCache
       , checkBool "DYN14 refresh rebuiltDirectories positive"
           (report.rebuiltDirectories > 0)
       , checkBool "DYN14 refresh copiedEntries positive"
           (report.copiedEntries > 0) ]
    ++ [ checkEq "DYN14 stateR snapshot generation binds 6" (some (6 : UInt64))
           ((Fuse.Mem.snapshotFor? stateR scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN14 stateR orig nodeId dropped" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR ["data", "orig"])
       , checkEq "DYN14 stateR alias nodeId dropped" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR ["data", "alias"])
       , checkEq "DYN14 stateR nodePath 3 none" (none : Option Path)
           (Fuse.Mem.nodePath? stateR 3)
       , checkEq "DYN14 stateR id 3 retired" true
           (Fuse.Mem.isRetiredNodeId stateR 3)
       , checkEq "DYN14 stateR retired list binds 3 once" ([3] : List NodeId)
           stateR.retiredNodeIds
       , checkEq "DYN14 stateR nextNodeId stays 4" (4 : NodeId)
           stateR.nextNodeId
       , checkEq "DYN14 stateR handles unchanged" readSnap.mem.handles
           stateR.handles ]
    ++ snapshotEntryChecks "DYN14 refreshed snapshot orig" newOrig?
        ["data", "orig"] content2 updatedAttr
    ++ snapshotEntryChecks "DYN14 refreshed snapshot alias" newAlias?
        ["data", "alias"] content2 updatedAttr
    ++ snapshotEntryChecks "DYN14 old snapshot orig immutable" postOldOrig?
        ["data", "orig"] origContent linkedAttr
    ++ snapshotEntryChecks "DYN14 old snapshot alias immutable" postOldAlias?
        ["data", "alias"] origContent linkedAttr
    ++ lookupOrigRun.checks
    ++ okEntryChecks "DYN14 refreshed lookup orig" lookupOrigRun.result (fun entry =>
        [ checkEq "DYN14 refreshed lookup orig entryOut binds 4"
            updatedEntryOut4 entry ])
    ++ outHeaderChecks "DYN14 refreshed lookup orig" 12
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupOrigRun.result
    ++ [ checkEq "DYN14 refreshed lookup orig nodeId binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? lookupOrigRun.mem ["data", "orig"])
       , checkEq "DYN14 refreshed lookup orig nodePath binds orig"
           (some ["data", "orig"]) (Fuse.Mem.nodePath? lookupOrigRun.mem 4)
       , checkEq "DYN14 refreshed lookup orig nextNodeId binds 5" (5 : NodeId)
           lookupOrigRun.mem.nextNodeId
       , checkEq "DYN14 refreshed lookup orig id 3 still retired" true
           (Fuse.Mem.isRetiredNodeId lookupOrigRun.mem 3)
       , checkEq "DYN14 refreshed lookup orig id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId lookupOrigRun.mem 4) ]
    ++ lookupAliasRun.checks
    ++ okEntryChecks "DYN14 refreshed lookup alias" lookupAliasRun.result (fun entry =>
        [ checkEq "DYN14 refreshed lookup alias entryOut binds 4"
            updatedEntryOut4 entry ])
    ++ outHeaderChecks "DYN14 refreshed lookup alias" 13
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupAliasRun.result
    ++ [ checkEq "DYN14 refreshed lookup alias nodeId binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? lookupAliasRun.mem ["data", "alias"])
       , checkEq "DYN14 refreshed lookup alias nodePath binds orig first"
           (some ["data", "orig"]) (Fuse.Mem.nodePath? lookupAliasRun.mem 4)
       , checkEq "DYN14 refreshed lookup alias nextNodeId stays 5" (5 : NodeId)
           lookupAliasRun.mem.nextNodeId
       , checkEq "DYN14 refreshed lookup alias id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId lookupAliasRun.mem 4) ]
    ++ getattr4Run.checks
    ++ okAttrChecks "DYN14 getattr node 4" getattr4Run.result (fun out =>
        [ checkEq "DYN14 getattr node 4 attrOut binds updated" updatedAttrOut4 out ])
    ++ outHeaderChecks "DYN14 getattr node 4" 14
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattr4Run.result
    ++ [ checkEq "DYN14 getattr node 4 leaves state unchanged"
          lookupAliasRun.mem getattr4Run.mem ]
    ++ open4Run.checks
    ++ okOpenChecks "DYN14 open node 4" open4Run.result (fun out =>
        [ checkEq "DYN14 open node 4 fh 4" (4 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN14 open node 4" 15
        (Fuse.outHeaderSize + Fuse.openOutSize) open4Run.result
    ++ [ checkEq "DYN14 open node 4 handle binds updated content"
          (some { fh := 4, nodeId := 4, payload := .virtual content2 })
          (open4Run.mem.handles.findHandle? 4)
       , checkEq "DYN14 open node 4 nextFh binds 5" (5 : UInt64)
           open4Run.mem.handles.nextFh ]
    ++ read4Run.checks
    ++ okDataChecks "DYN14 read fh 4" read4Run.result (fun bytes =>
        [ checkBytesEq "DYN14 read fh 4 bytes" (bytesOf [1, 9, 3]) bytes ])
    ++ outHeaderChecks "DYN14 read fh 4" 16 (Fuse.outHeaderSize + 3) read4Run.result
    ++ [ checkEq "DYN14 read fh 4 leaves state unchanged" open4Run.mem read4Run.mem
       , checkEq "DYN14 id 3 never bound after refresh" (none : Option Path)
           (Fuse.Mem.nodePath? read4Run.mem 3) ]
  { name := "DYN14", cases := cases }

-- Extended attribute helpers

def xattrSetRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (s : SetxattrIn) (name value : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .setxattr s name value }

def xattrGetRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (size : UInt32) (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .getxattr { size := size, padding := 0 } name }

def xattrListRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (size : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .listxattr { size := size, padding := 0 } }

def xattrRemoveRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid, body := .removexattr name }

def okXattrSizeChecks (label : String) (expectedSize : UInt32)
    (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .ok reply =>
    [ checkEq s!"{label} xattrSize reply binds size and padding"
        (Reply.xattrSize { size := expectedSize, padding := 0 }) reply ]
  | .error errno =>
    [ failCase s!"{label} xattrSize reply"
        s!"expected xattrSize {expectedSize}, observed error {repr errno}" ]

def xattrStoredChecks (label : String) (state : Fuse.Mem.State) (path : Path)
    (expectedKind : NodeKind) (expectedAttr : NodeAttr) (expectedPolicy : OpenPolicy)
    (expectedWritable : Bool) : List CheckCase :=
  match Fuse.Provider.findEntry? state.provider path with
  | some entry =>
    [ checkEq s!"{label} stored path" path entry.path
    , checkEq s!"{label} stored kind" expectedKind entry.kind
    , checkEq s!"{label} stored attr" expectedAttr entry.attr
    , checkEq s!"{label} stored openPolicy" expectedPolicy entry.openPolicy
    , checkEq s!"{label} stored contentVersion" (0 : UInt64) entry.contentVersion
    , checkEq s!"{label} stored writable" expectedWritable entry.writable ]
  | none =>
    [ failCase s!"{label} stored entry"
        s!"expected entry at {repr path}, observed none" ]

-- DYN15 -----------------------------------------------------------------------------------------

def dyn15Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let nul : ByteArray := ByteArray.mk #[(0 : UInt8)]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let snapA := Fuse.Provider.Snapshot.ofState run3.mem.provider scopeA 5
  let stateInstalled := Fuse.Mem.installSnapshot run3.mem snapA
  let run10 := driveRequest run3.session stateInstalled
    (xattrGetRequest 10 3 uid gid 0 "user.k".toUTF8)
  let run11 := driveRequest run10.session run10.mem
    (xattrListRequest 11 3 uid gid 0)
  let run12 := driveRequest run11.session run11.mem
    (xattrSetRequest 12 3 uid gid
      { size := 2, flags := 0, setxattrFlags := 0, padding := 0 }
      "user.k".toUTF8 (bytesOf [118, 49]))
  let run13 := driveRequest run12.session run12.mem
    (xattrGetRequest 13 3 uid gid 0 "user.k".toUTF8)
  let run14 := driveRequest run13.session run13.mem
    (xattrListRequest 14 3 uid gid 0)
  let (stateR, report1) := Fuse.Mem.refreshSnapshot run14.mem scopeA
    run14.mem.provider
  let snap6 : Fuse.Provider.Snapshot :=
    (Fuse.Mem.snapshotFor? stateR scopeA).getD snapA
  let (lookup6?, _) := Fuse.Provider.Snapshot.lookup snap6 ["data", "f"]
  let run15 := driveRequest run14.session stateR (lookupRequest 15 2 uid gid "f")
  let run16 := driveRequest run15.session run15.mem
    (xattrGetRequest 16 4 uid gid 0 "user.k".toUTF8)
  let run17 := driveRequest run16.session run16.mem
    (xattrGetRequest 17 4 uid gid 2 "user.k".toUTF8)
  let run18 := driveRequest run17.session run17.mem
    (xattrListRequest 18 4 uid gid 0)
  let run19 := driveRequest run18.session run18.mem
    (xattrListRequest 19 4 uid gid 7)
  let run20 := driveRequest run19.session run19.mem (getattrRequest 20 3 uid gid)
  let run23 := driveRequest run20.session run20.mem
    (xattrRemoveRequest 23 4 uid gid "user.k".toUTF8)
  let run24 := driveRequest run23.session run23.mem
    (xattrGetRequest 24 4 uid gid 2 "user.k".toUTF8)
  let (stateR2, report2) := Fuse.Mem.refreshSnapshot run24.mem scopeA
    run24.mem.provider
  let snap7 : Fuse.Provider.Snapshot :=
    (Fuse.Mem.snapshotFor? stateR2 scopeA).getD snap6
  let (lookup7?, _) := Fuse.Provider.Snapshot.lookup snap7 ["data", "f"]
  let run25 := driveRequest run24.session stateR2 (lookupRequest 25 2 uid gid "f")
  let run26 := driveRequest run25.session run25.mem
    (xattrGetRequest 26 5 uid gid 0 "user.k".toUTF8)
  let run27 := driveRequest run26.session run26.mem (xattrListRequest 27 5 uid gid 0)
  let old6 := driveRequest run27.session run18.mem
    (xattrGetRequest 28 4 uid gid 2 "user.k".toUTF8)
  let old5 := driveRequest run27.session run12.mem
    (xattrGetRequest 29 3 uid gid 0 "user.k".toUTF8)
  let run30 := driveRequest run27.session run27.mem (getattrRequest 30 4 uid gid)
  let updatedAttr1 : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let updatedAttr2 : NodeAttr :=
    { updatedAttr1 with ctime := 2 }
  let snapEntryChecks (label : String) (entry? : Option Entry)
      (attr : NodeAttr) : List CheckCase :=
    match entry? with
    | some entry =>
      [ checkEq s!"{label} path" ["data", "f"] entry.path
      , checkEq s!"{label} kind binds content" (NodeKind.virtual fContent) entry.kind
      , checkEq s!"{label} attr binds ctime" attr entry.attr
      , checkEq s!"{label} openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let wireAttr4 : Attr :=
    { ino := 4, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let entryOut4 : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := wireAttr4 }
  let wireAttr5 : Attr := { wireAttr4 with ino := 5, ctime := 2 }
  let entryOut5 : EntryOut := { entryOut4 with nodeid := 5, attr := wireAttr5 }
  let cases : List CheckCase :=
    [ checkEq "DYN15 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "DYN15 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "DYN15 setup nextNodeId binds 4" (4 : NodeId) run3.mem.nextNodeId
    , checkEq "DYN15 setup clock binds 0" (0 : UInt64) run3.mem.clock
    , checkEq "DYN15 snapshot A installed generation 5" (some (5 : UInt64))
        ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map
          (fun snapshot => snapshot.generation))
    , checkEq "DYN15 snapshot A binds ofState value" (some snapA)
        (Fuse.Mem.snapshotFor? stateInstalled scopeA)
    , checkEq "DYN15 snapshot A keeps f node 3" (some (3 : NodeId))
        (Fuse.Mem.nodeId? stateInstalled ["data", "f"]) ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ run10.checks
    ++ errorReplyChecks "DYN15 baseline get user.k nodata" .nodata run10.result
    ++ outHeaderChecks "DYN15 baseline get user.k nodata" 10 Fuse.outHeaderSize
        run10.result
    ++ [ checkEq "DYN15 baseline get leaves state unchanged" stateInstalled run10.mem ]
    ++ run11.checks
    ++ okXattrSizeChecks "DYN15 baseline list empty" 0 run11.result
    ++ outHeaderChecks "DYN15 baseline list empty" 11
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run11.result
    ++ [ checkEq "DYN15 baseline list leaves state unchanged" stateInstalled run11.mem ]
    ++ run12.checks
    ++ okEmptyChecks "DYN15 step A set user.k" run12.result
    ++ outHeaderChecks "DYN15 step A set user.k" 12 Fuse.outHeaderSize run12.result
    ++ [ checkEq "DYN15 step A clock binds 1" (1 : UInt64) run12.mem.clock
       , checkEq "DYN15 step A f node binding kept" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run12.mem ["data", "f"])
       , checkEq "DYN15 step A snapshots unchanged" run11.mem.snapshots
           run12.mem.snapshots
       , checkEq "DYN15 step A nodePath 3 binds f" (some ["data", "f"])
           (Fuse.Mem.nodePath? run12.mem 3) ]
    ++ xattrStoredChecks "DYN15 step A f" run12.mem ["data", "f"]
        (NodeKind.virtual fContent) updatedAttr1 OpenPolicy.mode true
    ++ run13.checks
    ++ errorReplyChecks "DYN15 step A old snapshot get nodata" .nodata run13.result
    ++ outHeaderChecks "DYN15 step A old snapshot get nodata" 13 Fuse.outHeaderSize
        run13.result
    ++ [ checkEq "DYN15 step A old snapshot get leaves state unchanged"
          run12.mem run13.mem ]
    ++ run14.checks
    ++ okXattrSizeChecks "DYN15 step A old snapshot list empty" 0 run14.result
    ++ outHeaderChecks "DYN15 step A old snapshot list empty" 14
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run14.result
    ++ [ checkEq "DYN15 step A old snapshot list leaves state unchanged"
          run13.mem run14.mem ]
    ++ [ checkEq "DYN15 refresh1 generation binds 6" (6 : UInt64) report1.generation
       , checkEq "DYN15 refresh1 changed binds f" ([["data", "f"]] : List Path)
           report1.changed
       , checkEq "DYN15 refresh1 removed empty" ([] : List Path) report1.removed
       , checkEq "DYN15 refresh1 invalidatedCache empty" ([] : List Path)
           report1.invalidatedCache
       , checkBool "DYN15 refresh1 rebuiltDirectories positive"
           (report1.rebuiltDirectories > 0)
       , checkBool "DYN15 refresh1 copiedEntries positive"
           (report1.copiedEntries > 0) ]
    ++ [ checkEq "DYN15 stateR snapshot generation binds 6" (some (6 : UInt64))
           ((Fuse.Mem.snapshotFor? stateR scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN15 stateR f binding dropped" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR ["data", "f"])
       , checkEq "DYN15 stateR nodePath 3 none" (none : Option Path)
           (Fuse.Mem.nodePath? stateR 3)
       , checkEq "DYN15 stateR id 3 retired" true
           (Fuse.Mem.isRetiredNodeId stateR 3)
       , checkEq "DYN15 stateR retired list binds 3" ([3] : List NodeId)
           stateR.retiredNodeIds
       , checkEq "DYN15 stateR nextNodeId stays 4" (4 : NodeId)
           stateR.nextNodeId ]
    ++ snapEntryChecks "DYN15 refreshed snapshot gen 6" lookup6? updatedAttr1
    ++ run15.checks
    ++ okEntryChecks "DYN15 refreshed lookup f" run15.result (fun entry =>
        [ checkEq "DYN15 refreshed lookup f entryOut binds 4" entryOut4 entry ])
    ++ outHeaderChecks "DYN15 refreshed lookup f" 15
        (Fuse.outHeaderSize + Fuse.entryOutSize) run15.result
    ++ [ checkEq "DYN15 refreshed lookup f nodeId binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run15.mem ["data", "f"])
       , checkEq "DYN15 refreshed lookup f nodePath binds f" (some ["data", "f"])
           (Fuse.Mem.nodePath? run15.mem 4)
       , checkEq "DYN15 refreshed lookup f nextNodeId binds 5" (5 : NodeId)
           run15.mem.nextNodeId
       , checkEq "DYN15 refreshed lookup f id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId run15.mem 4)
       , checkEq "DYN15 refreshed lookup f id 3 still retired" true
           (Fuse.Mem.isRetiredNodeId run15.mem 3) ]
    ++ run16.checks
    ++ okXattrSizeChecks "DYN15 step A get user.k size query" 2 run16.result
    ++ outHeaderChecks "DYN15 step A get user.k size query" 16
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run16.result
    ++ [ checkEq "DYN15 step A get leaves state unchanged" run15.mem run16.mem ]
    ++ run17.checks
    ++ okDataChecks "DYN15 step A get user.k bytes" run17.result (fun bytes =>
        [ checkBytesEq "DYN15 step A get user.k binds v1" (bytesOf [118, 49]) bytes ])
    ++ outHeaderChecks "DYN15 step A get user.k bytes" 17 (Fuse.outHeaderSize + 2)
        run17.result
    ++ [ checkEq "DYN15 step A get leaves state unchanged" run16.mem run17.mem ]
    ++ run18.checks
    ++ okXattrSizeChecks "DYN15 step A list size query" 7 run18.result
    ++ outHeaderChecks "DYN15 step A list size query" 18
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run18.result
    ++ [ checkEq "DYN15 step A list leaves state unchanged" run17.mem run18.mem ]
    ++ run19.checks
    ++ okDataChecks "DYN15 step A list payload" run19.result (fun payload =>
        [ checkBytesEq "DYN15 step A list payload binds user.k and NUL"
            ("user.k".toUTF8.append nul) payload ])
    ++ outHeaderChecks "DYN15 step A list payload" 19 (Fuse.outHeaderSize + 7)
        run19.result
    ++ [ checkEq "DYN15 step A list leaves state unchanged" run18.mem run19.mem ]
    ++ run20.checks
    ++ errorReplyChecks "DYN15 retired id 3 getattr noent" .noent run20.result
    ++ outHeaderChecks "DYN15 retired id 3 getattr noent" 20 Fuse.outHeaderSize
        run20.result
    ++ [ checkEq "DYN15 retired id 3 getattr leaves state unchanged" run19.mem run20.mem ]
    ++ run23.checks
    ++ okEmptyChecks "DYN15 step B remove user.k" run23.result
    ++ outHeaderChecks "DYN15 step B remove user.k" 23 Fuse.outHeaderSize run23.result
    ++ [ checkEq "DYN15 step B clock binds 2" (2 : UInt64) run23.mem.clock
       , checkEq "DYN15 step B f node binding kept" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run23.mem ["data", "f"])
       , checkEq "DYN15 step B nextNodeId stays 5" (5 : NodeId) run23.mem.nextNodeId
       , checkEq "DYN15 step B snapshots unchanged" run20.mem.snapshots
           run23.mem.snapshots ]
    ++ xattrStoredChecks "DYN15 step B f" run23.mem ["data", "f"]
        (NodeKind.virtual fContent) updatedAttr2 OpenPolicy.mode true
    ++ run24.checks
    ++ okDataChecks "DYN15 step B gen 6 snapshot still serves v1" run24.result
        (fun bytes =>
          [ checkBytesEq "DYN15 step B gen 6 snapshot still serves v1 bytes"
              (bytesOf [118, 49]) bytes ])
    ++ outHeaderChecks "DYN15 step B gen 6 snapshot still serves v1" 24
        (Fuse.outHeaderSize + 2) run24.result
    ++ [ checkEq "DYN15 step B get leaves state unchanged" run23.mem run24.mem ]
    ++ [ checkEq "DYN15 refresh2 generation binds 7" (7 : UInt64) report2.generation
       , checkEq "DYN15 refresh2 changed binds f" ([["data", "f"]] : List Path)
           report2.changed
       , checkEq "DYN15 refresh2 removed empty" ([] : List Path) report2.removed
       , checkEq "DYN15 refresh2 invalidatedCache empty" ([] : List Path)
           report2.invalidatedCache
       , checkBool "DYN15 refresh2 rebuiltDirectories positive"
           (report2.rebuiltDirectories > 0)
       , checkBool "DYN15 refresh2 copiedEntries positive"
           (report2.copiedEntries > 0) ]
    ++ [ checkEq "DYN15 stateR2 snapshot generation binds 7" (some (7 : UInt64))
           ((Fuse.Mem.snapshotFor? stateR2 scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "DYN15 stateR2 f binding dropped" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateR2 ["data", "f"])
       , checkEq "DYN15 stateR2 nodePath 4 none" (none : Option Path)
           (Fuse.Mem.nodePath? stateR2 4)
       , checkEq "DYN15 stateR2 id 4 retired" true
           (Fuse.Mem.isRetiredNodeId stateR2 4)
       , checkEq "DYN15 stateR2 retired list binds 3 and 4" ([3, 4] : List NodeId)
           stateR2.retiredNodeIds
       , checkEq "DYN15 stateR2 nextNodeId stays 5" (5 : NodeId)
           stateR2.nextNodeId ]
    ++ snapEntryChecks "DYN15 refreshed snapshot gen 7" lookup7? updatedAttr2
    ++ run25.checks
    ++ okEntryChecks "DYN15 refreshed lookup f gen 7" run25.result (fun entry =>
        [ checkEq "DYN15 refreshed lookup f gen 7 entryOut binds 5" entryOut5 entry ])
    ++ outHeaderChecks "DYN15 refreshed lookup f gen 7" 25
        (Fuse.outHeaderSize + Fuse.entryOutSize) run25.result
    ++ [ checkEq "DYN15 refreshed lookup f gen 7 nodeId binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? run25.mem ["data", "f"])
       , checkEq "DYN15 refreshed lookup f gen 7 nodePath binds f"
           (some ["data", "f"]) (Fuse.Mem.nodePath? run25.mem 5)
       , checkEq "DYN15 refreshed lookup f gen 7 nextNodeId binds 6" (6 : NodeId)
           run25.mem.nextNodeId
       , checkEq "DYN15 refreshed lookup f gen 7 id 5 not retired" false
           (Fuse.Mem.isRetiredNodeId run25.mem 5)
       , checkEq "DYN15 refreshed lookup f gen 7 id 3 retired" true
           (Fuse.Mem.isRetiredNodeId run25.mem 3)
       , checkEq "DYN15 refreshed lookup f gen 7 id 4 retired" true
           (Fuse.Mem.isRetiredNodeId run25.mem 4) ]
    ++ run26.checks
    ++ errorReplyChecks "DYN15 gen 7 get user.k nodata" .nodata run26.result
    ++ outHeaderChecks "DYN15 gen 7 get user.k nodata" 26 Fuse.outHeaderSize
        run26.result
    ++ [ checkEq "DYN15 gen 7 get leaves state unchanged" run25.mem run26.mem ]
    ++ run27.checks
    ++ okXattrSizeChecks "DYN15 gen 7 list empty" 0 run27.result
    ++ outHeaderChecks "DYN15 gen 7 list empty" 27
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run27.result
    ++ [ checkEq "DYN15 gen 7 list leaves state unchanged" run25.mem run27.mem ]
    ++ old6.checks
    ++ okDataChecks "DYN15 old gen 6 snapshot immutable" old6.result (fun bytes =>
        [ checkBytesEq "DYN15 old gen 6 snapshot still returns v1"
            (bytesOf [118, 49]) bytes ])
    ++ outHeaderChecks "DYN15 old gen 6 snapshot immutable" 28
        (Fuse.outHeaderSize + 2) old6.result
    ++ [ checkEq "DYN15 old gen 6 get leaves state unchanged" run18.mem old6.mem ]
    ++ old5.checks
    ++ errorReplyChecks "DYN15 old gen 5 snapshot immutable" .nodata old5.result
    ++ outHeaderChecks "DYN15 old gen 5 snapshot immutable" 29 Fuse.outHeaderSize
        old5.result
    ++ [ checkEq "DYN15 old gen 5 get leaves state unchanged" run12.mem old5.mem ]
    ++ run30.checks
    ++ errorReplyChecks "DYN15 retired id 4 getattr noent" .noent run30.result
    ++ outHeaderChecks "DYN15 retired id 4 getattr noent" 30 Fuse.outHeaderSize
        run30.result
    ++ [ checkEq "DYN15 retired id 4 getattr leaves state unchanged" run27.mem
          run30.mem
       , checkEq "DYN15 retired ids 3 and 4 never rebound"
          ([none, none] : List (Option Path))
          [Fuse.Mem.nodePath? run30.mem 3, Fuse.Mem.nodePath? run30.mem 4]
       , checkEq "DYN15 final retired list binds 3 and 4" ([3, 4] : List NodeId)
           run30.mem.retiredNodeIds
       , checkEq "DYN15 final f binding stays 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? run30.mem ["data", "f"]) ]
  { name := "DYN15", cases := cases }

-- Extended request helpers

def openFlagsRequest (unique nodeid : UInt64) (flags : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .open { flags := flags, openFlags := 0 } }

def writeRequest (unique fh offset : UInt64) (size : UInt32) (data : ByteArray)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.write
      { fh := fh, offset := offset, size := size, writeFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } data }

def lseekRequest (unique fh offset : UInt64) (whence : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .lseek { fh := fh, offset := offset, whence := whence, padding := 0 } }

def readdirplusRequest (unique fh offset : UInt64) (size : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.readdirplus
      { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } }

def replyReaddirplus? (result : Except Errno Reply) : Option (List DirentPlus) :=
  match result with
  | .ok (.readdirplus entries) => some entries
  | _ => none

def okReaddirplusChecks (label : String) (result : Except Errno Reply)
    (f : List DirentPlus → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.readdirplus entries) => f entries
  | other =>
    [ failCase s!"{label} readdirplus reply"
        s!"expected ok readdirplus reply, observed {repr other}" ]

def okLseekChecks (label : String) (expected : UInt64)
    (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .ok reply =>
    [ checkEq s!"{label} reply binds lseek offset"
        (Reply.lseek { offset := expected }) reply ]
  | .error errno =>
    [ failCase s!"{label} lseek reply"
        s!"expected lseek offset {expected}, observed error {repr errno}" ]

def mkDirentPlus (nodeId : UInt64) (attr : Attr) (off : UInt64)
    (direntType : UInt32) (name : ByteArray) : DirentPlus :=
  { entry :=
      { nodeid := nodeId, generation := 0, entryValid := 0, attrValid := 0,
        entryValidNsec := 0, attrValidNsec := 0, attr := attr },
    ino := nodeId, off := off, direntType := direntType, name := name }

-- DYN16 -----------------------------------------------------------------------------------------

def dyn16Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let snapA := Fuse.Provider.Snapshot.ofState run3.mem.provider scopeA 2
  let stateInstalled := Fuse.Mem.installSnapshot run3.mem snapA
  let run4 := driveRequest run3.session stateInstalled (opendirRequest 4 2 uid gid)
  let run5 := driveRequest run4.session run4.mem (openRequest 5 3 uid gid)
  let run6 := driveRequest run5.session run5.mem (openFlagsRequest 6 3 0x1 uid gid)
  let setupState := run6.mem
  let placeholderAttr (nodeId : UInt64) : Attr :=
    { ino := nodeId, size := 0, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x8000, nlink := 0,
      uid := 0, gid := 0, rdev := 0, blksize := 4096, flags := 0 }
  let oldFileWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let newFileWireAttr : Attr :=
    { ino := 5, size := 4, blocks := 0, atime := 0, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let oldPlus : List DirentPlus :=
    [ mkDirentPlus 4 (placeholderAttr 4) 1 8 ".metadata.json".toUTF8
    , mkDirentPlus 3 oldFileWireAttr 2 8 "f".toUTF8 ]
  let newPlus : List DirentPlus :=
    [ mkDirentPlus 4 (placeholderAttr 4) 1 8 ".metadata.json".toUTF8
    , mkDirentPlus 5 newFileWireAttr 2 8 "f".toUTF8 ]
  let oldDirents : List Dirent :=
    [ { ino := 4, off := 1, direntType := 8, name := ".metadata.json".toUTF8 }
    , { ino := 3, off := 2, direntType := 8, name := "f".toUTF8 } ]
  let plusHeaderLen (records : List DirentPlus) : Nat :=
    Fuse.outHeaderSize +
      records.foldl (fun acc record => acc + Fuse.direntPlusSize record.name.size) 0
  let writeRun := driveRequest run6.session setupState
    (writeRequest 7 2 0 4 (bytesOf [9, 8, 7, 6]) uid gid)
  let postWriteState := writeRun.mem
  let writtenContent : VirtualContent :=
    { version := 2, data := bytesOf [9, 8, 7, 6] }
  let writtenAttr : NodeAttr :=
    { ino := 20, size := 4, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let lseekOk (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (fh offset : UInt64) (whence : UInt32) (expected : UInt64) : List CheckCase :=
    let run := driveRequest run6.session state (lseekRequest unique fh offset whence uid gid)
    run.checks ++ okLseekChecks label expected run.result
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.lseekOutSize) run.result
    ++ [ checkEq s!"{label} leaves state unchanged" state run.mem ]
  let lseekErr (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (fh offset : UInt64) (whence : UInt32) (expected : Errno) : List CheckCase :=
    let run := driveRequest run6.session state (lseekRequest unique fh offset whence uid gid)
    run.checks ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} leaves state unchanged" state run.mem ]
  let (stateR, report) :=
    Fuse.Mem.refreshSnapshot postWriteState scopeA postWriteState.provider
  let readPlusOld := driveRequest run6.session stateR
    (readdirplusRequest 12 1 0 4096 uid gid)
  let readOld := driveRequest run6.session stateR
    (readdirRequest 13 1 0 4096 uid gid)
  let openNew := driveRequest run6.session stateR (opendirRequest 14 2 uid gid)
  let stateNewOpen := openNew.mem
  let readPlusNew := driveRequest openNew.session stateNewOpen
    (readdirplusRequest 15 2 0 4096 uid gid)
  let readPlusOldAgain := driveRequest openNew.session stateNewOpen
    (readdirplusRequest 16 1 0 4096 uid gid)
  let lookupF := driveRequest run6.session stateNewOpen (lookupRequest 20 2 uid gid "f")
  let openReadNew := driveRequest run6.session stateNewOpen (openRequest 21 5 uid gid)
  let stateReadOpen := openReadNew.mem
  let openWriteNew := driveRequest run6.session stateReadOpen
    (openFlagsRequest 24 5 0x1 uid gid)
  let stateWriteOpen := openWriteNew.mem
  let cases : List CheckCase :=
    [ checkEq "DYN16 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "DYN16 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "DYN16 setup snapshot A installed generation 2" (some (2 : UInt64))
        ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map
          (fun snapshot => snapshot.generation))
    , checkEq "DYN16 setup snapshot A binds ofState value" (some snapA)
        (Fuse.Mem.snapshotFor? stateInstalled scopeA)
    , checkEq "DYN16 setup read handle binds fh 1 node 3"
        (some { fh := 1, nodeId := 3, payload := .virtual fContent })
        (run5.mem.handles.findHandle? 1)
    , checkEq "DYN16 setup write open fh binds 2"
        (some { fh := 2, nodeId := 3, payload := .writableVirtual false })
        (run6.mem.handles.findHandle? 2)
    , checkEq "DYN16 setup directory handle binds fh 1 node 2"
        [{ fh := 1, nodeId := 2 }] setupState.dirHandles
    , checkEq "DYN16 setup metadata placeholder binds node 4" (some (4 : NodeId))
        (Fuse.Mem.nodeId? setupState ["data", ".metadata.json"])
    , checkEq "DYN16 setup nextNodeId binds 5" (5 : NodeId) setupState.nextNodeId
    , checkEq "DYN16 setup clock binds 0" (0 : UInt64) setupState.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ run4.checks
    ++ okOpenChecks "DYN16 opendir" run4.result (fun out =>
        [ checkEq "DYN16 opendir fh binds 1" (1 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 opendir" 4 (Fuse.outHeaderSize + Fuse.openOutSize)
        run4.result
    ++ run5.checks
    ++ okOpenChecks "DYN16 open read" run5.result (fun out =>
        [ checkEq "DYN16 open read fh binds 1" (1 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 open read" 5 (Fuse.outHeaderSize + Fuse.openOutSize)
        run5.result
    ++ run6.checks
    ++ okOpenChecks "DYN16 open write" run6.result (fun out =>
        [ checkEq "DYN16 open write fh binds 2" (2 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 open write" 6 (Fuse.outHeaderSize + Fuse.openOutSize)
        run6.result
    ++ writeRun.checks
    ++ (match writeRun.result with
        | .ok reply =>
          [ checkEq "DYN16 write reply binds four bytes"
              (Reply.write { size := 4, padding := 0 }) reply ]
        | .error errno =>
          [ failCase "DYN16 write reply"
              s!"expected ok write reply, observed error {repr errno}" ])
    ++ outHeaderChecks "DYN16 write" 7 (Fuse.outHeaderSize + Fuse.writeOutSize)
        writeRun.result
    ++ [ checkEq "DYN16 write clock binds 1" (1 : UInt64) postWriteState.clock
       , checkEq "DYN16 write handles unchanged" setupState.handles
          postWriteState.handles ]
    ++ (match Fuse.Provider.findEntry? postWriteState.provider ["data", "f"] with
        | some entry =>
          [ checkEq "DYN16 write stored path" ["data", "f"] entry.path
          , checkEq "DYN16 write stored kind" (NodeKind.virtual writtenContent)
              entry.kind
          , checkEq "DYN16 write stored attr" writtenAttr entry.attr
          , checkEq "DYN16 write stored openPolicy" OpenPolicy.mode entry.openPolicy
          , checkEq "DYN16 write stored contentVersion" (0 : UInt64)
              entry.contentVersion
          , checkEq "DYN16 write stored writable" true entry.writable ]
        | none =>
          [ failCase "DYN16 write stored entry"
              "expected entry at [data,f], observed none" ])
    ++ lseekOk "DYN16 live seek end 0" 8 postWriteState 2 0 2 4
    ++ lseekOk "DYN16 live seek data 3" 9 postWriteState 2 3 3 3
    ++ lseekOk "DYN16 live seek hole 0" 10 postWriteState 2 0 4 4
    ++ lseekOk "DYN16 snapshot seek end 0" 11 postWriteState 1 0 2 3
    ++ [ checkEq "DYN16 refresh report generation binds 3" (3 : UInt64)
          report.generation
       , checkEq "DYN16 refresh report changed binds f" [["data", "f"]] report.changed
       , checkEq "DYN16 refresh report removed binds empty" ([] : List Path)
          report.removed
       , checkEq "DYN16 refresh report invalidated cache empty" ([] : List Path)
          report.invalidatedCache
       , checkBool "DYN16 refresh report rebuilt directories positive"
          (report.rebuiltDirectories > 0)
       , checkBool "DYN16 refresh report copied entries positive"
          (report.copiedEntries > 0)
       , checkEq "DYN16 refreshed snapshot generation binds 3" (some (3 : UInt64))
          ((Fuse.Mem.snapshotFor? stateR scopeA).map
            (fun snapshot => snapshot.generation))
       , checkEq "DYN16 refreshed f binding dropped" (none : Option NodeId)
          (Fuse.Mem.nodeId? stateR ["data", "f"])
       , checkEq "DYN16 refreshed old f nodePath none" (none : Option Path)
          (Fuse.Mem.nodePath? stateR 3)
       , checkEq "DYN16 refreshed old f id retired" true
          (Fuse.Mem.isRetiredNodeId stateR 3)
       , checkEq "DYN16 refreshed metadata id retained" (some (4 : NodeId))
          (Fuse.Mem.nodeId? stateR ["data", ".metadata.json"])
       , checkEq "DYN16 refreshed metadata nodePath binds metadata path"
          (some ["data", ".metadata.json"]) (Fuse.Mem.nodePath? stateR 4)
       , checkEq "DYN16 refreshed metadata id not retired" false
          (Fuse.Mem.isRetiredNodeId stateR 4)
       , checkEq "DYN16 refreshed retired ids bind 3" ([3] : List NodeId)
          stateR.retiredNodeIds
       , checkEq "DYN16 refreshed nextNodeId stays 5" (5 : NodeId)
          stateR.nextNodeId ]
    ++ readPlusOld.checks
    ++ okReaddirplusChecks "DYN16 old handle readdirplus" readPlusOld.result
        (fun entries =>
          [ checkEq "DYN16 old handle keeps old attrs and ids" oldPlus entries ])
    ++ outHeaderChecks "DYN16 old handle readdirplus" 12 (plusHeaderLen oldPlus)
        readPlusOld.result
    ++ [ checkEq "DYN16 old handle readdirplus leaves state unchanged"
          stateR readPlusOld.mem ]
    ++ readOld.checks
    ++ okDirectoryChecks "DYN16 old handle readdir" readOld.result (fun entries =>
        [ checkEq "DYN16 old handle readdir binds old dirents" oldDirents entries ])
    ++ outHeaderChecks "DYN16 old handle readdir" 13
        (Fuse.outHeaderSize +
          oldDirents.foldl (fun acc d => acc + Fuse.direntSize d.name.size) 0)
        readOld.result
    ++ [ checkEq "DYN16 old handle readdir leaves state unchanged" stateR readOld.mem
       , checkEq "DYN16 old readdir keeps f binding dropped" (none : Option NodeId)
          (Fuse.Mem.nodeId? stateR ["data", "f"])
       , checkEq "DYN16 old handle readdir and readdirplus agree"
          ((replyDirectory? readOld.result).getD [] |>.map
            (fun d => (d.ino, d.off, d.direntType, d.name.toList)))
          ((replyReaddirplus? readPlusOld.result).getD [] |>.map
            (fun p => (p.ino, p.off, p.direntType, p.name.toList))) ]
    ++ openNew.checks
    ++ okOpenChecks "DYN16 new opendir" openNew.result (fun out =>
        [ checkEq "DYN16 new opendir fh binds 2" (2 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 new opendir" 14 (Fuse.outHeaderSize + Fuse.openOutSize)
        openNew.result
    ++ [ checkEq "DYN16 new opendir directory handles bind fh 1 and 2"
          [{ fh := 1, nodeId := 2 }, { fh := 2, nodeId := 2 }] stateNewOpen.dirHandles
       , checkEq "DYN16 new opendir nextDirFh binds 3" (3 : UInt64)
          stateNewOpen.nextDirFh
       , checkEq "DYN16 new opendir allocates fresh f node 5" (some (5 : NodeId))
          (Fuse.Mem.nodeId? stateNewOpen ["data", "f"])
       , checkEq "DYN16 new opendir f path binds fresh node" (some ["data", "f"])
          (Fuse.Mem.nodePath? stateNewOpen 5)
       , checkEq "DYN16 new opendir fresh f not retired" false
          (Fuse.Mem.isRetiredNodeId stateNewOpen 5)
       , checkEq "DYN16 new opendir retires only old id 3" ([3] : List NodeId)
          stateNewOpen.retiredNodeIds
       , checkEq "DYN16 new opendir nextNodeId binds 6" (6 : NodeId)
          stateNewOpen.nextNodeId ]
    ++ readPlusNew.checks
    ++ okReaddirplusChecks "DYN16 new handle readdirplus" readPlusNew.result
        (fun entries =>
          [ checkEq "DYN16 new handle sees new attrs and id 5" newPlus entries ])
    ++ outHeaderChecks "DYN16 new handle readdirplus" 15 (plusHeaderLen newPlus)
        readPlusNew.result
    ++ [ checkEq "DYN16 new handle readdirplus leaves state unchanged"
          stateNewOpen readPlusNew.mem ]
    ++ readPlusOldAgain.checks
    ++ okReaddirplusChecks "DYN16 old handle after new opendir" readPlusOldAgain.result
        (fun entries =>
          [ checkEq "DYN16 old handle keeps old stream after new opendir"
              oldPlus entries ])
    ++ outHeaderChecks "DYN16 old handle after new opendir" 16
        (plusHeaderLen oldPlus) readPlusOldAgain.result
    ++ [ checkEq "DYN16 old handle after new opendir leaves state unchanged"
          stateNewOpen readPlusOldAgain.mem ]
    ++ lseekOk "DYN16 snapshot handle seek end 0 after refresh" 17 stateNewOpen 1 0 2 3
    ++ lseekOk "DYN16 snapshot handle seek hole 0 after refresh" 18 stateNewOpen 1 0 4 3
    ++ lseekErr "DYN16 dangling writable handle badf" 19 stateNewOpen 2 0 2 .badf
    ++ lookupF.checks
    ++ okEntryChecks "DYN16 lookup f" lookupF.result (fun entry =>
        [ checkEq "DYN16 lookup f binds fresh node 5" (5 : UInt64) entry.nodeid ])
    ++ outHeaderChecks "DYN16 lookup f" 20 (Fuse.outHeaderSize + Fuse.entryOutSize)
        lookupF.result
    ++ [ checkEq "DYN16 lookup f leaves state unchanged" stateNewOpen lookupF.mem
       , checkEq "DYN16 lookup f binds path to node 5" (some (5 : NodeId))
          (Fuse.Mem.nodeId? lookupF.mem ["data", "f"]) ]
    ++ openReadNew.checks
    ++ okOpenChecks "DYN16 open read fresh node" openReadNew.result (fun out =>
        [ checkEq "DYN16 open read fresh node fh binds 3" (3 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 open read fresh node" 21
        (Fuse.outHeaderSize + Fuse.openOutSize) openReadNew.result
    ++ [ checkEq "DYN16 open read fresh node handle binds snapshot"
          (some { fh := 3, nodeId := 5, payload := .virtual writtenContent })
          (stateReadOpen.handles.findHandle? 3)
       , checkEq "DYN16 open read fresh node nextFh binds 4" (4 : UInt64)
          stateReadOpen.handles.nextFh ]
    ++ lseekOk "DYN16 fresh snapshot handle seek end 0" 22 stateReadOpen 3 0 2 4
    ++ lseekOk "DYN16 fresh snapshot handle seek hole 0" 23 stateReadOpen 3 0 4 4
    ++ openWriteNew.checks
    ++ okOpenChecks "DYN16 open write fresh node" openWriteNew.result (fun out =>
        [ checkEq "DYN16 open write fresh node fh binds 4" (4 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN16 open write fresh node" 24
        (Fuse.outHeaderSize + Fuse.openOutSize) openWriteNew.result
    ++ [ checkEq "DYN16 open write fresh node handle binds writable"
          (some { fh := 4, nodeId := 5, payload := .writableVirtual false })
          (stateWriteOpen.handles.findHandle? 4)
       , checkEq "DYN16 open write fresh node nextFh binds 5" (5 : UInt64)
          stateWriteOpen.handles.nextFh ]
    ++ lseekOk "DYN16 fresh live handle seek data 3" 25 stateWriteOpen 4 3 3 3
    ++ lseekOk "DYN16 fresh live handle seek end 0" 26 stateWriteOpen 4 0 2 4
  { name := "DYN16", cases := cases }

-- Fallocate and copy request helpers

def openExtFlagsRequest (unique nodeid : UInt64) (flags : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .open { flags := flags, openFlags := 0 } }

def fallocateRequest (unique fh offset length : UInt64) (mode : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .fallocate
      { fh := fh, offset := offset, length := length, mode := mode, padding := 0 } }

def copyFileRangeRequest (unique fhIn offIn nodeidOut fhOut offOut len : UInt64)
    (flags : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .copyFileRange
      { fhIn := fhIn, offIn := offIn, nodeidOut := nodeidOut, fhOut := fhOut,
        offOut := offOut, len := len, flags := flags } }

def okWriteChecks (label : String) (expectedSize : UInt32)
    (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .ok reply =>
    [ checkEq s!"{label} write reply binds size and padding"
        (Reply.write { size := expectedSize, padding := 0 }) reply ]
  | .error errno =>
    [ failCase s!"{label} write reply"
        s!"expected write size {expectedSize}, observed error {repr errno}" ]

def storedEntryChecks (label : String) (state : Fuse.Mem.State) (path : Path)
    (expectedKind : NodeKind) (expectedAttr : NodeAttr) (expectedPolicy : OpenPolicy)
    (expectedWritable : Bool) : List CheckCase :=
  match Fuse.Provider.findEntry? state.provider path with
  | some entry =>
    [ checkEq s!"{label} stored path" path entry.path
    , checkEq s!"{label} stored kind" expectedKind entry.kind
    , checkEq s!"{label} stored attr" expectedAttr entry.attr
    , checkEq s!"{label} stored openPolicy" expectedPolicy entry.openPolicy
    , checkEq s!"{label} stored contentVersion" (0 : UInt64) entry.contentVersion
    , checkEq s!"{label} stored writable" expectedWritable entry.writable ]
  | none =>
    [ failCase s!"{label} stored entry"
        s!"expected entry at {repr path}, observed none" ]

-- DYN17 ----------------------------------------------------------------------------------------

def dyn17Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let sAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let sContent : VirtualContent := { version := 1, data := bytesOf [7, 8] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "s"], kind := .virtual sContent, attr := sAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "s")
  let snapA := Fuse.Provider.Snapshot.ofState run4.mem.provider scopeA 2
  let stateA := Fuse.Mem.installSnapshot run4.mem snapA
  let op5 := driveRequest run4.session stateA (openExtFlagsRequest 5 3 0x1 uid gid)
  let op6 := driveRequest op5.session op5.mem (openExtFlagsRequest 6 3 0x0 uid gid)
  let op7 := driveRequest op6.session op6.mem (openExtFlagsRequest 7 4 0x0 uid gid)
  let r10 := driveRequest op7.session op7.mem (fallocateRequest 10 1 2 2 0 uid gid)
  let (snapAOld?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "f"]
  let r11 := driveRequest r10.session r10.mem (getattrRequest 11 3 uid gid)
  let r12 := driveRequest r11.session r11.mem (readRequest 12 2 0 16 uid gid)
  let r13 := driveRequest r12.session r12.mem (readRequest 13 1 0 16 uid gid)
  let r14 := driveRequest r13.session r13.mem
    (copyFileRangeRequest 14 3 0 3 1 1 2 0 uid gid)
  let (snapAAfterCopy?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "f"]
  let r15 := driveRequest r14.session r14.mem (readRequest 15 2 0 16 uid gid)
  let (stateR, report) := Fuse.Mem.refreshSnapshot r15.mem scopeA
    r15.mem.provider
  let snap3 : Fuse.Provider.Snapshot :=
    (Fuse.Mem.snapshotFor? stateR scopeA).getD snapA
  let (snap3Entry?, _) := Fuse.Provider.Snapshot.lookup snap3 ["data", "f"]
  let (snapAOldPost?, _) := Fuse.Provider.Snapshot.lookup snapA ["data", "f"]
  let r16 := driveRequest r14.session stateR (readRequest 16 2 0 16 uid gid)
  let r17 := driveRequest r16.session r16.mem
    (fallocateRequest 17 1 0 1 0 uid gid)
  let r18 := driveRequest r17.session r17.mem
    (copyFileRangeRequest 18 3 0 3 1 0 1 0 uid gid)
  let r19 := driveRequest r18.session r18.mem (lookupRequest 19 2 uid gid "f")
  let r20 := driveRequest r19.session r19.mem (openExtFlagsRequest 20 5 0x1 uid gid)
  let r21 := driveRequest r20.session r20.mem
    (copyFileRangeRequest 21 3 0 5 4 0 2 0 uid gid)
  let r22 := driveRequest r21.session r21.mem
    (fallocateRequest 22 4 0 1 3 uid gid)
  let r23 := driveRequest r22.session r22.mem (readRequest 23 4 0 16 uid gid)
  let r24 := driveRequest r23.session r23.mem (readRequest 24 2 0 16 uid gid)
  let (snap3Final?, _) := Fuse.Provider.Snapshot.lookup snap3 ["data", "f"]
  let storedFAttr1 : NodeAttr := { fAttr with size := 4, mtime := 1, ctime := 1 }
  let storedFAttr2 : NodeAttr := { fAttr with size := 4, mtime := 2, ctime := 2 }
  let storedFAttr3 : NodeAttr := { fAttr with size := 4, mtime := 3, ctime := 3 }
  let storedFAttr4 : NodeAttr := { fAttr with size := 4, mtime := 4, ctime := 4 }
  let fContent2 : VirtualContent := { version := 2, data := bytesOf [1, 2, 3, 0] }
  let fContent3 : VirtualContent := { version := 3, data := bytesOf [1, 7, 8, 0] }
  let fContent4 : VirtualContent := { version := 4, data := bytesOf [7, 8, 8, 0] }
  let fContent5 : VirtualContent := { version := 5, data := bytesOf [0, 8, 8, 0] }
  let snapEntryChecks (label : String) (entry? : Option Entry)
      (content : VirtualContent) (attr : NodeAttr) : List CheckCase :=
    match entry? with
    | some entry =>
      [ checkEq s!"{label} path" ["data", "f"] entry.path
      , checkEq s!"{label} kind binds content" (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} attr binds stored attr" attr entry.attr
      , checkEq s!"{label} openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let oldWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let oldAttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := oldWireAttr }
  let wireAttr5 : Attr :=
    { ino := 5, size := 4, blocks := 0, atime := 0, mtime := 2, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let entryOut5 : EntryOut :=
    { nodeid := 5, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := wireAttr5 }
  let cases : List CheckCase :=
    r10.checks
    ++ okEmptyChecks "DYN17 first fallocate fh 1" r10.result
    ++ outHeaderChecks "DYN17 first fallocate fh 1" 10 Fuse.outHeaderSize r10.result
    ++ [ checkEq "DYN17 first fallocate clock binds 1" (1 : UInt64) r10.mem.clock ]
    ++ storedEntryChecks "DYN17 first fallocate f" r10.mem ["data", "f"]
        (NodeKind.virtual fContent2) storedFAttr1 OpenPolicy.mode true
    ++ snapEntryChecks "DYN17 snapshot A keeps old f" snapAOld? fContent fAttr
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks
    ++ [ checkEq "DYN17 setup data nodeid binds 2" (2 : UInt64)
          (entryNodeIdOf run2.result)
       , checkEq "DYN17 setup f nodeid binds 3" (3 : UInt64)
          (entryNodeIdOf run3.result)
       , checkEq "DYN17 setup s nodeid binds 4" (4 : UInt64)
          (entryNodeIdOf run4.result)
       , checkEq "DYN17 setup nextNodeId binds 5" (5 : NodeId) run4.mem.nextNodeId
       , checkEq "DYN17 setup clock binds 0" (0 : UInt64) run4.mem.clock
       , checkEq "DYN17 snapshot A installed generation 2" (some (2 : UInt64))
          ((Fuse.Mem.snapshotFor? stateA scopeA).map
            (fun snapshot => snapshot.generation))
       , checkEq "DYN17 snapshot A binds ofState value" (some snapA)
          (Fuse.Mem.snapshotFor? stateA scopeA) ]
    ++ op5.checks ++ op6.checks ++ op7.checks
    ++ [ checkEq "DYN17 setup fh 1 binds writable f"
          (some { fh := 1, nodeId := 3, payload := .writableVirtual false })
          (op5.mem.handles.findHandle? 1)
       , checkEq "DYN17 setup fh 2 binds pinned f snapshot"
          (some { fh := 2, nodeId := 3, payload := .virtual fContent })
          (op6.mem.handles.findHandle? 2)
       , checkEq "DYN17 setup fh 3 binds pinned s snapshot"
          (some { fh := 3, nodeId := 4, payload := .virtual sContent })
          (op7.mem.handles.findHandle? 3)
       , checkEq "DYN17 setup nextFh binds 4" (4 : UInt64) op7.mem.handles.nextFh ]
    ++ r11.checks
    ++ okAttrChecks "DYN17 snapshot A getattr old f" r11.result (fun out =>
        [ checkEq "DYN17 snapshot A getattr binds old attr" oldAttrOut out ])
    ++ outHeaderChecks "DYN17 snapshot A getattr old f" 11
        (Fuse.outHeaderSize + Fuse.attrOutSize) r11.result
    ++ [ checkEq "DYN17 snapshot A getattr leaves state unchanged" r10.mem
          r11.mem ]
    ++ r12.checks
    ++ okDataChecks "DYN17 read pinned fh 2" r12.result (fun bytes =>
        [ checkBytesEq "DYN17 read pinned fh 2 binds old bytes"
            (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN17 read pinned fh 2" 12 (Fuse.outHeaderSize + 3)
        r12.result
    ++ [ checkEq "DYN17 read pinned fh 2 leaves state unchanged" r11.mem r12.mem ]
    ++ r13.checks
    ++ okDataChecks "DYN17 read live fh 1" r13.result (fun bytes =>
        [ checkBytesEq "DYN17 read live fh 1 binds allocated bytes"
            (bytesOf [1, 2, 3, 0]) bytes ])
    ++ outHeaderChecks "DYN17 read live fh 1" 13 (Fuse.outHeaderSize + 4)
        r13.result
    ++ [ checkEq "DYN17 read live fh 1 leaves state unchanged" r12.mem r13.mem ]
    ++ r14.checks
    ++ okWriteChecks "DYN17 copy from snapshot s into f" 2 r14.result
    ++ outHeaderChecks "DYN17 copy from snapshot s into f" 14
        (Fuse.outHeaderSize + Fuse.writeOutSize) r14.result
    ++ [ checkEq "DYN17 copy from snapshot s clock binds 2" (2 : UInt64)
          r14.mem.clock ]
    ++ storedEntryChecks "DYN17 copy from snapshot s into f" r14.mem
        ["data", "f"] (NodeKind.virtual fContent3) storedFAttr2 OpenPolicy.mode true
    ++ snapEntryChecks "DYN17 snapshot A unchanged after copy" snapAAfterCopy?
        fContent fAttr
    ++ r15.checks
    ++ okDataChecks "DYN17 read pinned fh 2 after copy" r15.result (fun bytes =>
        [ checkBytesEq "DYN17 read pinned fh 2 after copy binds old bytes"
            (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN17 read pinned fh 2 after copy" 15
        (Fuse.outHeaderSize + 3) r15.result
    ++ [ checkEq "DYN17 read pinned fh 2 after copy leaves state unchanged"
          r14.mem r15.mem ]
    ++ [ checkEq "DYN17 refresh generation binds 3" (3 : UInt64) report.generation
       , checkEq "DYN17 refresh changed binds f" ([["data", "f"]] : List Path)
          report.changed
       , checkEq "DYN17 refresh removed empty" ([] : List Path) report.removed
       , checkEq "DYN17 refresh invalidatedCache empty" ([] : List Path)
          report.invalidatedCache ]
    ++ [ checkEq "DYN17 stateR data binding retained" (some (2 : NodeId))
          (Fuse.Mem.nodeId? stateR ["data"])
       , checkEq "DYN17 stateR s binding retained" (some (4 : NodeId))
          (Fuse.Mem.nodeId? stateR ["data", "s"])
       , checkEq "DYN17 stateR s path retained" (some ["data", "s"])
          (Fuse.Mem.nodePath? stateR 4)
       , checkEq "DYN17 stateR f binding dropped" (none : Option NodeId)
          (Fuse.Mem.nodeId? stateR ["data", "f"])
       , checkEq "DYN17 stateR nodePath 3 none" (none : Option Path)
          (Fuse.Mem.nodePath? stateR 3)
       , checkEq "DYN17 stateR id 3 retired" true
          (Fuse.Mem.isRetiredNodeId stateR 3)
       , checkEq "DYN17 stateR retired list binds 3" ([3] : List NodeId)
          stateR.retiredNodeIds
       , checkEq "DYN17 stateR nextNodeId stays 5" (5 : NodeId)
          stateR.nextNodeId ]
    ++ snapEntryChecks "DYN17 refreshed snapshot gen 3" snap3Entry? fContent3
        storedFAttr2
    ++ snapEntryChecks "DYN17 old snapshot gen 2 immutable" snapAOldPost? fContent
        fAttr
    ++ r16.checks
    ++ okDataChecks "DYN17 pinned fh 2 survives retirement" r16.result (fun bytes =>
        [ checkBytesEq "DYN17 pinned fh 2 survives retirement with old bytes"
            (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN17 pinned fh 2 survives retirement" 16
        (Fuse.outHeaderSize + 3) r16.result
    ++ [ checkEq "DYN17 pinned fh 2 read leaves state unchanged" stateR r16.mem ]
    ++ r17.checks
    ++ errorReplyChecks "DYN17 dangling writable fh 1 fallocate badf" .badf
        r17.result
    ++ outHeaderChecks "DYN17 dangling writable fh 1 fallocate badf" 17
        Fuse.outHeaderSize r17.result
    ++ [ checkEq "DYN17 dangling writable fh 1 fallocate leaves state unchanged"
          r16.mem r17.mem ]
    ++ r18.checks
    ++ errorReplyChecks "DYN17 dangling writable destination copy badf" .badf
        r18.result
    ++ outHeaderChecks "DYN17 dangling writable destination copy badf" 18
        Fuse.outHeaderSize r18.result
    ++ [ checkEq "DYN17 dangling writable destination copy leaves state unchanged"
          r17.mem r18.mem ]
    ++ r19.checks
    ++ okEntryChecks "DYN17 lookup f under generation 3" r19.result (fun entry =>
        [ checkEq "DYN17 lookup f under generation 3 entryOut binds 5"
            entryOut5 entry ])
    ++ outHeaderChecks "DYN17 lookup f under generation 3" 19
        (Fuse.outHeaderSize + Fuse.entryOutSize) r19.result
    ++ [ checkEq "DYN17 lookup f allocates node 5" (some (5 : NodeId))
          (Fuse.Mem.nodeId? r19.mem ["data", "f"])
       , checkEq "DYN17 lookup f binds nodePath 5" (some ["data", "f"])
          (Fuse.Mem.nodePath? r19.mem 5)
       , checkEq "DYN17 lookup f nextNodeId binds 6" (6 : NodeId)
          r19.mem.nextNodeId
       , checkEq "DYN17 lookup f id 5 not retired" false
          (Fuse.Mem.isRetiredNodeId r19.mem 5)
       , checkEq "DYN17 lookup f id 3 still retired" true
          (Fuse.Mem.isRetiredNodeId r19.mem 3) ]
    ++ r20.checks
    ++ okOpenChecks "DYN17 open fresh node 5 write" r20.result (fun out =>
        [ checkEq "DYN17 open fresh node 5 fh binds 4" (4 : UInt64) out.fh ])
    ++ outHeaderChecks "DYN17 open fresh node 5 write" 20
        (Fuse.outHeaderSize + Fuse.openOutSize) r20.result
    ++ [ checkEq "DYN17 open fresh node 5 handle binds writable"
          (some { fh := 4, nodeId := 5, payload := .writableVirtual false })
          (r20.mem.handles.findHandle? 4)
       , checkEq "DYN17 open fresh node 5 nextFh binds 5" (5 : UInt64)
          r20.mem.handles.nextFh ]
    ++ r21.checks
    ++ okWriteChecks "DYN17 copy from snapshot s into fresh f" 2 r21.result
    ++ outHeaderChecks "DYN17 copy from snapshot s into fresh f" 21
        (Fuse.outHeaderSize + Fuse.writeOutSize) r21.result
    ++ [ checkEq "DYN17 copy into fresh f clock binds 3" (3 : UInt64)
          r21.mem.clock ]
    ++ storedEntryChecks "DYN17 copy into fresh f" r21.mem ["data", "f"]
        (NodeKind.virtual fContent4) storedFAttr3 OpenPolicy.mode true
    ++ snapEntryChecks "DYN17 snapshot gen 3 unchanged after fresh copy"
        snap3Entry? fContent3 storedFAttr2
    ++ r22.checks
    ++ okEmptyChecks "DYN17 punch fresh fh 4" r22.result
    ++ outHeaderChecks "DYN17 punch fresh fh 4" 22 Fuse.outHeaderSize r22.result
    ++ [ checkEq "DYN17 punch fresh fh 4 clock binds 4" (4 : UInt64)
          r22.mem.clock ]
    ++ storedEntryChecks "DYN17 punch fresh fh 4" r22.mem ["data", "f"]
        (NodeKind.virtual fContent5) storedFAttr4 OpenPolicy.mode true
    ++ r23.checks
    ++ okDataChecks "DYN17 read fresh fh 4" r23.result (fun bytes =>
        [ checkBytesEq "DYN17 read fresh fh 4 binds punched bytes"
            (bytesOf [0, 8, 8, 0]) bytes ])
    ++ outHeaderChecks "DYN17 read fresh fh 4" 23 (Fuse.outHeaderSize + 4)
        r23.result
    ++ [ checkEq "DYN17 read fresh fh 4 leaves state unchanged" r22.mem r23.mem ]
    ++ r24.checks
    ++ okDataChecks "DYN17 read pinned fh 2 at end" r24.result (fun bytes =>
        [ checkBytesEq "DYN17 read pinned fh 2 at end binds old bytes"
            (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "DYN17 read pinned fh 2 at end" 24
        (Fuse.outHeaderSize + 3) r24.result
    ++ [ checkEq "DYN17 read pinned fh 2 at end leaves state unchanged" r23.mem
          r24.mem ]
    ++ snapEntryChecks "DYN17 snapshot gen 3 final still old" snap3Final?
        fContent3 storedFAttr2
  { name := "DYN17", cases := cases }

-- DYN18 ------------------------------------------------------------------------------------------

private partial def buildLargeLeaves (dirPath : Path) (j : Nat) (inoBase : Nat)
    (version : UInt64) (acc : List Entry) : List Entry :=
  if j >= 25 then acc
  else
    let leaf : Entry :=
      { path := dirPath ++ ["f" ++ toString j],
        kind := .backing (Int32.ofNat (inoBase + j)),
        attr := backingAttr (UInt64.ofNat (inoBase + j)) 32 20,
        contentVersion := version }
    buildLargeLeaves dirPath (j + 1) inoBase version (leaf :: acc)

private partial def buildLargeDirs (g : Nat) (gPath : Path) (j : Nat)
    (version : UInt64) (acc : List Entry) : List Entry :=
  if j >= 100 then acc
  else
    let dPath := gPath ++ ["d" ++ toString j]
    let dIno : Nat := 1000 + g * 100 + j
    let dEntry : Entry :=
      { path := dPath, kind := .directory,
        attr := dirAttr (UInt64.ofNat dIno) 10 }
    let acc := buildLargeLeaves dPath 0 (500000 + g * 10000 + j * 100) version
      (dEntry :: acc)
    buildLargeDirs g gPath (j + 1) version acc

private partial def buildLargeGroups (g : Nat) (version : UInt64)
    (acc : List Entry) : List Entry :=
  if g >= 40 then acc
  else
    let gPath := ["g" ++ toString g]
    let gEntry : Entry :=
      { path := gPath, kind := .directory,
        attr := dirAttr (UInt64.ofNat (500 + g)) 5 }
    let acc := buildLargeDirs g gPath 0 version (gEntry :: acc)
    buildLargeGroups (g + 1) version acc

private def buildLargeEntries (version : UInt64) : List Entry :=
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  buildLargeGroups 0 version [rootEntry]

private partial def buildLargeMetadataLoop (scope : UserScope) (version : UInt64)
    (idx : Nat) (acc : List MetadataRecord) : List MetadataRecord :=
  if idx >= 3987 then acc
  else
    let g := idx / 100
    let d := idx % 100
    let record : MetadataRecord :=
      { scope := scope, path := ["g" ++ toString g, "d" ++ toString d],
        metadata := { version := version, entries := [("k", "v")] } }
    buildLargeMetadataLoop scope version (idx + 1) (record :: acc)

private def buildLargeMetadata (scope : UserScope) (version : UInt64) :
    List MetadataRecord :=
  buildLargeMetadataLoop scope version 0 []

private def comparePathLocal : Path → Path → Ordering
  | [], [] => .eq
  | [], _ => .lt
  | _, [] => .gt
  | a :: as, b :: bs =>
    match String.compare a b with
    | .eq => comparePathLocal as bs
    | other => other

private def strictlyAscendingPaths (paths : List Path) : Bool :=
  let rec loop : List Path → Option Path → Bool
    | [], _ => true
    | p :: rest, none => loop rest (some p)
    | p :: rest, some prev =>
      match comparePathLocal prev p with
      | .lt => loop rest (some p)
      | _ => false
  loop paths none

private def resolvedKind? : Resolution → Option NodeKind
  | .found target _ => some target.kind
  | _ => none

def dyn18Group : IO CheckGroup := do
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let rootEntry : Entry := { path := [], kind := .directory, attr := dirAttr 1 1 }
  let storeDir : Entry := { path := ["store"], kind := .directory, attr := dirAttr 10 2 }
  let aDir : Entry := { path := ["a"], kind := .directory, attr := dirAttr 11 3 }
  let qDir : Entry := { path := ["q"], kind := .directory, attr := dirAttr 12 4 }
  let zDir : Entry := { path := ["z"], kind := .directory, attr := dirAttr 13 5 }
  let storeB : Entry :=
    { path := ["store", "b"], kind := .backing 20, attr := backingAttr 20 100 10,
      contentVersion := 1 }
  let storeC1 : Entry :=
    { path := ["store", "c"], kind := .backing 21, attr := backingAttr 21 200 11,
      contentVersion := 1 }
  let storeC2 : Entry :=
    { path := ["store", "c"], kind := .backing 21, attr := backingAttr 21 200 11,
      contentVersion := 2 }
  let storedMeta1 : Entry :=
    { path := ["store", metadataFileName], kind := .backing 22,
      attr := backingAttr 22 60 12, contentVersion := 1 }
  let storedMeta2 : Entry :=
    { path := ["store", metadataFileName], kind := .backing 22,
      attr := backingAttr 22 61 14, contentVersion := 2 }
  let storeNew : Entry :=
    { path := ["store", "new"], kind := .backing 23, attr := backingAttr 23 50 13,
      contentVersion := 1 }
  let mStore2 : Metadata := { version := 2, entries := [("k", "s2")] }
  let mStore3 : Metadata := { version := 3, entries := [("k", "s3")] }
  let mStore9 : Metadata := { version := 9, entries := [("k", "s9")] }
  let mStore10 : Metadata := { version := 10, entries := [("k", "s10")] }
  let mStore99 : Metadata := { version := 99, entries := [("k", "s99")] }
  let mQ1 : Metadata := { version := 1, entries := [("k", "q1")] }
  let mA4 : Metadata := { version := 4, entries := [("k", "a4")] }
  let mZSub6 : Metadata := { version := 6, entries := [("k", "z6")] }
  let mB7 : Metadata := { version := 7, entries := [("k", "b7")] }
  let mB8 : Metadata := { version := 8, entries := [("k", "b8")] }
  let initialState : State :=
    { baseEntries :=
        [ rootEntry, storeDir, aDir, qDir, zDir, storeB, storeC1, storedMeta1 ]
      metadata :=
        [ { scope := scopeA, path := ["store"], metadata := mStore2 },
          { scope := scopeA, path := ["q"], metadata := mQ1 },
          { scope := scopeA, path := ["store"], metadata := mStore9 },
          { scope := scopeA, path := ["a"], metadata := mA4 },
          { scope := scopeB, path := ["store"], metadata := mB7 } ] }
  let stateDesired : State :=
    { baseEntries :=
        [ rootEntry, aDir, storeDir, zDir, storeC2, storeNew, storedMeta2 ]
      metadata :=
        [ { scope := scopeA, path := ["store"], metadata := mStore3 },
          { scope := scopeA, path := ["a"], metadata := mA4 },
          { scope := scopeA, path := ["store"], metadata := mStore99 },
          { scope := scopeA, path := ["z", "sub"], metadata := mZSub6 },
          { scope := scopeB, path := ["store"], metadata := mB8 } ] }
  let stateDupChanged : State :=
    { initialState with
      metadata :=
        [ { scope := scopeA, path := ["store"], metadata := mStore2 },
          { scope := scopeA, path := ["q"], metadata := mQ1 },
          { scope := scopeA, path := ["store"], metadata := mStore10 },
          { scope := scopeA, path := ["a"], metadata := mA4 },
          { scope := scopeB, path := ["store"], metadata := mB7 } ] }
  let snapInitial := Snapshot.ofState initialState scopeA 5
  let (snapRefreshed, reportSmall) := Snapshot.refresh snapInitial stateDesired
  let metaPath : Path := ["store", metadataFileName]
  let expectedChanged : List Path :=
    [ ["store", metadataFileName], ["store", "c"], ["store", "new"],
      ["z", "sub", metadataFileName] ]
  let expectedRemoved : List Path :=
    [ ["q"], ["q", metadataFileName], ["store", "b"] ]
  let (resolveRefreshed, _) := Snapshot.resolve snapRefreshed metaPath
  let (resolveInitial, _) := Snapshot.resolve snapInitial metaPath
  let expectedRefreshedKind : Option NodeKind :=
    some (.virtual { version := 3, data := Metadata.renderJson mStore3 })
  let expectedInitialKind : Option NodeKind :=
    some (.virtual { version := 2, data := Metadata.renderJson mStore2 })
  let (snapNoop, reportNoop) := Snapshot.refresh snapInitial stateDupChanged
  let stateLargeInitial : State :=
    { baseEntries := buildLargeEntries 1, metadata := buildLargeMetadata scopeA 1 }
  let stateLargeDesired : State :=
    { baseEntries := buildLargeEntries 2, metadata := buildLargeMetadata scopeA 2 }
  let snapLargeInitial := Snapshot.ofState stateLargeInitial scopeA 1
  let t0 ← IO.monoMsNow
  let (_, reportLarge) := Snapshot.refresh snapLargeInitial stateLargeDesired
  let largeChangedLength := reportLarge.changed.length
  let t1 ← IO.monoMsNow
  let elapsedMs := t1 - t0
  IO.println s!"info DYN18 large refresh elapsed {elapsedMs} ms"
  let cases : List CheckCase :=
    [ checkEq "refresh changed lists ascending deduped entry and metadata paths"
        expectedChanged reportSmall.changed
    , checkEq "refresh removed lists ascending entry and metadata paths"
        expectedRemoved reportSmall.removed
    , checkEq "stored metadata path collision appears once" (1 : Nat)
        (reportSmall.changed.filter (fun p => p == metaPath)).length
    , checkEq "refreshed metadata resolution uses first desired record"
        expectedRefreshedKind (resolvedKind? resolveRefreshed)
    , checkEq "initial metadata resolution uses first initial record"
        expectedInitialKind (resolvedKind? resolveInitial)
    , checkBool "duplicate later metadata record refresh is a no-op"
        (snapNoop == snapInitial && snapNoop.generation == 5 &&
          reportNoop == ({ generation := 5 } : RefreshReport))
    , checkBool "large refresh completes within 30000 ms" (elapsedMs <= 30000)
    , checkBool "large refresh report binds count generation removal and strict order"
        (largeChangedLength == 103987 && reportLarge.generation == 2 &&
          reportLarge.removed == [] && strictlyAscendingPaths reportLarge.changed) ]
  pure { name := "DYN18", cases := cases }

-- ALIAS4 -----------------------------------------------------------------------------------------

def alias4Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let mkDir (path : Path) (ino mtime : UInt64) (linkGroup : Option UInt64) :
      Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 4, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false, linkGroup := linkGroup }
  let mkFile (path : Path) (ino version mtime : UInt64) (data : List Nat)
      (nlink : UInt32) (linkGroup : Option UInt64) : Entry :=
    { path := path, kind := .virtual { version := version, data := bytesOf data },
      attr :=
        { ino := ino, size := UInt64.ofNat data.length, mode := 0o644, nlink := nlink,
          uid := 1000, gid := 2000, mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := linkGroup }
  let dirD1 := mkDir ["d1"] 10 1 none
  let dirD2 := mkDir ["d2"] 11 2 (some 5)
  let dirD3 := mkDir ["d3"] 12 3 none
  let entryA := mkFile ["d1", "a"] 20 1 10 [1] 1 (some 5)
  let entryB := mkFile ["d2", "b"] 21 2 11 [2] 9 (some 5)
  let entryC := mkFile ["d3", "c"] 22 3 12 [3] 1 (some 5)
  let hiddenBase := mkFile ["d1", "hidden"] 90 1 13 [7] 2 (some 5)
  let shadowHidden := mkFile ["d1", "hidden"] 91 2 14 [8] 1 none
  let keepEntry := mkFile ["d1", "keep"] 23 1 15 [4] 1 none
  let stateBase : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 dirD1
    let s2 := putBaseEntry s1 dirD2
    let s3 := putBaseEntry s2 dirD3
    let s4 := putBaseEntry s3 entryA
    let s5 := putBaseEntry s4 entryB
    let s6 := putBaseEntry s5 entryC
    let s7 := putBaseEntry s6 hiddenBase
    let s8 := putBaseEntry s7 keepEntry
    putShadowEntry s8 shadowHidden
  let stateCached : Fuse.Provider.State :=
    let s1 := markCached stateBase scopeA ["d1", "a"] 1
    let s2 := markCached s1 scopeA ["d2", "b"] 9
    let s3 := markCached s2 scopeA ["d3", "c"] 1
    markCached s3 scopeA ["d1", "keep"] 1
  let snap0 := Snapshot.ofState stateCached scopeA 1
  let expectedA3 := { entryA with attr := { entryA.attr with nlink := 3 } }
  let expectedB3 := { entryB with attr := { entryB.attr with nlink := 3 } }
  let expectedC3 := { entryC with attr := { entryC.attr with nlink := 3 } }
  let expectedA2 := { entryA with attr := { entryA.attr with nlink := 2 } }
  let expectedC2 := { entryC with attr := { entryC.attr with nlink := 2 } }
  let targetOf (entry : Entry) : ResolvedTarget :=
    { kind := entry.kind, attr := entry.attr, openPolicy := entry.openPolicy,
      writable := entry.writable, symlinkTarget := entry.symlinkTarget,
      xattrs := entry.xattrs, linkGroup := entry.linkGroup }
  let lookupChecks (label : String) (snap : Snapshot) (path : Path)
      (expected : Entry) : List CheckCase :=
    match (Snapshot.lookup snap path).1 with
    | some entry =>
      [ checkEq s!"{label} snapshot lookup whole entry" expected entry
      , checkEq s!"{label} snapshot lookup nlink" expected.attr.nlink
          entry.attr.nlink
      , checkEq s!"{label} snapshot lookup linkGroup" expected.linkGroup
          entry.linkGroup ]
    | none =>
      [ failCase s!"{label} snapshot lookup"
          s!"expected entry at {repr path}, observed none" ]
  let lookupNoneChecks (label : String) (snap : Snapshot) (path : Path) :
      List CheckCase :=
    match (Snapshot.lookup snap path).1 with
    | none => [ checkEq s!"{label} snapshot lookup none" true true ]
    | some entry =>
      [ failCase s!"{label} snapshot lookup"
          s!"expected none, observed {repr entry}" ]
  let resolveChecks (label : String) (snap : Snapshot) (path : Path)
      (expected : Entry) : List CheckCase :=
    match (Snapshot.resolve snap path).1 with
    | .found target miss =>
      [ checkEq s!"{label} snapshot resolve target" (targetOf expected) target
      , checkEq s!"{label} snapshot resolve nlink" expected.attr.nlink
          target.attr.nlink
      , checkEq s!"{label} snapshot resolve miss" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} snapshot resolve"
          s!"expected found, observed {repr other}" ]
  let dirNlinkChecks (label : String) (snap : Snapshot) (path : Path)
      (ino : UInt64) (nlink : UInt32) : List CheckCase :=
    match (Snapshot.lookup snap path).1 with
    | some entry =>
      [ checkEq s!"{label} directory kind" NodeKind.directory entry.kind
      , checkEq s!"{label} directory attr ino" ino entry.attr.ino
      , checkEq s!"{label} directory attr nlink authored" nlink entry.attr.nlink ]
    | none =>
      [ failCase s!"{label} directory lookup"
          s!"expected directory entry at {repr path}, observed none" ]
  let desired1 := removeEntry stateCached ["d2", "b"]
  let (snap1, report1) := Snapshot.refresh snap0 desired1
  let desired2 := putBaseEntry desired1 entryB
  let (snap2, report2) := Snapshot.refresh snap1 desired2
  let (snap3, report3) := Snapshot.refresh snap2 desired2
  let cases : List CheckCase :=
    lookupChecks "ALIAS4 ofState a" snap0 ["d1", "a"] expectedA3
    ++ lookupChecks "ALIAS4 ofState b" snap0 ["d2", "b"] expectedB3
    ++ lookupChecks "ALIAS4 ofState c" snap0 ["d3", "c"] expectedC3
    ++ resolveChecks "ALIAS4 ofState resolve a" snap0 ["d1", "a"] expectedA3
    ++ resolveChecks "ALIAS4 ofState resolve b" snap0 ["d2", "b"] expectedB3
    ++ resolveChecks "ALIAS4 ofState resolve c" snap0 ["d3", "c"] expectedC3
    ++ lookupChecks "ALIAS4 ofState shadowed hidden" snap0 ["d1", "hidden"]
        shadowHidden
    ++ dirNlinkChecks "ALIAS4 ofState directory d2" snap0 ["d2"] 11 4
    ++ [ checkEq "ALIAS4 refresh1 generation 2" (2 : UInt64) report1.generation
       , checkEq "ALIAS4 refresh1 changed binds survivors"
          ([["d1", "a"], ["d3", "c"]] : List Path) report1.changed
       , checkEq "ALIAS4 refresh1 removed binds b"
          ([["d2", "b"]] : List Path) report1.removed
       , checkEq "ALIAS4 refresh1 invalidated cache binds all members"
          ([["d1", "a"], ["d2", "b"], ["d3", "c"]] : List Path)
          report1.invalidatedCache
       , checkBool "ALIAS4 refresh1 rebuilt dimensions positive"
          (report1.rebuiltDirectories > 0 && report1.copiedEntries > 0)
       , checkEq "ALIAS4 refresh1 snapshot cache a dropped"
          (none : Option CacheEntry) (Snapshot.cacheEntry? snap1 ["d1", "a"])
       , checkEq "ALIAS4 refresh1 snapshot cache b dropped"
          (none : Option CacheEntry) (Snapshot.cacheEntry? snap1 ["d2", "b"])
       , checkEq "ALIAS4 refresh1 snapshot cache c dropped"
          (none : Option CacheEntry) (Snapshot.cacheEntry? snap1 ["d3", "c"])
       , checkEq "ALIAS4 refresh1 snapshot cache keep preserved" true
          ((Snapshot.cacheEntry? snap1 ["d1", "keep"]).isSome) ]
    ++ lookupChecks "ALIAS4 refresh1 a" snap1 ["d1", "a"] expectedA2
    ++ lookupNoneChecks "ALIAS4 refresh1 b removed" snap1 ["d2", "b"]
    ++ lookupChecks "ALIAS4 refresh1 c" snap1 ["d3", "c"] expectedC2
    ++ resolveChecks "ALIAS4 refresh1 resolve a" snap1 ["d1", "a"] expectedA2
    ++ resolveChecks "ALIAS4 refresh1 resolve c" snap1 ["d3", "c"] expectedC2
    ++ lookupChecks "ALIAS4 old snapshot gen1 stays nlink 3" snap0 ["d1", "a"]
        expectedA3
    ++ [ checkEq "ALIAS4 refresh2 generation 3" (3 : UInt64) report2.generation
       , checkEq "ALIAS4 refresh2 changed binds all members"
          ([["d1", "a"], ["d2", "b"], ["d3", "c"]] : List Path) report2.changed
       , checkEq "ALIAS4 refresh2 removed empty" ([] : List Path) report2.removed
       , checkEq "ALIAS4 refresh2 invalidated cache empty" ([] : List Path)
          report2.invalidatedCache
       , checkBool "ALIAS4 refresh2 rebuilt dimensions positive"
          (report2.rebuiltDirectories > 0 && report2.copiedEntries > 0) ]
    ++ lookupChecks "ALIAS4 refresh2 a" snap2 ["d1", "a"] expectedA3
    ++ lookupChecks "ALIAS4 refresh2 b readded" snap2 ["d2", "b"] expectedB3
    ++ lookupChecks "ALIAS4 refresh2 c" snap2 ["d3", "c"] expectedC3
    ++ resolveChecks "ALIAS4 refresh2 resolve b" snap2 ["d2", "b"] expectedB3
    ++ lookupChecks "ALIAS4 old snapshot gen2 retains nlink 2" snap1 ["d1", "a"]
        expectedA2
    ++ lookupNoneChecks "ALIAS4 old snapshot gen2 b absent" snap1 ["d2", "b"]
    ++ [ checkEq "ALIAS4 noop refresh returns equal snapshot" snap2 snap3
       , checkEq "ALIAS4 noop refresh report exact" ({ generation := 3 } : RefreshReport)
          report3 ]
  { name := "ALIAS4", cases := cases }

-- ALIAS6 -----------------------------------------------------------------------------------------

def alias6Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dirA : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let dirB : NodeAttr :=
    { ino := 11, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let gContent : VirtualContent := { version := 1, data := bytesOf [4, 5] }
  let gAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let mem0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["a"], kind := .directory, attr := dirA,
        openPolicy := .mode, writable := false }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["b"], kind := .directory, attr := dirB,
        openPolicy := .mode, writable := false }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["a", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := false }
    Fuse.Mem.putBaseEntry s3
      { path := ["b", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .mode, writable := false }
  let groupResult :=
    Fuse.Provider.setAliasGroup mem0.provider 7 [["a", "f"], ["b", "g"]]
  let groupedProvider : Fuse.Provider.State :=
    match groupResult with
    | .ok provider => provider
    | .error _ => mem0.provider
  let stateGrouped : Fuse.Mem.State := { mem0 with provider := groupedProvider }
  let snap1 := Snapshot.ofState groupedProvider scopeA 1
  let stateInstalled := Fuse.Mem.installSnapshot stateGrouped snap1
  let (stateRes1, res1) := Fuse.Mem.resolveNode stateInstalled scopeA ["a", "f"]
  let (stateRes2, res2) := Fuse.Mem.resolveNode stateRes1 scopeA ["b", "g"]
  let nodeIdOf (result : Fuse.Mem.ResolveResult) : UInt64 :=
    match result with
    | .found node _ => node.id
    | _ => 0
  let sharedId := nodeIdOf res1
  let groupedAttr : NodeAttr := { fAttr with nlink := 2 }
  let groupedA : Entry :=
    { path := ["a", "f"], kind := .virtual fContent, attr := groupedAttr,
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := some 7 }
  let groupedB : Entry :=
    { path := ["b", "g"], kind := .virtual fContent, attr := groupedAttr,
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := some 7 }
  let nodeFoundChecks (label : String) (result : Fuse.Mem.ResolveResult)
      (expectedId : UInt64) (expectedAttr : NodeAttr) : List CheckCase :=
    match result with
    | .found node miss =>
      [ checkEq s!"{label} node id" expectedId node.id
      , checkEq s!"{label} node kind binds canonical content"
          (NodeKind.virtual fContent) node.kind
      , checkEq s!"{label} node attr binds expected" expectedAttr node.attr
      , checkEq s!"{label} node nlink binds expected" expectedAttr.nlink
          node.attr.nlink
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let replaceResult :=
    Fuse.Provider.setAliasGroup stateRes2.provider 7 [["a", "f"]]
  let providerDropped : Fuse.Provider.State :=
    match replaceResult with
    | .ok provider => provider
    | .error _ => stateRes2.provider
  let (stateRefreshed, report1) :=
    Fuse.Mem.refreshSnapshot stateRes2 scopeA providerDropped
  let snapRefreshed? := Fuse.Mem.snapshotFor? stateRefreshed scopeA
  let snapRefreshed : Snapshot := snapRefreshed?.getD snap1
  let afterA : Entry :=
    { groupedA with attr := { groupedA.attr with nlink := 1 } }
  let afterB : Entry :=
    { groupedB with attr := { groupedB.attr with nlink := 1 }, linkGroup := none }
  let lookupEntryChecks (label : String) (entry? : Option Entry)
      (expected : Entry) : List CheckCase :=
    match entry? with
    | some entry =>
      [ checkEq s!"{label} snapshot lookup whole entry" expected entry
      , checkEq s!"{label} snapshot lookup nlink" expected.attr.nlink
          entry.attr.nlink
      , checkEq s!"{label} snapshot lookup linkGroup" expected.linkGroup
          entry.linkGroup ]
    | none =>
      [ failCase s!"{label} snapshot lookup" "expected entry, observed none" ]
  let (stateFresh, resFresh) :=
    Fuse.Mem.resolveNode stateRefreshed scopeA ["b", "g"]
  let freshId := nodeIdOf resFresh
  let desiredRemoved :=
    Fuse.Provider.removeEntry stateFresh.provider ["a", "f"]
  let (stateDropped, report2) :=
    Fuse.Mem.refreshSnapshot stateFresh scopeA desiredRemoved
  let hEntry : Entry :=
    { path := ["a", "h"], kind := .virtual { version := 1, data := bytesOf [7] },
      attr :=
        { ino := 22, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 12, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let stateWithH := Fuse.Mem.putBaseEntry stateDropped hEntry
  let (stateHSnap, _) :=
    Fuse.Mem.refreshSnapshot stateDropped scopeA stateWithH.provider
  let (stateHResolved, resH) :=
    Fuse.Mem.resolveNode stateHSnap scopeA ["a", "h"]
  let hId := nodeIdOf resH
  let cases : List CheckCase :=
    [ checkEq "ALIAS6 setup grouping returns ok" true
        (match groupResult with | .ok _ => true | .error _ => false)
    , checkEq "ALIAS6 setup snapshot generation 1" (some (1 : UInt64))
        ((Fuse.Mem.snapshotFor? stateInstalled scopeA).map
          (fun snapshot => snapshot.generation))
    , checkEq "ALIAS6 setup shared id nonzero" true (sharedId != 0)
    , checkEq "ALIAS6 setup second path reuses shared id" sharedId
        (nodeIdOf res2)
    , checkEq "ALIAS6 setup nodeId a/f binds shared" (some sharedId)
        (Fuse.Mem.nodeId? stateRes2 ["a", "f"])
    , checkEq "ALIAS6 setup nodeId b/g binds shared" (some sharedId)
        (Fuse.Mem.nodeId? stateRes2 ["b", "g"])
    , checkEq "ALIAS6 setup nodePath shared binds a/f" (some ["a", "f"])
        (Fuse.Mem.nodePath? stateRes2 sharedId)
    , checkEq "ALIAS6 setup shared id not retired" false
        (Fuse.Mem.isRetiredNodeId stateRes2 sharedId)
    , checkEq "ALIAS6 setup nextNodeId 3" (3 : NodeId) stateRes2.nextNodeId ]
    ++ nodeFoundChecks "ALIAS6 setup resolution a/f" res1 sharedId groupedAttr
    ++ nodeFoundChecks "ALIAS6 setup resolution b/g" res2 sharedId groupedAttr
    ++ [ checkEq "ALIAS6 membership replacement returns ok" true
          (match replaceResult with | .ok _ => true | .error _ => false)
       , checkEq "ALIAS6 refresh1 generation 2" (2 : UInt64) report1.generation
       , checkEq "ALIAS6 refreshed snapshot installed gen 2" (some (2 : UInt64))
          (snapRefreshed?.map (fun snapshot => snapshot.generation))
       , checkEq "ALIAS6 refresh1 keeps surviving a/f node id" (some sharedId)
          (Fuse.Mem.nodeId? stateRefreshed ["a", "f"])
       , checkEq "ALIAS6 refresh1 drops b/g binding" (none : Option NodeId)
          (Fuse.Mem.nodeId? stateRefreshed ["b", "g"])
       , checkEq "ALIAS6 refresh1 nodePath shared binds a/f" (some ["a", "f"])
          (Fuse.Mem.nodePath? stateRefreshed sharedId)
       , checkEq "ALIAS6 refresh1 shared id live not retired" false
          (Fuse.Mem.isRetiredNodeId stateRefreshed sharedId)
       , checkEq "ALIAS6 refresh1 retired ids omit shared" false
          (stateRefreshed.retiredNodeIds.any (fun id => id == sharedId)) ]
    ++ lookupEntryChecks "ALIAS6 refreshed snapshot a/f"
        (Snapshot.lookup snapRefreshed ["a", "f"]).1 afterA
    ++ lookupEntryChecks "ALIAS6 refreshed snapshot b/g"
        (Snapshot.lookup snapRefreshed ["b", "g"]).1 afterB
    ++ [ checkEq "ALIAS6 fresh b/g lookup allocates distinct id" true
          (freshId != 0 && freshId != sharedId)
       , checkEq "ALIAS6 fresh b/g lookup binds fresh id" (some freshId)
          (Fuse.Mem.nodeId? stateFresh ["b", "g"])
       , checkEq "ALIAS6 fresh b/g id not retired" false
          (Fuse.Mem.isRetiredNodeId stateFresh freshId)
       , checkEq "ALIAS6 fresh b/g lookup keeps a/f shared binding"
          (some sharedId) (Fuse.Mem.nodeId? stateFresh ["a", "f"])
       , checkEq "ALIAS6 fresh b/g lookup keeps shared id live" false
          (Fuse.Mem.isRetiredNodeId stateFresh sharedId) ]
    ++ nodeFoundChecks "ALIAS6 fresh resolution b/g" resFresh freshId afterB.attr
    ++ [ checkEq "ALIAS6 last alias removal retires shared id" true
          (Fuse.Mem.isRetiredNodeId stateDropped sharedId)
       , checkEq "ALIAS6 retired list contains shared id" true
          (stateDropped.retiredNodeIds.any (fun id => id == sharedId))
       , checkEq "ALIAS6 last alias removal drops a/f binding"
          (none : Option NodeId) (Fuse.Mem.nodeId? stateDropped ["a", "f"])
       , checkEq "ALIAS6 last alias removal drops shared nodePath"
          (none : Option Fuse.Provider.Path)
          (Fuse.Mem.nodePath? stateDropped sharedId)
       , checkEq "ALIAS6 last alias removal keeps b/g fresh binding"
          (some freshId) (Fuse.Mem.nodeId? stateDropped ["b", "g"])
       , checkEq "ALIAS6 last alias removal keeps b/g fresh id live" false
          (Fuse.Mem.isRetiredNodeId stateDropped freshId)
       , checkEq "ALIAS6 snapshot after removal drops a/f"
          (none : Option Entry) (Snapshot.lookup
            ((Fuse.Mem.snapshotFor? stateDropped scopeA).getD snapRefreshed)
            ["a", "f"]).1
       , checkEq "ALIAS6 later add resolves fresh non-retired id" true
          (hId != 0 && hId != sharedId && hId != freshId &&
            !Fuse.Mem.isRetiredNodeId stateHResolved hId)
       , checkEq "ALIAS6 later add binds a/h fresh id" (some hId)
          (Fuse.Mem.nodeId? stateHResolved ["a", "h"])
       , checkEq "ALIAS6 later add nodePath binds a/h" (some ["a", "h"])
          (Fuse.Mem.nodePath? stateHResolved hId)
       , checkEq "ALIAS6 later add keeps retired shared id retired" true
          (Fuse.Mem.isRetiredNodeId stateHResolved sharedId)
       , checkEq "ALIAS6 later add retired list keeps shared omits fresh" true
          (stateHResolved.retiredNodeIds.any (fun id => id == sharedId) &&
            !stateHResolved.retiredNodeIds.any (fun id => id == hId)) ]
  { name := "ALIAS6", cases := cases }

def main : IO Unit := do
  let dyn18 ← dyn18Group
  let groups := [dyn3Group, dyn4Group, dyn1Group, dyn5Group, dyn19Group, dyn8Group, dyn9Group,
    dyn10Group, dyn2Group, dyn6Group, dyn7Group, dyn11Group, dyn12Group,
    dyn13Group, dyn14Group, dyn15Group, dyn16Group, dyn17Group, dyn18,
    alias4Group, alias6Group]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseDynamicCheck

def main : IO Unit := FuseDynamicCheck.main
