import Fuse
import Fuse.Op
import Fuse.Wire
import Fuse.Provider
import Fuse.Mem

/-!
# `leanin-fuse-dynamic-delta-contract-check`

Independent deterministic behavior contract executable for DYNAD10: repeated READDIR calls on one
directory handle across a snapshot refresh stay on the pinned old listing, while a fresh OPENDIR
after the refresh sees the new listing.

The executable uses no clock, sleep, timeout, network, mount, or external process. Each scenario
group prints `ok <group> (<n> cases)` or `FAIL` details and the process exits nonzero on any
failure.
-/

namespace DeltaDirectoryCheck

open Fuse
open Fuse.Projection
open Fuse.Provider

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

private def scopeA : UserScope := { uid := 1000, gid := 2000 }

private def dirAttr (ino : UInt64) (mtime : UInt64) : NodeAttr :=
  { ino := ino
    size := 0
    mode := 0x1ed
    nlink := 2
    uid := scopeA.uid
    gid := scopeA.gid
    mtime := mtime
    mtimeNsec := 0 }

private def fileAttr (ino : UInt64) (size : Nat) (mtime : UInt64) : NodeAttr :=
  { ino := ino
    size := UInt64.ofNat size
    mode := 0x1a4
    nlink := 1
    uid := scopeA.uid
    gid := scopeA.gid
    mtime := mtime
    mtimeNsec := 0 }

private def dirEntry (path : List String) (ino : UInt64) (mtime : UInt64) : Entry :=
  { path := path, kind := .directory, attr := dirAttr ino mtime }

private def virtualEntry (path : List String) (version : UInt64) (bytes : List Nat)
    (ino : UInt64) (mtime : UInt64) : Entry :=
  let content : VirtualContent := { version := version, data := bytesOf bytes }
  { path := path
    kind := .virtual content
    attr := fileAttr ino content.data.size mtime }

private def providerOf (entries : List Entry) : State :=
  entries.foldl (fun state entry => putBaseEntry state entry) {}

private def rootEntry : Entry := dirEntry [] 1 1
private def storeEntry : Entry := dirEntry ["store"] 10 2
private def alphaV1 : Entry := virtualEntry ["store", "alpha"] 1 [1, 2, 3] 11 3
private def betaV1 : Entry := virtualEntry ["store", "beta"] 1 [10, 11] 12 4
private def gammaV1 : Entry := virtualEntry ["store", "gamma"] 1 [20] 13 5
private def aaaV1 : Entry := virtualEntry ["store", "aaa"] 1 [30, 31] 14 6
private def betaV2 : Entry := virtualEntry ["store", "beta"] 2 [40, 41, 42] 12 9

private def baseMemState : Fuse.Mem.State :=
  let entries := [rootEntry, storeEntry, alphaV1, betaV1, gammaV1]
  let state := entries.foldl (fun state entry => Fuse.Mem.putBaseEntry state entry)
    Fuse.Mem.empty
  Fuse.Mem.putMetadata state scopeA ["store"] { version := 1, entries := [] }

private def changedProvider : State :=
  let state := providerOf [rootEntry, storeEntry, alphaV1, betaV2, aaaV1]
  putMetadata state scopeA ["store"] { version := 1, entries := [] }

private def bindPaths (state : Fuse.Mem.State) (paths : List (List String)) :
    Fuse.Mem.State :=
  paths.foldl (fun state path => (Fuse.Mem.resolveNode state scopeA path).1) state

private def initialBound : Fuse.Mem.State :=
  let bound := bindPaths baseMemState
    [["store"], ["store", ".metadata.json"], ["store", "alpha"], ["store", "beta"],
      ["store", "gamma"]]
  Fuse.Mem.installSnapshot bound (Fuse.Provider.Snapshot.ofState bound.provider scopeA 0)

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) :
    Fuse.Request :=
  { header :=
      { len := 0, opcode := 0, unique := unique, nodeid := nodeid
        uid := 1000, gid := 2000, pid := 0, totalExtlen := 0, padding := 0 }
    body := body }

private def opendirRequest (unique nodeid : UInt64) : Fuse.Request :=
  mkRequest unique nodeid (.opendir { flags := 0, openFlags := 0 })

private def readdirRequest (unique fh off : UInt64) (size : UInt32) :
    Fuse.Request :=
  mkRequest unique 0
    (.readdir { fh := fh, offset := off, size := size, readFlags := 0, lockOwner := 0,
                flags := 0, padding := 0 })

private def releasedirRequest (unique fh : UInt64) : Fuse.Request :=
  mkRequest unique 0
    (.releasedir { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })

private def openFhOf? : Except Fuse.Errno Fuse.Reply → Option UInt64
  | .ok (.open out) => some out.fh
  | _ => none

private def direntsOf : Except Fuse.Errno Fuse.Reply → Option (List Fuse.Dirent)
  | .ok (.directory entries) => some entries
  | _ => none

private def namesOf (entries : List Fuse.Dirent) : List String :=
  entries.map fun dirent =>
    match String.fromUTF8? dirent.name with
    | some name => name
    | none => ""

private def expectedDirents (state : Fuse.Mem.State) (dir : List String)
    (names : List String) : List Fuse.Dirent :=
  let rec go (index : Nat) : List String → List Fuse.Dirent
    | [] => []
    | name :: rest =>
      let ino :=
        match Fuse.Mem.nodeId? state (dir ++ [name]) with
        | some id => id
        | none => 0
      { ino := ino
        off := UInt64.ofNat (index + 1)
        direntType := 8
        name := name.toUTF8 } :: go (index + 1) rest
  go 0 names

private def inoAt? (entries : List Fuse.Dirent) (index : Nat) : Option UInt64 :=
  ((entries.drop index).head?).map fun dirent => dirent.ino

private def bindingPaths : List (List String) :=
  [["store"], ["store", ".metadata.json"], ["store", "alpha"], ["store", "beta"],
    ["store", "gamma"], ["store", "aaa"]]

private def bindingVectors (state : Fuse.Mem.State) : List (Option UInt64) :=
  bindingPaths.map fun path => Fuse.Mem.nodeId? state path

private def checkEq [BEq α] [Repr α] (label : String) (expected observed : α) :
    String × Bool × String :=
  if expected == observed then
    (label, true, "")
  else
    (label, false, s!"expected {repr expected}, observed {repr observed}")

private def checkCond (label : String) (condition : Bool) (detail : String) :
    String × Bool × String :=
  if condition then (label, true, "") else (label, false, detail)

private def runGroup (name : String) (cases : List (String × Bool × String)) :
    IO Bool := do
  let mut failures := 0
  for (label, passed, detail) in cases do
    if !passed then
      failures := failures + 1
      IO.println s!"FAIL {name}/{label}: {detail}"
  if cases.isEmpty then
    IO.println s!"FAIL {name} (no cases ran)"
    pure false
  else if failures == 0 then
    IO.println s!"ok {name} ({cases.length} cases)"
    pure true
  else
    IO.println s!"FAIL {name} ({failures}/{cases.length} cases failed)"
    pure false

private def dynad10Group : IO Bool := do
  let storeId := (Fuse.Mem.nodeId? initialBound ["store"]).getD 0
  let (opened, openRes) := Fuse.Mem.handleRequest initialBound
    (opendirRequest 1 storeId)
  let fh1 := (openFhOf? openRes).getD 0
  let oldNames : List String := [".metadata.json", "alpha", "beta", "gamma"]
  let newNames : List String := [".metadata.json", "aaa", "alpha", "beta"]
  let expectedOld := expectedDirents initialBound ["store"] oldNames
  let firstSize := UInt32.ofNat (Fuse.direntSize ".metadata.json".toUTF8.size)
  let (afterFirst, firstRes) := Fuse.Mem.handleRequest opened
    (readdirRequest 2 fh1 0 firstSize)
  let firstDirents := direntsOf firstRes
  let firstNames :=
    match firstDirents with
    | some entries => namesOf entries
    | none => []
  let continuation :=
    match firstDirents with
    | some entries =>
      match entries.reverse with
      | dirent :: _ => dirent.off
      | [] => 0
    | none => 0
  let (refreshed, report) := Fuse.Mem.refreshSnapshot afterFirst scopeA changedProvider
  let (afterSecond, secondRes) := Fuse.Mem.handleRequest refreshed
    (readdirRequest 3 fh1 continuation (UInt32.ofNat 4096))
  let secondDirents := direntsOf secondRes
  let secondNames :=
    match secondDirents with
    | some entries => namesOf entries
    | none => []
  let (afterThird, thirdRes) := Fuse.Mem.handleRequest afterSecond
    (readdirRequest 4 fh1 0 (UInt32.ofNat 4096))
  let (released, releaseRes) := Fuse.Mem.handleRequest afterThird
    (releasedirRequest 5 fh1)
  let (afterFreedRead, freedReadRes) := Fuse.Mem.handleRequest released
    (readdirRequest 6 fh1 0 (UInt32.ofNat 4096))
  let expectedNewState :=
    newNames.foldl (fun state name =>
      (Fuse.Mem.resolveNode state scopeA (["store"] ++ [name])).1) refreshed
  let expectedNew := expectedDirents expectedNewState ["store"] newNames
  let (openedFresh, freshOpenRes) := Fuse.Mem.handleRequest refreshed
    (opendirRequest 7 storeId)
  let fh2 := (openFhOf? freshOpenRes).getD 0
  let (_, freshReadRes) := Fuse.Mem.handleRequest openedFresh
    (readdirRequest 8 fh2 0 (UInt32.ofNat 4096))
  let freshDirents := direntsOf freshReadRes
  let oldInos := expectedOld.map fun dirent => dirent.ino
  let oldMetadataIno := inoAt? expectedOld 0
  let oldAlphaIno := inoAt? expectedOld 1
  let oldBetaIno := inoAt? expectedOld 2
  let oldGammaIno := inoAt? expectedOld 3
  let newMetadataIno := inoAt? expectedNew 0
  let newAaaIno := inoAt? expectedNew 1
  let newAlphaIno := inoAt? expectedNew 2
  let newBetaIno := inoAt? expectedNew 3
  let preservedMetadata := oldMetadataIno == newMetadataIno && newMetadataIno != some 0
  let preservedAlpha := oldAlphaIno == newAlphaIno && newAlphaIno != some 0
  let changedBetaFresh :=
    match oldBetaIno, newBetaIno with
    | some oldId, some newId =>
      oldId != newId && !oldInos.contains newId &&
        Fuse.Mem.isRetiredNodeId refreshed oldId &&
        !Fuse.Mem.isRetiredNodeId refreshed newId &&
        Fuse.Mem.nodeId? refreshed ["store", "beta"] == none
    | _, _ => false
  let addedAaaFresh :=
    match newAaaIno with
    | some newId =>
      newId != 0 && !oldInos.contains newId && !Fuse.Mem.isRetiredNodeId refreshed newId
    | none => false
  let removedGammaRetired :=
    match oldGammaIno with
    | some oldId =>
      Fuse.Mem.nodeId? refreshed ["store", "gamma"] == none &&
        Fuse.Mem.isRetiredNodeId refreshed oldId
    | none => false
  let releaseOk :=
    match releaseRes with
    | .ok .empty => true
    | _ => false
  let freedReadBadf :=
    match freedReadRes with
    | .error .badf => true
    | _ => false
  let freshOpenOk :=
    match openFhOf? freshOpenRes with
    | some fh => fh != 0 && fh != fh1
    | none => false
  let cases :=
    [ checkEq "fixture old listing binds nonzero child ids"
        true (expectedOld.all (fun dirent => dirent.ino != 0))
    , checkEq "first bounded READDIR returns exact old listing prefix"
        (some (expectedOld.take 1)) firstDirents
    , checkCond "first bounded READDIR returns a strict prefix with nonzero continuation"
        (continuation != 0 && firstNames.length > 0 && firstNames.length < oldNames.length)
        s!"continuation {continuation}, first names {repr firstNames}"
    , checkEq "refresh report generation is 1" (1 : UInt64) report.generation
    , checkEq "refreshed snapshot generation is 1" (some (1 : UInt64))
        ((Fuse.Mem.snapshotFor? refreshed scopeA).map fun snapshot => snapshot.generation)
    , checkEq "second READDIR on same handle at continuation returns exact remaining old Dirents"
        (some (expectedOld.drop 1)) secondDirents
    , checkEq "first plus second names equal complete old listing once each"
        oldNames (firstNames ++ secondNames)
    , checkEq "third READDIR on same handle after refresh returns exact complete old listing"
        (some expectedOld) (direntsOf thirdRes)
    , checkCond "RELEASEDIR fh1 returns ok empty" releaseOk s!"{repr releaseRes}"
    , checkCond "READDIR on released handle returns badf" freedReadBadf s!"{repr freedReadRes}"
    , checkEq "READDIR after release leaves path-node bindings unchanged"
        (bindingVectors released) (bindingVectors afterFreedRead)
    , checkCond "fresh OPENDIR after refresh succeeds with fresh directory handle"
        freshOpenOk s!"observed open reply {repr freshOpenRes}, old fh {fh1}, new fh {fh2}"
    , checkEq "fresh OPENDIR then READDIR returns exact complete new listing"
        (some expectedNew) freshDirents
    , checkCond "unchanged metadata entry keeps its old node id"
        preservedMetadata s!"old {repr oldMetadataIno}, new {repr newMetadataIno}"
    , checkCond "unchanged alpha entry keeps its old node id"
        preservedAlpha s!"old {repr oldAlphaIno}, new {repr newAlphaIno}"
    , checkCond "changed beta entry receives fresh non-retired id and old id retires"
        changedBetaFresh s!"old {repr oldBetaIno}, new {repr newBetaIno}, old inos {repr oldInos}"
    , checkCond "added aaa entry receives fresh non-retired id distinct from old ids"
        addedAaaFresh s!"new {repr newAaaIno}, old inos {repr oldInos}"
    , checkCond "removed gamma entry is unbound and its old id retires"
        removedGammaRetired s!"old gamma {repr oldGammaIno}"
    ]
  runGroup "DYNAD10 Multi-READDIR across refresh on one directory handle" cases

def main : IO UInt32 := do
  let ok ← dynad10Group
  pure (if ok then 0 else 1)

end DeltaDirectoryCheck

def main : IO UInt32 := DeltaDirectoryCheck.main
