import Fuse
import Fuse.Provider
import Fuse.Mem
import Std

/-!
# `fuse-mem-check`

Deterministic in-process checks for the public `Fuse.Provider` in-memory provider model:
path remapping and resolution, shadow precedence and sorted directory listing, deterministic
metadata rendering and user-scoped `.metadata.json` virtual targets, cache-miss actions and
scope-keyed cache hits, cache invalidation, and exact storage-path policy overrides. Each check
group is named by its requirement ID; states, entries, scopes, metadata, remap rules, and policy
records are constructed as plain values, and every observed resolution, listing, rendered byte
array, and cache outcome is compared against the constructed values.
-/

namespace FuseMemCheck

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

def checkBytesEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    { label, passed := true, detail := "" }
  else
    { label, passed := false
      detail := s!"expected {repr expected.toList}, observed {repr observed.toList}" }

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

def dirAttr (ino : UInt64) (mtime : UInt64) : NodeAttr :=
  { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 0, gid := 0,
    mtime := mtime, mtimeNsec := 0 }

def backingAttr (ino size mtime : UInt64) : NodeAttr :=
  { ino := ino, size := size, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
    mtime := mtime, mtimeNsec := 0 }

def foundTargetChecks (label : String) (resolution : Resolution)
    (f : ResolvedTarget → List CheckCase) : List CheckCase :=
  match resolution with
  | .found target _ => f target
  | other =>
    [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]

def missNoneChecks (label : String) (resolution : Resolution) : List CheckCase :=
  match resolution with
  | .found _ miss => [ checkEq s!"{label} miss" CacheMissAction.none miss ]
  | other =>
    [ failCase s!"{label} resolution"
        s!"expected found with none miss, observed {repr other}" ]

def missFetchChecks (label : String) (path : Path) (backingId : Int32) (size : UInt64)
    (resolution : Resolution) : List CheckCase :=
  match resolution with
  | .found _ miss =>
    match miss with
    | .fetchBacking observedPath observedBackingId observedSize =>
      [ checkEq s!"{label} miss path binds storage path" path observedPath
      , checkEq s!"{label} miss backingId binds kind id" backingId observedBackingId
      , checkEq s!"{label} miss size binds attr size" size observedSize
      , checkEq s!"{label} miss"
          (CacheMissAction.fetchBacking path backingId size) miss
      ]
    | other =>
      [ failCase s!"{label} miss"
          s!"expected fetchBacking {repr path} {backingId} {size}, observed {repr other}" ]
  | other =>
    [ failCase s!"{label} resolution"
        s!"expected found with fetchBacking miss, observed {repr other}" ]

def missGenerateChecks (label : String) (scope : UserScope) (dir : Path)
    (resolution : Resolution) : List CheckCase :=
  match resolution with
  | .found _ miss =>
    match miss with
    | .generateMetadata observedScope observedDir =>
      [ checkEq s!"{label} miss scope binds scope" scope observedScope
      , checkEq s!"{label} miss dir binds metadata parent" dir observedDir
      , checkEq s!"{label} miss"
          (CacheMissAction.generateMetadata scope dir) miss
      ]
    | other =>
      [ failCase s!"{label} miss"
          s!"expected generateMetadata {repr scope} {repr dir}, observed {repr other}" ]
  | other =>
    [ failCase s!"{label} resolution"
        s!"expected found with generateMetadata miss, observed {repr other}" ]

def pendingGenerateChecks (label : String) (scope : UserScope) (dir : Path)
    (resolution : Resolution) : List CheckCase :=
  match resolution with
  | .pending miss =>
    match miss with
    | .generateMetadata observedScope observedDir =>
      [ checkEq s!"{label} miss scope binds scope" scope observedScope
      , checkEq s!"{label} miss dir binds metadata parent" dir observedDir
      , checkEq s!"{label} resolution"
          (Resolution.pending (CacheMissAction.generateMetadata scope dir)) resolution
      ]
    | other =>
      [ failCase s!"{label} miss"
          s!"expected generateMetadata {repr scope} {repr dir}, observed {repr other}" ]
  | other =>
    [ failCase s!"{label} resolution"
        s!"expected pending generateMetadata, observed {repr other}" ]

def virtualTargetChecks (label : String) (expectedVersion : UInt64) (expectedData : ByteArray)
    (resolution : Resolution) (f : VirtualContent → ResolvedTarget → List CheckCase) :
    List CheckCase :=
  match resolution with
  | .found target _ =>
    match target.kind with
    | .virtual content =>
      [ checkEq s!"{label} virtual version" expectedVersion content.version
      , checkBytesEq s!"{label} virtual data" expectedData content.data
      , checkEq s!"{label} virtual size binds data length" (UInt64.ofNat expectedData.size)
          content.size
      , checkEq s!"{label} target kind" (NodeKind.virtual content) target.kind
      ] ++ f content target
    | other =>
      [ failCase s!"{label} kind" s!"expected virtual, observed {repr other}" ]
  | other =>
    [ failCase s!"{label} resolution" s!"expected found virtual, observed {repr other}" ]

def listChecks (label : String) (expected : List DirEntry)
    (result : Except Errno (List DirEntry)) : List CheckCase :=
  match result with
  | .ok entries => [ checkEq s!"{label} entries" expected entries ]
  | .error errno =>
    [ failCase s!"{label} listing"
        s!"expected ok {repr expected}, observed error {repr errno}" ]

def listErrorChecks (label : String) (expectedErrno : Errno)
    (result : Except Errno (List DirEntry)) : List CheckCase :=
  match result with
  | .ok entries =>
    [ failCase s!"{label} listing"
        s!"expected error {repr expectedErrno}, observed ok {repr entries}" ]
  | .error errno => [ checkEq s!"{label} error" expectedErrno errno ]

-- MEM1 ------------------------------------------------------------------------------------------

def mem1Group : CheckGroup :=
  let scope : UserScope := { uid := 1000, gid := 2000 }
  let storeDirAttr := dirAttr 10 1
  let backingId : Int32 := 7
  let fileAttr := backingAttr 11 500 3000
  let fileAttrWithNsec : NodeAttr := { fileAttr with mtimeNsec := 5 }
  let storedPath : Path := ["store", "file"]
  let baseState : State :=
    let s0 := putBaseEntry {}
      { path := ["store"], kind := .directory, attr := storeDirAttr }
    putBaseEntry s0
      { path := storedPath, kind := .backing backingId, attr := fileAttrWithNsec }
  let rulesFirst : List RemapRule :=
    [ { source := ["a"], target := ["x", "y"] }
    , { source := ["a", "b"], target := ["z"] } ]
  let rulesNoChain : List RemapRule :=
    [ { source := ["a"], target := ["b"] }
    , { source := ["b"], target := ["c"] } ]
  let rulesSingle : List RemapRule :=
    [ { source := ["logical"], target := ["store"] } ]
  let rulesBoundary : List RemapRule :=
    [ { source := ["ab"], target := ["q"] } ]
  let rulesNone : List RemapRule := []
  let remappedState := addRemap baseState { source := ["logical"], target := ["store"] }
  let resolved := resolve remappedState scope ["logical", "file"]
  let expectedMiss : CacheMissAction :=
    .fetchBacking storedPath backingId fileAttrWithNsec.size
  let cases : List CheckCase :=
    [ checkEq "first matching rule selected" ["x", "y", "b", "c"]
        (applyRemap rulesFirst ["a", "b", "c"])
    , checkBool "second rule target absent when first matches"
        (applyRemap rulesFirst ["a", "b", "c"] != ["z"])
    , checkEq "rules do not chain" ["b", "x"] (applyRemap rulesNoChain ["a", "x"])
    , checkBool "rewritten target not re-applied"
        (applyRemap rulesNoChain ["a", "x"] != ["c", "x"])
    , checkEq "non-matching path unchanged" ["other", "x"]
        (applyRemap rulesSingle ["other", "x"])
    , checkEq "component boundary does not match" ["a", "b"]
        (applyRemap rulesBoundary ["a", "b"])
    , checkEq "component prefix matches full component" ["q", "x"]
        (applyRemap rulesBoundary ["ab", "x"])
    , checkEq "empty rule set unchanged" ["p"] (applyRemap rulesNone ["p"])
    , checkEq "isNormal normal path" true (Path.isNormal ["logical", "file"])
    , checkEq "isNormal parent component" false (Path.isNormal ["logical", "..", "file"])
    ]
    ++ missFetchChecks "logical file" storedPath backingId fileAttrWithNsec.size resolved
    ++ foundTargetChecks "logical file" resolved (fun target =>
      [ checkEq "resolved kind binds backing id" (NodeKind.backing backingId) target.kind
      , checkEq "resolved attr binds entry attr" fileAttrWithNsec target.attr
      , checkEq "resolved attr ino binds entry" fileAttrWithNsec.ino target.attr.ino
      , checkEq "resolved attr size binds entry" fileAttrWithNsec.size target.attr.size
      , checkEq "resolved attr mode binds entry" fileAttrWithNsec.mode target.attr.mode
      , checkEq "resolved attr nlink binds entry" fileAttrWithNsec.nlink target.attr.nlink
      , checkEq "resolved attr uid binds entry" fileAttrWithNsec.uid target.attr.uid
      , checkEq "resolved attr gid binds entry" fileAttrWithNsec.gid target.attr.gid
      , checkEq "resolved attr mtime binds entry" fileAttrWithNsec.mtime target.attr.mtime
      , checkEq "resolved attr mtimeNsec binds entry" fileAttrWithNsec.mtimeNsec
          target.attr.mtimeNsec
      , checkEq "resolved openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ [ checkEq "full resolution binds target and miss"
           (Resolution.found
             { kind := NodeKind.backing backingId, attr := fileAttrWithNsec,
               openPolicy := .mode }
             expectedMiss)
           resolved
       , checkEq "missing storage path notFound" Resolution.notFound
           (resolve remappedState scope ["store", "missing"])
       , checkEq "parent component path notFound" Resolution.notFound
           (resolve remappedState scope ["logical", "..", "file"])
       , checkEq "dot component path notFound" Resolution.notFound
           (resolve remappedState scope ["logical", ".", "file"])
       , checkEq "dot path notFound" Resolution.notFound
           (resolve remappedState scope ["."])
       , checkEq "empty component path notFound" Resolution.notFound
           (resolve remappedState scope [""])
       , checkEq "parent path notFound" Resolution.notFound
           (resolve remappedState scope [".."])
       ]
  { name := "MEM1", cases := cases }

-- MEM2 ------------------------------------------------------------------------------------------

def mem2Group : CheckGroup :=
  let scope : UserScope := { uid := 1000, gid := 2000 }
  let storeDirAttr := dirAttr 10 1
  let baseSharedAttr := backingAttr 12 20 10
  let bBaseAttr := backingAttr 13 30 11
  let subAttr := dirAttr 14 12
  let deepAttr := backingAttr 15 40 13
  let storedMetaAttr := backingAttr 16 90 14
  let shadowSharedAttr := backingAttr 22 3 20
  let zShadowAttr := dirAttr 23 21
  let replacedSharedAttr := backingAttr 24 1 30
  let contentV1 : VirtualContent := { version := 1, data := bytesOf [7, 8, 9] }
  let contentV2 : VirtualContent := { version := 2, data := bytesOf [1] }
  let baseSharedEntry : Entry :=
    { path := ["store", "a-shared"], kind := .backing 2, attr := baseSharedAttr }
  let stateBase : State :=
    let s0 := putBaseEntry {} { path := ["store"], kind := .directory, attr := storeDirAttr }
    let s1 := putBaseEntry s0 baseSharedEntry
    let s2 := putBaseEntry s1
      { path := ["store", "b-base"], kind := .backing 3, attr := bBaseAttr }
    let s3 := putBaseEntry s2
      { path := ["store", "sub"], kind := .directory, attr := subAttr }
    let s4 := putBaseEntry s3
      { path := ["store", "sub", "deep"], kind := .backing 4, attr := deepAttr }
    putBaseEntry s4
      { path := ["store", metadataFileName], kind := .backing 9, attr := storedMetaAttr }
  let shadowSharedEntry : Entry :=
    { path := ["store", "a-shared"], kind := .virtual contentV1, attr := shadowSharedAttr }
  let state :=
    let s1 := putShadowEntry stateBase shadowSharedEntry
    putShadowEntry s1
      { path := ["store", "z-shadow"], kind := .directory, attr := zShadowAttr }
  let replacedState :=
    putShadowEntry state
      { path := ["store", "a-shared"], kind := .virtual contentV2, attr := replacedSharedAttr }
  let remappedState := addRemap state { source := ["view"], target := ["store"] }
  let resolved := resolve state scope ["store", "a-shared"]
  let replacedResolved := resolve replacedState scope ["store", "a-shared"]
  let storeEntries : List DirEntry :=
    [ { name := metadataFileName, kind := .virtual }
    , { name := "a-shared", kind := .virtual }
    , { name := "b-base", kind := .backing }
    , { name := "sub", kind := .directory }
    , { name := "z-shadow", kind := .directory }
    ]
  let subEntries : List DirEntry :=
    [ { name := metadataFileName, kind := .virtual }
    , { name := "deep", kind := .backing }
    ]
  let storeListingChecks :=
    match list state ["store"] with
    | .ok entries =>
      [ checkEq "store listing exact sorted children" storeEntries entries
      , checkEq "store listing metadata name binds virtual"
          (some EntryKind.virtual)
          ((entries.find? (fun e => e.name == metadataFileName)).map (fun e => e.kind))
      , checkEq "store listing a-shared binds shadow virtual"
          (some EntryKind.virtual)
          ((entries.find? (fun e => e.name == "a-shared")).map (fun e => e.kind))
      , checkEq "store listing b-base binds backing"
          (some EntryKind.backing)
          ((entries.find? (fun e => e.name == "b-base")).map (fun e => e.kind))
      , checkEq "store listing sub binds directory"
          (some EntryKind.directory)
          ((entries.find? (fun e => e.name == "sub")).map (fun e => e.kind))
      , checkEq "store listing z-shadow binds directory"
          (some EntryKind.directory)
          ((entries.find? (fun e => e.name == "z-shadow")).map (fun e => e.kind))
      , checkBool "store listing omitted nested deep"
          (entries.all (fun e => e.name != "deep"))
      ]
    | .error errno =>
      [ failCase "store listing"
          s!"expected ok {repr storeEntries}, observed error {repr errno}" ]
  let subListingChecks :=
    match list state ["store", "sub"] with
    | .ok entries =>
      [ checkEq "sub listing exact sorted children" subEntries entries
      , checkEq "sub listing deep binds backing"
          (some EntryKind.backing)
          ((entries.find? (fun e => e.name == "deep")).map (fun e => e.kind))
      ]
    | .error errno =>
      [ failCase "sub listing"
          s!"expected ok {repr subEntries}, observed error {repr errno}" ]
  let remappedListingChecks :=
    match list state ["store"], list remappedState ["view"] with
    | .ok expected, .ok observed =>
      [ checkEq "remapped listing equals storage listing" expected observed ]
    | .ok expected, .error errno =>
      [ failCase "remapped listing"
          s!"expected ok {repr expected}, observed error {repr errno}" ]
    | .error errno, _ =>
      [ failCase "storage listing"
          s!"expected ok, observed error {repr errno}" ]
  let cases : List CheckCase :=
    missNoneChecks "shadow precedence" resolved
    ++ foundTargetChecks "shadow precedence" resolved (fun target =>
      [ checkEq "shadow target kind binds shadow content" (NodeKind.virtual contentV1)
          target.kind
      , checkEq "shadow target attr binds shadow attr" shadowSharedAttr target.attr
      , checkEq "shadow ino binds shadow attr" shadowSharedAttr.ino target.attr.ino
      , checkEq "shadow size binds shadow attr" shadowSharedAttr.size target.attr.size
      , checkEq "shadow mode binds shadow attr" shadowSharedAttr.mode target.attr.mode
      , checkEq "shadow nlink binds shadow attr" shadowSharedAttr.nlink target.attr.nlink
      , checkEq "shadow uid binds shadow attr" shadowSharedAttr.uid target.attr.uid
      , checkEq "shadow gid binds shadow attr" shadowSharedAttr.gid target.attr.gid
      , checkEq "shadow mtime binds shadow attr" shadowSharedAttr.mtime target.attr.mtime
      , checkEq "shadow mtimeNsec binds shadow attr" shadowSharedAttr.mtimeNsec
          target.attr.mtimeNsec
      , checkBool "shadow kind differs from base kind"
          (target.kind != NodeKind.backing 2)
      , checkBool "shadow ino differs from base ino"
          (target.attr.ino != baseSharedAttr.ino)
      , checkEq "shadow openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ [ checkEq "shadow full resolution"
           (Resolution.found
             { kind := .virtual contentV1, attr := shadowSharedAttr, openPolicy := .mode }
             .none)
           resolved
       ]
    ++ missNoneChecks "replaced shadow" replacedResolved
    ++ foundTargetChecks "replaced shadow" replacedResolved (fun target =>
      [ checkEq "replaced shadow kind binds new content" (NodeKind.virtual contentV2)
          target.kind
      , checkEq "replaced shadow attr binds newest attr" replacedSharedAttr target.attr
      , checkEq "replaced shadow ino binds newest attr" replacedSharedAttr.ino
          target.attr.ino
      , checkEq "replaced shadow openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ storeListingChecks
    ++ remappedListingChecks
    ++ subListingChecks
    ++ listErrorChecks "missing directory" .noent (list state ["missing"])
    ++ listErrorChecks "non-directory target" .notdir (list state ["store", "b-base"])
    ++ listErrorChecks "parent path" .noent (list state [".."])
    ++ listErrorChecks "empty component path" .noent (list state [""])
  { name := "MEM2", cases := cases }

-- MEM3 ------------------------------------------------------------------------------------------

def mem3Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let dataDirAttr := dirAttr 5 1
  let storedMetaAttr := backingAttr 6 90 50
  let baseState : State :=
    let s0 := putBaseEntry {} { path := ["data"], kind := .directory, attr := dataDirAttr }
    putBaseEntry s0
      { path := ["data", metadataFileName], kind := .backing 9, attr := storedMetaAttr }
  let quoteValue : String := "a\"b\\c"
  let metaA : Metadata :=
    { version := 4
      entries := [("zeta", "last"), ("alpha", "first"), ("quote", quoteValue)] }
  let metaASorted : Metadata :=
    { version := 4
      entries := [("alpha", "first"), ("quote", quoteValue), ("zeta", "last")] }
  let metaAVersion : Metadata := { version := 5, entries := metaA.entries }
  let metaEmpty : Metadata := { version := 7, entries := [] }
  let metaB : Metadata := { version := 9, entries := [("k", "v")] }
  let stateA := putMetadata baseState scopeA ["data"] metaA
  let stateB := putMetadata stateA scopeB ["data"] metaB
  let expectedMetaAJson : String :=
    "{\"version\":4,\"entries\":[[\"alpha\",\"first\"],[\"quote\",\"a\\\"b\\\\c\"],[\"zeta\",\"last\"]]}"
  let expectedMetaABytes : ByteArray := expectedMetaAJson.toUTF8
  let expectedMetaEmptyJson : String := "{\"version\":7,\"entries\":[]}"
  let expectedMetaEmptyBytes : ByteArray := expectedMetaEmptyJson.toUTF8
  let expectedSizeA : UInt64 := UInt64.ofNat expectedMetaABytes.size
  let expectedAttrA : NodeAttr :=
    { ino := 0, size := expectedSizeA, mode := 0x124, nlink := 1,
      uid := scopeA.uid, gid := scopeA.gid, mtime := metaA.version, mtimeNsec := 0 }
  let resScopeA := resolve stateA scopeA ["data", metadataFileName]
  let resScopeB := resolve stateA scopeB ["data", metadataFileName]
  let resStateBScopeA := resolve stateB scopeA ["data", metadataFileName]
  let resStateBScopeB := resolve stateB scopeB ["data", metadataFileName]
  let cases : List CheckCase :=
    [ checkBytesEq "metaA renders exact sorted escaped JSON bytes" expectedMetaABytes
        (Metadata.renderJson metaA)
    , checkBytesEq "metaASorted renders byte-identical" (Metadata.renderJson metaA)
        (Metadata.renderJson metaASorted)
    , checkBool "metaAVersion renders differently"
        (Metadata.renderJson metaAVersion != Metadata.renderJson metaA)
    , checkBytesEq "metaEmpty renders exact JSON bytes" expectedMetaEmptyBytes
        (Metadata.renderJson metaEmpty)
    ]
    ++ virtualTargetChecks "scopeA metadata" metaA.version expectedMetaABytes resScopeA
        (fun content target =>
      [ checkBytesEq "scopeA metadata content data binds rendered"
          (Metadata.renderJson metaA) content.data
      , checkEq "scopeA metadata content size binds rendered length" expectedSizeA
          content.size
      , checkEq "scopeA metadata attr binds constructed attr" expectedAttrA target.attr
      , checkEq "scopeA metadata attr ino" (0 : UInt64) target.attr.ino
      , checkEq "scopeA metadata attr size binds content size" content.size
          target.attr.size
      , checkEq "scopeA metadata attr mode" (0x124 : UInt32) target.attr.mode
      , checkEq "scopeA metadata attr nlink" (1 : UInt32) target.attr.nlink
      , checkEq "scopeA metadata attr uid binds scope" scopeA.uid target.attr.uid
      , checkEq "scopeA metadata attr gid binds scope" scopeA.gid target.attr.gid
      , checkEq "scopeA metadata attr mtime binds version" metaA.version
          target.attr.mtime
      , checkEq "scopeA metadata attr mtimeNsec" (0 : UInt32) target.attr.mtimeNsec
      , checkEq "scopeA metadata openPolicy default" OpenPolicy.mode target.openPolicy
      , checkBool "stored backing metadata shadowed" (target.kind != NodeKind.backing 9)
      ])
    ++ missGenerateChecks "scopeA metadata" scopeA ["data"] resScopeA
    ++ pendingGenerateChecks "scopeB absent metadata" scopeB ["data"] resScopeB
    ++ virtualTargetChecks "stateB scopeA metadata" metaA.version expectedMetaABytes
        resStateBScopeA (fun content target =>
      [ checkBytesEq "stateB scopeA content binds rendered metaA"
          (Metadata.renderJson metaA) content.data
      , checkEq "stateB scopeA attr uid binds scopeA" scopeA.uid target.attr.uid
      , checkEq "stateB scopeA attr gid binds scopeA" scopeA.gid target.attr.gid
      , checkEq "stateB scopeA attr mtime binds metaA version" metaA.version
          target.attr.mtime
      ])
    ++ missGenerateChecks "stateB scopeA metadata" scopeA ["data"] resStateBScopeA
    ++ virtualTargetChecks "stateB scopeB metadata" metaB.version
        (Metadata.renderJson metaB) resStateBScopeB (fun content target =>
      [ checkBytesEq "stateB scopeB content binds rendered metaB"
          (Metadata.renderJson metaB) content.data
      , checkEq "stateB scopeB attr uid binds scopeB" scopeB.uid target.attr.uid
      , checkEq "stateB scopeB attr gid binds scopeB" scopeB.gid target.attr.gid
      , checkEq "stateB scopeB attr mtime binds metaB version" metaB.version
          target.attr.mtime
      ])
    ++ missGenerateChecks "stateB scopeB metadata" scopeB ["data"] resStateBScopeB
    ++ [ checkEq "missing metadata directory notFound" Resolution.notFound
           (resolve stateA scopeA ["nodir", metadataFileName])
       ]
  { name := "MEM3", cases := cases }

-- MEM4 ------------------------------------------------------------------------------------------

def mem4Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let dataDirAttr := dirAttr 1 1
  let blobAttr := backingAttr 2 9000 10
  let storedContent : VirtualContent := { version := 3, data := bytesOf [1, 2, 3] }
  let storedAttr := backingAttr 3 3 11
  let storeDirAttr := dirAttr 4 1
  let remappedAttr := backingAttr 5 700 12
  let metaA : Metadata := { version := 5, entries := [("a", "1")] }
  let metaB : Metadata := { version := 7, entries := [("b", "2")] }
  let baseState : State :=
    let s0 := putBaseEntry {} { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s1 := putBaseEntry s0
      { path := ["data", "blob.bin"], kind := .backing 42, attr := blobAttr }
    let s2 := putBaseEntry s1
      { path := ["data", "stored.txt"], kind := .virtual storedContent, attr := storedAttr }
    let s3 := putBaseEntry s2
      { path := ["store"], kind := .directory, attr := storeDirAttr }
    let s4 := putBaseEntry s3
      { path := ["store", "remapped.bin"], kind := .backing 55, attr := remappedAttr }
    let s5 := addRemap s4 { source := ["alias"], target := ["store"] }
    let s6 := putMetadata s5 scopeA ["data"] metaA
    putMetadata s6 scopeB ["data"] metaB
  let blobPath : Path := ["data", "blob.bin"]
  let blobAttrSize := blobAttr.size
  let resBlob := resolve baseState scopeA blobPath
  let blobCached := markCached baseState scopeA blobPath 0
  let resBlobCachedA := resolve blobCached scopeA blobPath
  let resBlobCachedB := resolve blobCached scopeB blobPath
  let resStored := resolve baseState scopeA ["data", "stored.txt"]
  let resDir := resolve baseState scopeA ["data"]
  let resMetaUncachedA := resolve baseState scopeA ["data", metadataFileName]
  let resMetaCached5A :=
    resolve (markCached baseState scopeA ["data", metadataFileName] 5) scopeA
      ["data", metadataFileName]
  let resMetaCached4A :=
    resolve (markCached baseState scopeA ["data", metadataFileName] 4) scopeA
      ["data", metadataFileName]
  let resMetaUncachedB := resolve baseState scopeB ["data", metadataFileName]
  let resMetaCached7B :=
    resolve (markCached baseState scopeB ["data", metadataFileName] 7) scopeB
      ["data", metadataFileName]
  let resMetaCached7A :=
    resolve (markCached baseState scopeA ["data", metadataFileName] 7) scopeA
      ["data", metadataFileName]
  let resRemapped := resolve baseState scopeA ["alias", "remapped.bin"]
  let metadataTargetChecks (label : String) (scope : UserScope) (metaVal : Metadata)
      (resolution : Resolution) :=
    virtualTargetChecks label metaVal.version (Metadata.renderJson metaVal) resolution
      (fun content target =>
        [ checkBytesEq s!"{label} content data binds rendered" (Metadata.renderJson metaVal)
            content.data
        , checkEq s!"{label} attr ino" (0 : UInt64) target.attr.ino
        , checkEq s!"{label} attr size binds content size" content.size target.attr.size
        , checkEq s!"{label} attr mode" (0x124 : UInt32) target.attr.mode
        , checkEq s!"{label} attr nlink" (1 : UInt32) target.attr.nlink
        , checkEq s!"{label} attr uid binds scope" scope.uid target.attr.uid
        , checkEq s!"{label} attr gid binds scope" scope.gid target.attr.gid
        , checkEq s!"{label} attr mtime binds metadata version" metaVal.version
            target.attr.mtime
        , checkEq s!"{label} attr mtimeNsec" (0 : UInt32) target.attr.mtimeNsec
        , checkEq s!"{label} openPolicy default" OpenPolicy.mode target.openPolicy
        ])
  let cases : List CheckCase :=
    missFetchChecks "blob uncached" blobPath 42 blobAttrSize resBlob
    ++ foundTargetChecks "blob uncached" resBlob (fun target =>
      [ checkEq "blob kind binds backing id" (NodeKind.backing 42) target.kind
      , checkEq "blob attr binds entry attr" blobAttr target.attr
      , checkEq "blob openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ [ checkEq "blob uncached full resolution"
           (Resolution.found
             { kind := .backing 42, attr := blobAttr, openPolicy := .mode }
             (.fetchBacking blobPath 42 blobAttrSize))
           resBlob
       ]
    ++ missNoneChecks "blob cached scopeA" resBlobCachedA
    ++ foundTargetChecks "blob cached scopeA" resBlobCachedA (fun target =>
      [ checkEq "blob cached scopeA kind" (NodeKind.backing 42) target.kind
      , checkEq "blob cached scopeA attr" blobAttr target.attr
      ])
    ++ missFetchChecks "blob cached scopeA still misses scopeB" blobPath 42 blobAttrSize
        resBlobCachedB
    ++ foundTargetChecks "stored virtual" resStored (fun target =>
      [ checkEq "stored virtual kind binds content" (NodeKind.virtual storedContent)
          target.kind
      , checkEq "stored virtual attr binds entry attr" storedAttr target.attr
      , checkEq "stored virtual openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ missNoneChecks "stored virtual" resStored
    ++ foundTargetChecks "directory" resDir (fun target =>
      [ checkEq "directory kind" NodeKind.directory target.kind
      , checkEq "directory attr binds entry attr" dataDirAttr target.attr
      , checkEq "directory openPolicy default" OpenPolicy.mode target.openPolicy
      ])
    ++ missNoneChecks "directory" resDir
    ++ metadataTargetChecks "metadata uncached scopeA" scopeA metaA resMetaUncachedA
    ++ missGenerateChecks "metadata uncached scopeA" scopeA ["data"] resMetaUncachedA
    ++ metadataTargetChecks "metadata cached matching version scopeA" scopeA metaA
        resMetaCached5A
    ++ missNoneChecks "metadata cached matching version scopeA" resMetaCached5A
    ++ metadataTargetChecks "metadata cached mismatch version scopeA" scopeA metaA
        resMetaCached4A
    ++ missGenerateChecks "metadata cached mismatch version scopeA" scopeA ["data"]
        resMetaCached4A
    ++ metadataTargetChecks "metadata uncached scopeB" scopeB metaB resMetaUncachedB
    ++ missGenerateChecks "metadata uncached scopeB" scopeB ["data"] resMetaUncachedB
    ++ metadataTargetChecks "metadata cached matching version scopeB" scopeB metaB
        resMetaCached7B
    ++ missNoneChecks "metadata cached matching version scopeB" resMetaCached7B
    ++ metadataTargetChecks "metadata cached at scopeB version for scopeA" scopeA metaA
        resMetaCached7A
    ++ missGenerateChecks "metadata cached at scopeB version for scopeA" scopeA ["data"]
        resMetaCached7A
    ++ missFetchChecks "remapped alias backing" ["store", "remapped.bin"] 55 remappedAttr.size
        resRemapped
    ++ foundTargetChecks "remapped alias backing" resRemapped (fun target =>
      [ checkEq "remapped kind binds backing id" (NodeKind.backing 55) target.kind
      , checkEq "remapped attr binds entry attr" remappedAttr target.attr
      , checkEq "remapped openPolicy default" OpenPolicy.mode target.openPolicy
      ])
  { name := "MEM4", cases := cases }

-- MEM5 ------------------------------------------------------------------------------------------

def mem5Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let dataDirAttr := dirAttr 1 1
  let blobAttr := backingAttr 2 100 10
  let shadowedBaseAttr := backingAttr 3 80 11
  let otherDirAttr := dirAttr 4 1
  let otherXAttr := backingAttr 5 10 12
  let metaA : Metadata := { version := 1, entries := [("a", "1")] }
  let metaB : Metadata := { version := 2, entries := [("b", "2")] }
  let metaA2 : Metadata := { version := 2, entries := [("updated", "yes")] }
  let shadowEntry : Entry :=
    { path := ["data", "shadowed"], kind := .backing 8, attr := backingAttr 33 88 21 }
  let baseEntry : Entry :=
    { path := ["data", "blob"], kind := .backing 3, attr := backingAttr 22 100 13 }
  let base : State :=
    let s0 := putBaseEntry {} { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s1 := putBaseEntry s0
      { path := ["data", "blob"], kind := .backing 3, attr := blobAttr }
    let s2 := putBaseEntry s1
      { path := ["data", "shadowed"], kind := .backing 8, attr := shadowedBaseAttr }
    let s3 := putBaseEntry s2
      { path := ["other"], kind := .directory, attr := otherDirAttr }
    let s4 := putBaseEntry s3
      { path := ["other", "x"], kind := .backing 9, attr := otherXAttr }
    let s5 := putMetadata s4 scopeA ["data"] metaA
    putMetadata s5 scopeB ["data"] metaB
  let cached : State :=
    let c1 := markCached base scopeA ["data", "blob"] 9
    let c2 := markCached c1 scopeB ["data", "blob"] 9
    let c3 := markCached c2 scopeA ["data", "shadowed"] 0
    let c4 := markCached c3 scopeB ["data", "shadowed"] 0
    let c5 := markCached c4 scopeA ["data", metadataFileName] 1
    let c6 := markCached c5 scopeB ["data", metadataFileName] 2
    let c7 := markCached c6 scopeA ["other", "x"] 0
    markCached c7 scopeB ["other", "x"] 0
  let blobPath : Path := ["data", "blob"]
  let shadowedPath : Path := ["data", "shadowed"]
  let otherXPath : Path := ["other", "x"]
  let invalidated := invalidate cached scopeA blobPath
  let invalidatedScope := invalidateScope cached scopeA
  let metaUpdated := putMetadata cached scopeA ["data"] metaA2
  let policySet := putPolicy cached blobPath .allow
  let baseReplaced := putBaseEntry cached baseEntry
  let shadowReplaced := putShadowEntry cached shadowEntry
  let rule : RemapRule := { source := ["alias"], target := ["data"] }
  let remapAdded := addRemap cached rule
  let cases : List CheckCase :=
    -- invalidate scope A ["data","blob"]
    missFetchChecks "invalidate blob scopeA blob" blobPath 3 blobAttr.size
      (resolve invalidated scopeA blobPath)
    ++ missNoneChecks "invalidate blob scopeA metadata still cached"
      (resolve invalidated scopeA ["data", metadataFileName])
    ++ missNoneChecks "invalidate blob scopeB blob still cached"
      (resolve invalidated scopeB blobPath)
    ++ missNoneChecks "invalidate blob scopeA other still cached"
      (resolve invalidated scopeA otherXPath)
    -- invalidateScope scope A
    ++ missFetchChecks "invalidateScope scopeA blob" blobPath 3 blobAttr.size
      (resolve invalidatedScope scopeA blobPath)
    ++ missGenerateChecks "invalidateScope scopeA metadata" scopeA ["data"]
      (resolve invalidatedScope scopeA ["data", metadataFileName])
    ++ missFetchChecks "invalidateScope scopeA other x" otherXPath 9 otherXAttr.size
      (resolve invalidatedScope scopeA otherXPath)
    ++ missNoneChecks "invalidateScope scopeA keeps scopeB blob"
      (resolve invalidatedScope scopeB blobPath)
    ++ missNoneChecks "invalidateScope scopeA keeps scopeB metadata"
      (resolve invalidatedScope scopeB ["data", metadataFileName])
    ++ missNoneChecks "invalidateScope scopeA keeps scopeB other x"
      (resolve invalidatedScope scopeB otherXPath)
    -- putMetadata scope A ["data"] metaA2
    ++ virtualTargetChecks "putMetadata scopeA metadata" metaA2.version
        (Metadata.renderJson metaA2)
        (resolve metaUpdated scopeA ["data", metadataFileName])
        (fun content target =>
          [ checkBytesEq "putMetadata scopeA content data binds rendered"
              (Metadata.renderJson metaA2) content.data
          , checkEq "putMetadata scopeA content version binds metaA2" metaA2.version
              content.version
          , checkEq "putMetadata scopeA attr mtime binds metaA2 version" metaA2.version
              target.attr.mtime
          ])
    ++ missGenerateChecks "putMetadata scopeA metadata" scopeA ["data"]
        (resolve metaUpdated scopeA ["data", metadataFileName])
    ++ missNoneChecks "putMetadata keeps scopeB metadata cached"
        (resolve metaUpdated scopeB ["data", metadataFileName])
    ++ missNoneChecks "putMetadata keeps scopeA blob cached"
        (resolve metaUpdated scopeA blobPath)
    ++ missNoneChecks "putMetadata keeps scopeA other cached"
        (resolve metaUpdated scopeA otherXPath)
    -- putPolicy ["data","blob"] .allow
    ++ missFetchChecks "putPolicy scopeA blob" blobPath 3 blobAttr.size
        (resolve policySet scopeA blobPath)
    ++ foundTargetChecks "putPolicy scopeA blob" (resolve policySet scopeA blobPath)
        (fun target => [ checkEq "putPolicy scopeA blob openPolicy" OpenPolicy.allow
          target.openPolicy ])
    ++ missFetchChecks "putPolicy scopeB blob" blobPath 3 blobAttr.size
        (resolve policySet scopeB blobPath)
    ++ foundTargetChecks "putPolicy scopeB blob" (resolve policySet scopeB blobPath)
        (fun target => [ checkEq "putPolicy scopeB blob openPolicy" OpenPolicy.allow
          target.openPolicy ])
    ++ missNoneChecks "putPolicy keeps scopeA metadata cached"
        (resolve policySet scopeA ["data", metadataFileName])
    ++ missNoneChecks "putPolicy keeps scopeB metadata cached"
        (resolve policySet scopeB ["data", metadataFileName])
    ++ missNoneChecks "putPolicy keeps scopeA other cached"
        (resolve policySet scopeA otherXPath)
    -- putBaseEntry baseEntry
    ++ missFetchChecks "putBaseEntry scopeA blob" blobPath 3 baseEntry.attr.size
        (resolve baseReplaced scopeA blobPath)
    ++ foundTargetChecks "putBaseEntry scopeA blob" (resolve baseReplaced scopeA blobPath)
        (fun target =>
          [ checkEq "putBaseEntry scopeA blob attr ino" baseEntry.attr.ino target.attr.ino
          , checkEq "putBaseEntry scopeA blob attr binds entry" baseEntry.attr target.attr
          ])
    ++ missFetchChecks "putBaseEntry scopeB blob" blobPath 3 baseEntry.attr.size
        (resolve baseReplaced scopeB blobPath)
    ++ foundTargetChecks "putBaseEntry scopeB blob" (resolve baseReplaced scopeB blobPath)
        (fun target =>
          [ checkEq "putBaseEntry scopeB blob attr ino" baseEntry.attr.ino target.attr.ino
          ])
    ++ missNoneChecks "putBaseEntry keeps scopeA metadata cached"
        (resolve baseReplaced scopeA ["data", metadataFileName])
    ++ missNoneChecks "putBaseEntry keeps scopeA other cached"
        (resolve baseReplaced scopeA otherXPath)
    -- putShadowEntry shadowEntry
    ++ missFetchChecks "putShadowEntry scopeA shadowed" shadowedPath 8 shadowEntry.attr.size
        (resolve shadowReplaced scopeA shadowedPath)
    ++ foundTargetChecks "putShadowEntry scopeA shadowed"
        (resolve shadowReplaced scopeA shadowedPath)
        (fun target =>
          [ checkEq "putShadowEntry scopeA attr ino" shadowEntry.attr.ino target.attr.ino
          , checkEq "putShadowEntry scopeA attr binds entry" shadowEntry.attr target.attr
          ])
    ++ missFetchChecks "putShadowEntry scopeB shadowed" shadowedPath 8 shadowEntry.attr.size
        (resolve shadowReplaced scopeB shadowedPath)
    ++ foundTargetChecks "putShadowEntry scopeB shadowed"
        (resolve shadowReplaced scopeB shadowedPath)
        (fun target =>
          [ checkEq "putShadowEntry scopeB attr ino" shadowEntry.attr.ino target.attr.ino
          ])
    ++ missNoneChecks "putShadowEntry keeps scopeA blob cached"
        (resolve shadowReplaced scopeA blobPath)
    ++ missNoneChecks "putShadowEntry keeps scopeA metadata cached"
        (resolve shadowReplaced scopeA ["data", metadataFileName])
    ++ missNoneChecks "putShadowEntry keeps scopeA other cached"
        (resolve shadowReplaced scopeA otherXPath)
    -- addRemap clears all cache
    ++ [ checkEq "addRemap clears all cache entries" ([] : List CacheEntry) remapAdded.cache ]
    ++ missFetchChecks "addRemap scopeA blob" blobPath 3 blobAttr.size
        (resolve remapAdded scopeA blobPath)
    ++ missGenerateChecks "addRemap scopeA metadata" scopeA ["data"]
        (resolve remapAdded scopeA ["data", metadataFileName])
    ++ missFetchChecks "addRemap scopeA other x" otherXPath 9 otherXAttr.size
        (resolve remapAdded scopeA otherXPath)
  { name := "MEM5", cases := cases }

-- MEM6 ------------------------------------------------------------------------------------------

def mem6Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataDirAttr := dirAttr 1 1
  let secretAttr := backingAttr 2 40 10
  let lockedAttr := backingAttr 3 50 11
  let openAttr := backingAttr 4 60 12
  let metaVal : Metadata := { version := 2, entries := [("a", "1")] }
  let secretEntry : Entry :=
    { path := ["data", "secret"], kind := .backing 4, attr := secretAttr }
  let lockedEntry : Entry :=
    { path := ["data", "locked"], kind := .backing 5, attr := lockedAttr,
      openPolicy := .deny .perm }
  let openEntry : Entry :=
    { path := ["data", "open"], kind := .backing 6, attr := openAttr, openPolicy := .allow }
  let base : State :=
    let s0 := putBaseEntry {} { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s1 := putBaseEntry s0 secretEntry
    let s2 := putBaseEntry s1 lockedEntry
    let s3 := putBaseEntry s2 openEntry
    putMetadata s3 scopeA ["data"] metaVal
  let policyState : State :=
    let p1 := putPolicy base ["data", "secret"] (.deny .acces)
    let p2 := putPolicy p1 ["data", "locked"] .allow
    putPolicy p2 ["data", metadataFileName] (.deny .perm)
  let switchedState := putPolicy policyState ["data", "secret"] .allow
  let rule : RemapRule := { source := ["alias"], target := ["data"] }
  let remappedStorageState :=
    putPolicy (addRemap base rule) ["data", "secret"] (.deny .acces)
  let remappedLogicalState :=
    putPolicy (addRemap base rule) ["alias", "secret"] .allow
  let resSecret := resolve policyState scopeA ["data", "secret"]
  let resLocked := resolve policyState scopeA ["data", "locked"]
  let resOpen := resolve policyState scopeA ["data", "open"]
  let resMetaPolicy := resolve policyState scopeA ["data", metadataFileName]
  let resMetaBase := resolve base scopeA ["data", metadataFileName]
  let resSwitched := resolve switchedState scopeA ["data", "secret"]
  let resRemapStorage := resolve remappedStorageState scopeA ["alias", "secret"]
  let resRemapLogical := resolve remappedLogicalState scopeA ["alias", "secret"]
  let secretPath : Path := ["data", "secret"]
  let lockedPath : Path := ["data", "locked"]
  let openPath : Path := ["data", "open"]
  let cases : List CheckCase :=
    [ checkEq "omitted entry openPolicy defaults mode" OpenPolicy.mode
        secretEntry.openPolicy ]
    ++ missFetchChecks "policy secret" secretPath 4 secretAttr.size resSecret
    ++ foundTargetChecks "policy secret" resSecret (fun target =>
      [ checkEq "policy secret openPolicy binds override" (OpenPolicy.deny .acces)
          target.openPolicy
      , checkEq "policy secret kind binds backing id" (NodeKind.backing 4) target.kind
      , checkEq "policy secret attr binds entry attr" secretAttr target.attr
      ])
    ++ [ checkEq "policy secret full resolution"
           (Resolution.found
             { kind := .backing 4, attr := secretAttr, openPolicy := .deny .acces }
             (.fetchBacking secretPath 4 secretAttr.size))
           resSecret
       ]
    ++ missFetchChecks "policy locked" lockedPath 5 lockedAttr.size resLocked
    ++ foundTargetChecks "policy locked" resLocked (fun target =>
      [ checkEq "policy locked openPolicy binds override" OpenPolicy.allow
          target.openPolicy
      , checkEq "policy locked kind binds backing id" (NodeKind.backing 5) target.kind
      , checkEq "policy locked attr binds entry attr" lockedAttr target.attr
      ])
    ++ missFetchChecks "policy open" openPath 6 openAttr.size resOpen
    ++ foundTargetChecks "policy open" resOpen (fun target =>
      [ checkEq "policy open keeps entry allow policy" OpenPolicy.allow target.openPolicy
      , checkEq "policy open kind binds backing id" (NodeKind.backing 6) target.kind
      , checkEq "policy open attr binds entry attr" openAttr target.attr
      ])
    ++ virtualTargetChecks "policy metadata" metaVal.version (Metadata.renderJson metaVal)
        resMetaPolicy (fun content target =>
      [ checkEq "policy metadata openPolicy binds override" (OpenPolicy.deny .perm)
          target.openPolicy
      , checkEq "policy metadata content version binds meta" metaVal.version
          content.version
      , checkBytesEq "policy metadata content data binds rendered"
          (Metadata.renderJson metaVal) content.data
      ])
    ++ missGenerateChecks "policy metadata" scopeA ["data"] resMetaPolicy
    ++ virtualTargetChecks "base metadata" metaVal.version (Metadata.renderJson metaVal)
        resMetaBase (fun content target =>
      [ checkEq "base metadata openPolicy default mode" OpenPolicy.mode target.openPolicy
      , checkEq "base metadata content version binds meta" metaVal.version
          content.version
      ])
    ++ missGenerateChecks "base metadata" scopeA ["data"] resMetaBase
    ++ missFetchChecks "switched secret" secretPath 4 secretAttr.size resSwitched
    ++ foundTargetChecks "switched secret" resSwitched (fun target =>
      [ checkEq "switched secret openPolicy binds later record" OpenPolicy.allow
          target.openPolicy
      , checkEq "switched secret kind binds backing id" (NodeKind.backing 4) target.kind
      , checkEq "switched secret attr binds entry attr" secretAttr target.attr
      ])
    ++ missFetchChecks "remapped storage policy" secretPath 4 secretAttr.size
        resRemapStorage
    ++ foundTargetChecks "remapped storage policy" resRemapStorage (fun target =>
      [ checkEq "remapped storage openPolicy binds storage path record"
          (OpenPolicy.deny .acces) target.openPolicy
      , checkEq "remapped storage kind binds backing id" (NodeKind.backing 4) target.kind
      , checkEq "remapped storage attr binds entry attr" secretAttr target.attr
      ])
    ++ missFetchChecks "remapped logical policy" secretPath 4 secretAttr.size
        resRemapLogical
    ++ foundTargetChecks "remapped logical policy" resRemapLogical (fun target =>
      [ checkEq "remapped logical openPolicy keeps entry default mode" OpenPolicy.mode
          target.openPolicy
      , checkEq "remapped logical kind binds backing id" (NodeKind.backing 4) target.kind
      , checkEq "remapped logical attr binds entry attr" secretAttr target.attr
      ])
  { name := "MEM6", cases := cases }

-- MEM7–MEM11 helpers ---------------------------------------------------------------------------

def memHeader (unique nodeid : UInt64) (uid gid : UInt32) : InHeader :=
  { len := 0, opcode := 0, unique := unique, nodeid := nodeid, uid := uid, gid := gid,
    pid := 1234, totalExtlen := 0, padding := 0 }

def initRequest (unique : UInt64) : Request :=
  { header := memHeader unique 0 0 0,
    body := .init { major := 7, minor := 50, maxReadahead := 0, flags := 0, flags2 := 0 } }

def lookupRequest (unique nodeid : UInt64) (uid gid : UInt32) (name : String) : Request :=
  { header := memHeader unique nodeid uid gid, body := .lookup name.toUTF8 }

def getattrRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .getattr { getattrFlags := 0, dummy := 0, fh := 0 } }

def openRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .open { flags := 0, openFlags := 0 } }

def openFlagsRequest (unique nodeid : UInt64) (flags : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .open { flags := flags, openFlags := 0 } }

def readRequest (unique fh offset : UInt64) (size : UInt32) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.read { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 } }

def releaseRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 } }

def opendirRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .opendir { flags := 0, openFlags := 0 } }

def readdirRequest (unique fh offset : UInt64) (size : UInt32) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.readdir { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0, flags := 0, padding := 0 } }

def releasedirRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .releasedir { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 } }

def accessRequest (unique nodeid : UInt64) (uid gid mask : UInt32) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .access { mask := mask, padding := 0 } }

def statfsRequest (unique : UInt64) (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid, body := .statfs }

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
  let step := Fuse.Session.onMessage (Fuse.Session.init {})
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
  replyBytes : ByteArray
  checks : List CheckCase

def decodedRequestOf (request : Request) : Request :=
  match Fuse.decodeRequest (Fuse.encodeRequest request) with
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
    replyBytes := Fuse.encodeReply expectedRequest.header.unique result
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

def replyStatfs? (result : Except Errno Reply) : Option StatfsOut :=
  match result with
  | .ok (.statfs out) => some out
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

def okStatfsChecks (label : String) (result : Except Errno Reply)
    (f : StatfsOut → List CheckCase) : List CheckCase :=
  match result with
  | .ok (.statfs out) => f out
  | other =>
    [ failCase s!"{label} statfs reply"
        s!"expected ok statfs reply, observed {repr other}" ]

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

def openVirtualChecks (label : String) (expectedVersion : UInt64) (expectedData : ByteArray)
    (outcome : OpenOutcome) : List CheckCase :=
  match outcome with
  | .virtual snapshot =>
    [ checkEq s!"{label} snapshot version binds metadata version" expectedVersion
        snapshot.version
    , checkBytesEq s!"{label} snapshot data binds rendered bytes" expectedData snapshot.data
    , checkEq s!"{label} outcome binds virtual snapshot" (OpenOutcome.virtual snapshot) outcome
    ]
  | other =>
    [ failCase s!"{label} outcome" s!"expected virtual outcome, observed {repr other}" ]

def memFoundChecks (label : String) (result : Fuse.Mem.ResolveResult)
    (f : Node → CacheMissAction → List CheckCase) : List CheckCase :=
  match result with
  | .found node miss => f node miss
  | other =>
    [ failCase s!"{label} resolution" s!"expected found resolution, observed {repr other}" ]

def memPendingChecks (label : String) (result : Fuse.Mem.ResolveResult)
    (f : CacheMissAction → List CheckCase) : List CheckCase :=
  match result with
  | .pending miss => f miss
  | other =>
    [ failCase s!"{label} resolution" s!"expected pending resolution, observed {repr other}" ]

def memMissFetchChecks (label : String) (path : Path) (backingId : Int32)
    (size : UInt64) (miss : CacheMissAction) : List CheckCase :=
  match miss with
  | .fetchBacking observedPath observedBackingId observedSize =>
    [ checkEq s!"{label} miss path binds storage path" path observedPath
    , checkEq s!"{label} miss backingId binds kind id" backingId observedBackingId
    , checkEq s!"{label} miss size binds attr size" size observedSize
    , checkEq s!"{label} miss" (CacheMissAction.fetchBacking path backingId size) miss
    ]
  | other =>
    [ failCase s!"{label} miss"
        s!"expected fetchBacking {repr path} {backingId} {size}, observed {repr other}" ]

def memMissGenerateChecks (label : String) (scope : UserScope) (dir : Path)
    (miss : CacheMissAction) : List CheckCase :=
  match miss with
  | .generateMetadata observedScope observedDir =>
    [ checkEq s!"{label} miss scope binds scope" scope observedScope
    , checkEq s!"{label} miss dir binds metadata parent" dir observedDir
    , checkEq s!"{label} miss" (CacheMissAction.generateMetadata scope dir) miss
    ]
  | other =>
    [ failCase s!"{label} miss"
        s!"expected generateMetadata {repr scope} {repr dir}, observed {repr other}" ]

def nodeBindingChecks (label : String) (state : Fuse.Mem.State) (path : Path)
    (nodeId : NodeId) (expectedNextNodeId : NodeId) : List CheckCase :=
  [ checkEq s!"{label} nodePath binds logical path" (some path)
      (Fuse.Mem.nodePath? state nodeId)
  , checkEq s!"{label} nodeId binds logical path" (some nodeId)
      (Fuse.Mem.nodeId? state path)
  , checkEq s!"{label} nextNodeId preserved" expectedNextNodeId state.nextNodeId
  ]

-- MEM7 ------------------------------------------------------------------------------------------

def mem7Group : CheckGroup :=
  let scope : UserScope := { uid := 1000, gid := 2000 }
  let storeDirAttr := dirAttr 10 1
  let backingId : Int32 := 7
  let fileAttr : NodeAttr := { backingAttr 11 500 3000 with mtimeNsec := 5 }
  let storagePath : Path := ["store", "file"]
  let logicalPath : Path := ["logical", "file"]
  let stateBase : Fuse.Mem.State :=
    let s1 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["store"], kind := .directory, attr := storeDirAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := storagePath, kind := .backing backingId, attr := fileAttr }
    Fuse.Mem.putRemap s2 { source := ["logical"], target := ["store"] }
  let shadowAttr : NodeAttr := backingAttr 12 750 4000
  let shadowEntry : Entry :=
    { path := storagePath, kind := .backing 9, attr := shadowAttr }
  let stateShadow := Fuse.Mem.putShadowEntry stateBase shadowEntry
  let stateMeta : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["store"], kind := .directory, attr := storeDirAttr }
  let metadata : Metadata := { version := 4, entries := [("alpha", "first")] }
  let (stateResolved, resultFirst) := Fuse.Mem.resolveNode stateBase scope logicalPath
  let (stateResolved2, resultSecond) := Fuse.Mem.resolveNode stateResolved scope logicalPath
  let (stateShadowResolved, resultShadow) :=
    Fuse.Mem.resolveNode stateShadow scope logicalPath
  let missingResolve := Fuse.Mem.resolveNode stateBase scope ["logical", "missing"]
  let nonNormalResolve := Fuse.Mem.resolveNode stateBase scope ["store", "..", "file"]
  let (stateMetaPending, resultMetaPending) :=
    Fuse.Mem.resolveNode stateMeta scope ["store", ".metadata.json"]
  let metaState := Fuse.Mem.putMetadata stateMeta scope ["store"] metadata
  let (metaResolved, resultMetaFound) :=
    Fuse.Mem.resolveNode metaState scope ["store", ".metadata.json"]
  let newBaseAttr : NodeAttr := { backingAttr 14 600 3500 with mtimeNsec := 2 }
  let afterPolicy := Fuse.Mem.putPolicy stateResolved storagePath .allow
  let afterCache := Fuse.Mem.markCached stateResolved scope storagePath 0
  let afterMetadata := Fuse.Mem.putMetadata stateResolved scope ["store"] metadata
  let afterInvalidate := Fuse.Mem.invalidate stateResolved scope storagePath
  let afterInvalidateScope := Fuse.Mem.invalidateScope stateResolved scope
  let afterBase := Fuse.Mem.putBaseEntry stateResolved
    { path := storagePath, kind := .backing backingId, attr := newBaseAttr }
  let shadowReplacementAttr : NodeAttr := { backingAttr 15 650 5000 with mtimeNsec := 1 }
  let shadowReplacementKind : NodeKind := .backing 13
  let afterShadow := Fuse.Mem.putShadowEntry stateResolved
    { path := storagePath, kind := shadowReplacementKind, attr := shadowReplacementAttr }
  let (_, afterShadowResolved) := Fuse.Mem.resolveNode afterShadow scope logicalPath
  let cases : List CheckCase :=
    [ checkEq "empty root nodeId binds 1" (some (1 : NodeId)) (Fuse.Mem.nodeId? Fuse.Mem.empty [])
    , checkEq "empty root nodePath binds root path" (some ([] : Path))
        (Fuse.Mem.nodePath? Fuse.Mem.empty 1)
    , checkEq "empty nextNodeId starts at 2" (2 : NodeId) Fuse.Mem.empty.nextNodeId
    ]
    ++ memFoundChecks "first logical resolution" resultFirst (fun node miss =>
      [ checkEq "first node id allocates logical path id" (2 : NodeId) node.id
      , checkEq "first node kind binds backing id" (NodeKind.backing backingId) node.kind
      , checkEq "first node attr binds entry attr" fileAttr node.attr
      , checkEq "first node attr ino binds entry" fileAttr.ino node.attr.ino
      , checkEq "first node attr size binds entry" fileAttr.size node.attr.size
      , checkEq "first node attr mode binds entry" fileAttr.mode node.attr.mode
      , checkEq "first node attr nlink binds entry" fileAttr.nlink node.attr.nlink
      , checkEq "first node attr uid binds entry" fileAttr.uid node.attr.uid
      , checkEq "first node attr gid binds entry" fileAttr.gid node.attr.gid
      , checkEq "first node attr mtime binds entry" fileAttr.mtime node.attr.mtime
      , checkEq "first node attr mtimeNsec binds entry" fileAttr.mtimeNsec node.attr.mtimeNsec
      , checkEq "first node openPolicy default" OpenPolicy.mode node.openPolicy
      ] ++ memMissFetchChecks "first logical resolution" storagePath backingId fileAttr.size miss)
    ++ [ checkEq "first resolution nextNodeId binds allocation" (3 : NodeId)
           stateResolved.nextNodeId
       , checkEq "first resolution nodePath binds logical path" (some logicalPath)
           (Fuse.Mem.nodePath? stateResolved 2)
       , checkEq "first resolution nodeId binds logical path" (some (2 : NodeId))
           (Fuse.Mem.nodeId? stateResolved logicalPath)
       , checkEq "first resolution storage path not bound" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateResolved storagePath)
       , checkEq "first resolution root binding preserved" (some ([] : Path))
           (Fuse.Mem.nodePath? stateResolved 1)
       ]
    ++ memFoundChecks "second logical resolution" resultSecond (fun node _ =>
      [ checkEq "second resolution reuses logical node id" (2 : NodeId) node.id
      ])
    ++ [ checkEq "second resolution state unchanged" stateResolved stateResolved2
       , checkEq "second resolution nextNodeId remains 3" (3 : NodeId)
           stateResolved2.nextNodeId
       , checkEq "second resolution nodes unchanged" stateResolved.nodes stateResolved2.nodes
       , checkEq "second resolution result unchanged" resultFirst resultSecond
       ]
    ++ memFoundChecks "shadow resolution" resultShadow (fun node miss =>
      [ checkEq "shadow node id stable across shadow" (2 : NodeId) node.id
      , checkEq "shadow node kind binds shadow backing id" (NodeKind.backing 9) node.kind
      , checkEq "shadow node attr binds shadow attr" shadowAttr node.attr
      , checkEq "shadow node attr ino binds shadow attr" shadowAttr.ino node.attr.ino
      , checkEq "shadow node attr size binds shadow attr" shadowAttr.size node.attr.size
      , checkEq "shadow node attr mode binds shadow attr" shadowAttr.mode node.attr.mode
      , checkEq "shadow node attr nlink binds shadow attr" shadowAttr.nlink node.attr.nlink
      , checkEq "shadow node attr uid binds shadow attr" shadowAttr.uid node.attr.uid
      , checkEq "shadow node attr gid binds shadow attr" shadowAttr.gid node.attr.gid
      , checkEq "shadow node attr mtime binds shadow attr" shadowAttr.mtime node.attr.mtime
      , checkEq "shadow node attr mtimeNsec binds shadow attr" shadowAttr.mtimeNsec
          node.attr.mtimeNsec
      ] ++ memMissFetchChecks "shadow resolution" storagePath 9 shadowAttr.size miss)
    ++ [ checkEq "shadow resolution nextNodeId allocates once" (3 : NodeId)
           stateShadowResolved.nextNodeId
       , checkEq "shadow resolution binds logical node id" (some (2 : NodeId))
           (Fuse.Mem.nodeId? stateShadowResolved logicalPath)
       ]
    ++ [ checkEq "missing logical path notFound" Fuse.Mem.ResolveResult.notFound
           missingResolve.2
       , checkEq "missing logical path state unchanged" stateBase missingResolve.1
       , checkEq "missing logical path leaves nextNodeId" (2 : NodeId)
           missingResolve.1.nextNodeId
       , checkEq "missing logical path leaves nodes" stateBase.nodes missingResolve.1.nodes
       , checkEq "non-normal path notFound" Fuse.Mem.ResolveResult.notFound
           nonNormalResolve.2
       , checkEq "non-normal path state unchanged" stateBase nonNormalResolve.1
       , checkEq "non-normal path leaves nextNodeId" (2 : NodeId)
           nonNormalResolve.1.nextNodeId
       ]
    ++ [ checkEq "pending metadata state unchanged" stateMeta stateMetaPending
       , checkEq "pending metadata leaves nextNodeId" (2 : NodeId) stateMeta.nextNodeId
       , checkEq "pending metadata leaves nodeId unbound" (none : Option NodeId)
           (Fuse.Mem.nodeId? stateMeta ["store", ".metadata.json"])
       ]
    ++ memPendingChecks "pending metadata" resultMetaPending (fun miss =>
      memMissGenerateChecks "pending metadata" scope ["store"] miss)
    ++ memFoundChecks "metadata resolution" resultMetaFound (fun node miss =>
      [ checkEq "metadata node id allocates logical path id" (2 : NodeId) node.id
      ]
      ++ (match node.kind with
        | .virtual content =>
          [ checkEq "metadata content version binds metadata version" metadata.version
              content.version
          , checkBytesEq "metadata content data binds rendered bytes"
              (Metadata.renderJson metadata) content.data
          , checkEq "metadata content size binds rendered length"
              (UInt64.ofNat (Metadata.renderJson metadata).size) content.size
          , checkEq "metadata kind binds virtual content" (NodeKind.virtual content) node.kind
          , checkEq "metadata attr size binds content size" content.size node.attr.size
          , checkEq "metadata attr mode binds synthetic mode" (0x124 : UInt32) node.attr.mode
          , checkEq "metadata attr ino binds synthetic ino" (0 : UInt64) node.attr.ino
          , checkEq "metadata attr nlink binds synthetic nlink" (1 : UInt32) node.attr.nlink
          , checkEq "metadata attr uid binds scope uid" scope.uid node.attr.uid
          , checkEq "metadata attr gid binds scope gid" scope.gid node.attr.gid
          , checkEq "metadata attr mtime binds metadata version" metadata.version
              node.attr.mtime
          , checkEq "metadata attr mtimeNsec binds zero" (0 : UInt32) node.attr.mtimeNsec
          ]
        | other =>
          [ failCase "metadata node kind" s!"expected virtual, observed {repr other}" ])
      ++ memMissGenerateChecks "metadata resolution" scope ["store"] miss)
    ++ [ checkEq "metadata resolved nodePath binds logical" (some (["store", ".metadata.json"] : Path))
           (Fuse.Mem.nodePath? metaResolved 2)
       , checkEq "metadata resolved nodeId binds logical" (some (2 : NodeId))
           (Fuse.Mem.nodeId? metaResolved ["store", ".metadata.json"])
       ]
    ++ nodeBindingChecks "putPolicy preserves binding" afterPolicy logicalPath 2 3
    ++ nodeBindingChecks "markCached preserves binding" afterCache logicalPath 2 3
    ++ nodeBindingChecks "putMetadata preserves binding" afterMetadata logicalPath 2 3
    ++ nodeBindingChecks "invalidate preserves binding" afterInvalidate logicalPath 2 3
    ++ nodeBindingChecks "invalidateScope preserves binding" afterInvalidateScope logicalPath 2 3
    ++ nodeBindingChecks "putBaseEntry preserves binding" afterBase logicalPath 2 3
    ++ nodeBindingChecks "putShadowEntry preserves binding" afterShadow logicalPath 2 3
    ++ memFoundChecks "putShadowEntry logical resolution" afterShadowResolved (fun node _ =>
      [ checkEq "putShadowEntry resolution keeps logical node id" (2 : NodeId) node.id
      , checkEq "putShadowEntry resolution kind binds shadow" shadowReplacementKind node.kind
      , checkEq "putShadowEntry resolution attr binds shadow" shadowReplacementAttr node.attr
      ])
  { name := "MEM7", cases := cases }

-- MEM8 ------------------------------------------------------------------------------------------

def mem8Group : CheckGroup :=
  let scope : UserScope := { uid := 1000, gid := 2000 }
  let credOwner : Credential := { uid := 1000, gid := 9999, pid := 1 }
  let credGroup : Credential := { uid := 9999, gid := 2000, pid := 2 }
  let credOwnerGroup : Credential := { uid := 1000, gid := 2000, pid := 3 }
  let credOther : Credential := { uid := 9999, gid := 8888, pid := 4 }
  let dataDirAttr := dirAttr 1 1
  let ownerAttr : NodeAttr := { backingAttr 21 40 10 with mode := 0x100 }
  let groupAttr : NodeAttr := { backingAttr 22 50 11 with mode := 0x20 }
  let replacedAttr : NodeAttr := { backingAttr 21 40 12 with mode := 0x4 }
  let ownerPath : Path := ["data", "owner-only"]
  let groupPath : Path := ["data", "group-read"]
  let state0 : Fuse.Mem.State :=
    let s1 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ownerPath, kind := .backing 4, attr := ownerAttr, openPolicy := .mode }
    Fuse.Mem.putBaseEntry s2
      { path := groupPath, kind := .backing 5, attr := groupAttr, openPolicy := .mode }
  let replacedEntry : Entry :=
    { path := ownerPath, kind := .backing 4, attr := replacedAttr }
  let mA : Metadata := { version := 1, entries := [("k", "v1")] }
  let mB : Metadata := { version := 2, entries := [("k", "v2")] }
  let stateMeta := Fuse.Mem.putMetadata state0 scope ["data"] mA
  let stateResolved := (Fuse.Mem.resolveNode state0 scope ownerPath).1
  let openOwner := Fuse.Mem.openPath state0 scope credOwner ownerPath
  let openOwnerGroup := Fuse.Mem.openPath state0 scope credOwnerGroup groupPath
  let openGroup := Fuse.Mem.openPath state0 scope credGroup groupPath
  let openOtherOwner := Fuse.Mem.openPath state0 scope credOther ownerPath
  let openOtherGroup := Fuse.Mem.openPath state0 scope credOther groupPath
  let allowState := Fuse.Mem.putPolicy state0 ownerPath .allow
  let openAllow := Fuse.Mem.openPath allowState scope credOther ownerPath
  let denyState := Fuse.Mem.putPolicy state0 ownerPath (.deny .perm)
  let openDeny := Fuse.Mem.openPath denyState scope credOwner ownerPath
  let replacedState := Fuse.Mem.putBaseEntry state0 replacedEntry
  let openReplaced := Fuse.Mem.openPath replacedState scope credOther ownerPath
  let openMissing := Fuse.Mem.openPath state0 scope credOwner ["data", "missing"]
  let openNoMeta := Fuse.Mem.openPath state0 scope credOwner ["data", ".metadata.json"]
  let open1 := Fuse.Mem.openPath stateMeta scope credOwner ["data", ".metadata.json"]
  let stateUpdated := Fuse.Mem.putMetadata open1.state scope ["data"] mB
  let updatedHandle1 := stateUpdated.handles.findHandle? 1
  let open2 := Fuse.Mem.openPath stateUpdated scope credOwner ["data", ".metadata.json"]
  let reqOther : Request :=
    { header :=
        { len := 0, opcode := 0, unique := 1, nodeid := 2, uid := 9999, gid := 8888,
          pid := 1, totalExtlen := 0, padding := 0 },
      body := .open { flags := 0, openFlags := 0 } }
  let reqOwner : Request :=
    { reqOther with header := { reqOther.header with uid := 1000, gid := 9999 } }
  let (memAfterOther, resultOther) := Fuse.Mem.handleRequest stateResolved reqOther
  let (memAfterOwner, resultOwner) := Fuse.Mem.handleRequest stateResolved reqOwner
  let expectedOwnerHandle : Handle :=
    { fh := 1, nodeId := 2, payload := .passthrough 4 }
  let expectedGroupHandle : Handle :=
    { fh := 1, nodeId := 2, payload := .passthrough 5 }
  let expectedHandle1 : Handle :=
    { fh := 1, nodeId := 2, payload := .virtual { version := 1, data := Metadata.renderJson mA } }
  let expectedHandle2 : Handle :=
    { fh := 2, nodeId := 2, payload := .virtual { version := 2, data := Metadata.renderJson mB } }
  let cases : List CheckCase :=
    [ checkEq "owner-only outcome binds passthrough backing id" (.passthrough 4) openOwner.outcome
    , checkEq "owner-only fh binds first handle value" (some (1 : UInt64)) openOwner.fh
    ] ++ memMissFetchChecks "owner-only" ownerPath 4 ownerAttr.size openOwner.miss ++
    [ checkEq "owner-only logical node id binds 2" (some (2 : NodeId))
        (Fuse.Mem.nodeId? openOwner.state ownerPath)
    , checkEq "owner-only handle table contains exact handle"
        [expectedOwnerHandle] openOwner.state.handles.handles
    , checkEq "owner-only handle count binds one" 1 openOwner.state.handles.handles.length
    , checkEq "owner-only handle lookup binds handle" (some expectedOwnerHandle)
        (openOwner.state.handles.findHandle? 1)
    , checkEq "owner-only handle nodeId binds logical node id" (2 : NodeId)
        expectedOwnerHandle.nodeId
    , checkEq "owner-only handle nextFh binds 2" (2 : UInt64) openOwner.state.handles.nextFh
    , checkEq "owner-group denied acces" (.denied .acces) openOwnerGroup.outcome
    , checkEq "owner-group fh none" (none : Option UInt64) openOwnerGroup.fh
    , checkEq "owner-group handles unchanged" state0.handles openOwnerGroup.state.handles
    , checkEq "owner-group nextFh unchanged" (1 : UInt64) openOwnerGroup.state.handles.nextFh
    , checkEq "group-read outcome binds passthrough backing id" (.passthrough 5) openGroup.outcome
    , checkEq "group-read fh binds first handle value" (some (1 : UInt64)) openGroup.fh
    ] ++ memMissFetchChecks "group-read" groupPath 5 groupAttr.size openGroup.miss ++
    [ checkEq "group-read logical node id binds 2" (some (2 : NodeId))
        (Fuse.Mem.nodeId? openGroup.state groupPath)
    , checkEq "group-read handle lookup binds handle" (some expectedGroupHandle)
        (openGroup.state.handles.findHandle? 1)
    , checkEq "group-read handle table contains exact handle"
        [expectedGroupHandle] openGroup.state.handles.handles
    , checkEq "group-read handle nextFh binds 2" (2 : UInt64) openGroup.state.handles.nextFh
    , checkEq "other owner-only denied acces" (.denied .acces) openOtherOwner.outcome
    , checkEq "other owner-only fh none" (none : Option UInt64) openOtherOwner.fh
    , checkEq "other owner-only handles unchanged" state0.handles openOtherOwner.state.handles
    , checkEq "other group-read denied acces" (.denied .acces) openOtherGroup.outcome
    , checkEq "other group-read fh none" (none : Option UInt64) openOtherGroup.fh
    , checkEq "other group-read handles unchanged" state0.handles openOtherGroup.state.handles
    , checkEq "allow policy outcome binds passthrough backing id" (.passthrough 4)
        openAllow.outcome
    , checkEq "allow policy fh binds first handle value" (some (1 : UInt64)) openAllow.fh
    ] ++ memMissFetchChecks "allow policy" ownerPath 4 ownerAttr.size openAllow.miss ++
    [ checkEq "allow policy handle table contains exact handle"
        [expectedOwnerHandle] openAllow.state.handles.handles
    , checkEq "allow policy nextFh binds 2" (2 : UInt64) openAllow.state.handles.nextFh
    , checkEq "deny policy outcome binds perm" (.denied .perm) openDeny.outcome
    , checkEq "deny policy fh none" (none : Option UInt64) openDeny.fh
    , checkEq "deny policy handles unchanged" denyState.handles openDeny.state.handles
    , checkEq "replaced entry outcome binds passthrough backing id" (.passthrough 4)
        openReplaced.outcome
    , checkEq "replaced entry fh binds first handle value" (some (1 : UInt64))
        openReplaced.fh
    ] ++ memMissFetchChecks "replaced entry" ownerPath 4 replacedAttr.size openReplaced.miss ++
    [ checkEq "missing path outcome noent" (.denied .noent) openMissing.outcome
    , checkEq "missing path miss none" CacheMissAction.none openMissing.miss
    , checkEq "missing path fh none" (none : Option UInt64) openMissing.fh
    , checkEq "missing path state unchanged" state0 openMissing.state
    , checkEq "pending metadata outcome noent" (.denied .noent) openNoMeta.outcome
    , checkEq "pending metadata miss binds scope and dir" (.generateMetadata scope ["data"])
        openNoMeta.miss
    , checkEq "pending metadata fh none" (none : Option UInt64) openNoMeta.fh
    , checkEq "pending metadata state unchanged" state0 openNoMeta.state
    , checkEq "metadata open1 fh binds first handle value" (some (1 : UInt64)) open1.fh
    ] ++ memMissGenerateChecks "metadata open1" scope ["data"] open1.miss
      ++ openVirtualChecks "metadata open1" mA.version (Metadata.renderJson mA) open1.outcome
      ++ [ checkEq "metadata open1 handle table contains pinned handle"
             [expectedHandle1] open1.state.handles.handles
         , checkEq "metadata open1 handle nodeId binds logical id" (some (2 : NodeId))
             (Fuse.Mem.nodeId? open1.state ["data", ".metadata.json"])
         , checkEq "metadata open1 nextFh binds 2" (2 : UInt64) open1.state.handles.nextFh
         , checkEq "metadata update leaves existing handle pinned" (some expectedHandle1)
             updatedHandle1
         , checkEq "metadata open2 fh binds second handle value" (some (2 : UInt64)) open2.fh
         ] ++ memMissGenerateChecks "metadata open2" scope ["data"] open2.miss
           ++ openVirtualChecks "metadata open2" mB.version (Metadata.renderJson mB)
             open2.outcome
           ++ [ checkEq "metadata open2 nextFh binds 3" (3 : UInt64)
                  open2.state.handles.nextFh
              , checkEq "metadata open2 handle count binds two" 2
                  open2.state.handles.handles.length
              , checkEq "metadata open2 handle 1 pins original snapshot" (some expectedHandle1)
                  (open2.state.handles.findHandle? 1)
              , checkEq "metadata open2 handle 2 pins updated snapshot" (some expectedHandle2)
                  (open2.state.handles.findHandle? 2)
              , checkEq "metadata open2 handles carry distinct fh" true
                  (open2.state.handles.handles.length == 2 &&
                    (open2.state.handles.findHandle? 1).isSome &&
                    (open2.state.handles.findHandle? 2).isSome)
              ] ++ errorReplyChecks "handleRequest other credential" .acces resultOther
                ++ [ checkEq "handleRequest other handles unchanged" stateResolved.handles
                       memAfterOther.handles ]
                ++ okOpenChecks "handleRequest owner credential" resultOwner (fun openOut =>
                     [ checkEq "handleRequest owner fh binds" (1 : UInt64) openOut.fh
                     , checkEq "handleRequest owner openFlags binds zero" (0 : UInt32)
                         openOut.openFlags
                     , checkEq "handleRequest owner backingId binds" (4 : Int32)
                         openOut.backingId
                     ])
                ++ [ checkEq "handleRequest owner state handle binds"
                       (some expectedOwnerHandle) (memAfterOwner.handles.findHandle? 1)
                   , checkEq "handleRequest owner nextFh binds 2" (2 : UInt64)
                       memAfterOwner.handles.nextFh
                   ]
  { name := "MEM8", cases := cases }

-- MEM9 ------------------------------------------------------------------------------------------

def mem9Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let dataDirAttr := dirAttr 5 1
  let dataEntry : Entry := { path := ["data"], kind := .directory, attr := dataDirAttr }
  let mA1 : Metadata := { version := 4, entries := [("alpha", "first")] }
  let mA2 : Metadata := { version := 5, entries := [("beta", "second")] }
  let mB : Metadata := { version := 6, entries := [("alpha", "other")] }
  let renderedA1 := Metadata.renderJson mA1
  let renderedA2 := Metadata.renderJson mA2
  let renderedB := Metadata.renderJson mB
  let expectedEmpty : ByteArray := ByteArray.mk #[]
  let stateA := Fuse.Mem.putMetadata
    (Fuse.Mem.putBaseEntry Fuse.Mem.empty dataEntry) scopeA ["data"] mA1
  let stateAB := Fuse.Mem.putMetadata stateA scopeB ["data"] mB
  let stateNoMeta := Fuse.Mem.putBaseEntry Fuse.Mem.empty dataEntry
  let initRun := driveInit (initRequest 1)
  let sess0 := initRun.session
  let req2 := lookupRequest 2 1 1000 2000 "data"
  let run2 := driveRequest sess0 stateA req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode 1000 2000 ".metadata.json"
  let run3 := driveRequest run2.session run2.mem req3
  let metaNode := entryNodeIdOf run3.result
  let metaEntryAttrOpt : Option Attr := (replyEntry? run3.result).map (fun e => e.attr)
  let req4 := getattrRequest 4 metaNode 1000 2000
  let run4 := driveRequest run3.session run3.mem req4
  let req5 := openRequest 5 metaNode 1000 2000
  let run5 := driveRequest run4.session run4.mem req5
  let fh1 := openFhOf run5.result
  let req6 := readRequest 6 fh1 0 1000 1000 2000
  let run6 := driveRequest run5.session run5.mem req6
  let req7 := readRequest 7 fh1 2 4 1000 2000
  let run7 := driveRequest run6.session run6.mem req7
  let req8 := readRequest 8 fh1 1000 16 1000 2000
  let run8 := driveRequest run7.session run7.mem req8
  let req9 := readRequest 9 fh1 0 0 1000 2000
  let run9 := driveRequest run8.session run8.mem req9
  let memUpdated := Fuse.Mem.putMetadata run9.mem scopeA ["data"] mA2
  let req10 := readRequest 10 fh1 0 1000 1000 2000
  let run10 := driveRequest run9.session memUpdated req10
  let req11 := lookupRequest 11 dataNode 1000 2000 ".metadata.json"
  let run11 := driveRequest run10.session run10.mem req11
  let metaNode2 := entryNodeIdOf run11.result
  let req12 := openRequest 12 metaNode2 1000 2000
  let run12 := driveRequest run11.session run11.mem req12
  let fh2 := openFhOf run12.result
  let req13 := readRequest 13 fh2 0 1000 1000 2000
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := getattrRequest 14 metaNode2 1000 2000
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := releaseRequest 15 fh1 1000 2000
  let run15 := driveRequest run14.session run14.mem req15
  let req16 := releaseRequest 16 fh1 1000 2000
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := releaseRequest 17 99 1000 2000
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := readRequest 18 fh1 0 1000 1000 2000
  let run18 := driveRequest run17.session run17.mem req18
  let fh2ReadReq := readRequest 19 fh2 0 1000 1000 2000
  let (_, fh2ReadResult) := Fuse.Mem.handleRequest run18.mem fh2ReadReq
  let initAB := driveInit (initRequest 1)
  let abReq1 := lookupRequest 2 1 1001 2001 "data"
  let abRun1 := driveRequest initAB.session stateAB abReq1
  let abDataNode := entryNodeIdOf abRun1.result
  let abReq2 := lookupRequest 3 abDataNode 1001 2001 ".metadata.json"
  let abRun2 := driveRequest abRun1.session abRun1.mem abReq2
  let abMetaNode := entryNodeIdOf abRun2.result
  let abReq3 := openRequest 4 abMetaNode 1001 2001
  let abRun3 := driveRequest abRun2.session abRun2.mem abReq3
  let abFh := openFhOf abRun3.result
  let abReq4 := readRequest 5 abFh 0 1000 1001 2001
  let abRun4 := driveRequest abRun3.session abRun3.mem abReq4
  let initNM := driveInit (initRequest 1)
  let nmReq1 := lookupRequest 2 1 1000 2000 "data"
  let nmRun1 := driveRequest initNM.session stateNoMeta nmReq1
  let nmDataNode := entryNodeIdOf nmRun1.result
  let nmReq2 := lookupRequest 3 nmDataNode 1000 2000 ".metadata.json"
  let nmRun2 := driveRequest nmRun1.session nmRun1.mem nmReq2
  let checks2 := run2.checks
    ++ okEntryChecks "lookup data" run2.result (fun entry =>
      [ checkEq "lookup data nodeid binds returned id" (2 : UInt64) entry.nodeid
      , checkEq "lookup data attr ino binds node id" (2 : UInt64) entry.attr.ino
      , checkEq "lookup data attr mode binds directory bits" (0x41ed : UInt32) entry.attr.mode
      , checkEq "lookup data attr nlink binds directory nlink" (2 : UInt32) entry.attr.nlink
      , checkEq "lookup data entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup data attrValid zero" (0 : UInt64) entry.attrValid
      , checkEq "lookup data logical node binds id 2" (some (2 : NodeId))
          (Fuse.Mem.nodeId? run2.mem ["data"])
      ])
    ++ outHeaderChecks "lookup data" 2 (Fuse.outHeaderSize + Fuse.entryOutSize) run2.result
  let checks3 := run3.checks
    ++ okEntryChecks "lookup metadata" run3.result (fun entry =>
      [ checkEq "lookup metadata nodeid binds logical id" (3 : UInt64) entry.nodeid
      , checkEq "lookup metadata attr ino binds node id" (3 : UInt64) entry.attr.ino
      , checkEq "lookup metadata attr size binds rendered length"
          (UInt64.ofNat renderedA1.size) entry.attr.size
      , checkEq "lookup metadata attr mode binds regular file bits" (0x8124 : UInt32)
          entry.attr.mode
      , checkEq "lookup metadata attr uid binds scope" scopeA.uid entry.attr.uid
      , checkEq "lookup metadata attr gid binds scope" scopeA.gid entry.attr.gid
      , checkEq "lookup metadata attr mtime binds version" mA1.version entry.attr.mtime
      , checkEq "lookup metadata attr mtimensec binds zero" (0 : UInt32)
          entry.attr.mtimensec
      , checkEq "lookup metadata attr nlink binds file nlink" (1 : UInt32) entry.attr.nlink
      , checkEq "lookup metadata attr blocks binds zero" (0 : UInt64) entry.attr.blocks
      , checkEq "lookup metadata attr blksize binds 4096" (4096 : UInt32) entry.attr.blksize
      , checkEq "lookup metadata logical node binds id 3" (some (3 : NodeId))
          (Fuse.Mem.nodeId? run3.mem ["data", ".metadata.json"])
      ])
    ++ outHeaderChecks "lookup metadata" 3 (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
  let checks4 := run4.checks
    ++ okAttrChecks "getattr metadata" run4.result (fun out =>
      [ checkEq "getattr metadata attrValid zero" (0 : UInt64) out.attrValid
      , checkEq "getattr metadata attrValidNsec zero" (0 : UInt32) out.attrValidNsec
      , checkEq "getattr metadata dummy zero" (0 : UInt32) out.dummy
      , checkEq "getattr metadata attr ino binds logical id" (3 : UInt64) out.attr.ino
      , checkEq "getattr metadata attr size binds rendered length"
          (UInt64.ofNat renderedA1.size) out.attr.size
      , checkEq "getattr metadata attr mode binds regular file bits" (0x8124 : UInt32)
          out.attr.mode
      , checkEq "getattr metadata attr uid binds scope" scopeA.uid out.attr.uid
      , checkEq "getattr metadata attr gid binds scope" scopeA.gid out.attr.gid
      , checkEq "getattr metadata attr mtime binds version" mA1.version out.attr.mtime
      , checkEq "getattr metadata attr mtimensec binds zero" (0 : UInt32) out.attr.mtimensec
      ]
      ++ (match metaEntryAttrOpt with
        | some expectedAttr =>
          [ checkEq "getattr metadata attr binds lookup attr" expectedAttr out.attr ]
        | none =>
          [ failCase "getattr metadata attr" "lookup reply missing entry attr" ]))
    ++ outHeaderChecks "getattr metadata" 4 (Fuse.outHeaderSize + Fuse.attrOutSize) run4.result
  let checks5 := run5.checks
    ++ okOpenChecks "open metadata" run5.result (fun openOut =>
      [ checkEq "open metadata fh binds first handle" (1 : UInt64) openOut.fh
      , checkEq "open metadata openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "open metadata backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open metadata" 5 (Fuse.outHeaderSize + Fuse.openOutSize) run5.result
    ++ [ checkEq "open metadata fh variable binds reply" (1 : UInt64) fh1
       , checkEq "open metadata handle pins snapshot mA1"
           (some { fh := 1, nodeId := metaNode, payload := .virtual { version := mA1.version, data := renderedA1 } })
           (run5.mem.handles.findHandle? 1)
       , checkEq "open metadata nextFh binds 2" (2 : UInt64) run5.mem.handles.nextFh
       ]
  let checks6 := run6.checks
    ++ okDataChecks "read metadata offset 0" run6.result (fun bytes =>
      [ checkBytesEq "read metadata bytes bind rendered mA1" renderedA1 bytes ])
    ++ outHeaderChecks "read metadata offset 0" 6
        (Fuse.outHeaderSize + renderedA1.size) run6.result
  let extractedA1 := renderedA1.extract 2 6
  let checks7 := run7.checks
    ++ okDataChecks "read metadata offset 2" run7.result (fun bytes =>
      [ checkBytesEq "read metadata extracted bytes bind rendered bytes 2..6" extractedA1 bytes
      , checkEq "read metadata extracted length binds 4" 4 bytes.size
      ])
    ++ outHeaderChecks "read metadata offset 2" 7
        (Fuse.outHeaderSize + extractedA1.size) run7.result
  let checks8 := run8.checks
    ++ okDataChecks "read metadata past EOF" run8.result (fun bytes =>
      [ checkBytesEq "read metadata past EOF empty" expectedEmpty bytes ])
    ++ outHeaderChecks "read metadata past EOF" 8 Fuse.outHeaderSize run8.result
  let checks9 := run9.checks
    ++ okDataChecks "read metadata zero length" run9.result (fun bytes =>
      [ checkBytesEq "read metadata zero length empty" expectedEmpty bytes ])
    ++ outHeaderChecks "read metadata zero length" 9 Fuse.outHeaderSize run9.result
  let checks10 := run10.checks
    ++ okDataChecks "read pinned metadata after update" run10.result (fun bytes =>
      [ checkBytesEq "read pinned metadata binds original rendered mA1" renderedA1 bytes ])
    ++ outHeaderChecks "read pinned metadata after update" 10
        (Fuse.outHeaderSize + renderedA1.size) run10.result
  let checks11 := run11.checks
    ++ okEntryChecks "lookup updated metadata" run11.result (fun entry =>
      [ checkEq "lookup updated metadata nodeid stable" (3 : UInt64) entry.nodeid
      , checkEq "lookup updated metadata attr size binds rendered mA2"
          (UInt64.ofNat renderedA2.size) entry.attr.size
      , checkEq "lookup updated metadata attr mtime binds mA2 version" mA2.version
          entry.attr.mtime
      ])
    ++ outHeaderChecks "lookup updated metadata" 11
        (Fuse.outHeaderSize + Fuse.entryOutSize) run11.result
    ++ [ checkEq "lookup updated metadata nodeid variable stable" (3 : UInt64) metaNode2 ]
  let checks12 := run12.checks
    ++ okOpenChecks "open updated metadata" run12.result (fun openOut =>
      [ checkEq "open updated metadata fh binds second handle" (2 : UInt64) openOut.fh
      , checkEq "open updated metadata openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "open updated metadata backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open updated metadata" 12
        (Fuse.outHeaderSize + Fuse.openOutSize) run12.result
    ++ [ checkEq "open updated metadata fh variable binds reply" (2 : UInt64) fh2 ]
  let checks13 := run13.checks
    ++ okDataChecks "read updated metadata" run13.result (fun bytes =>
      [ checkBytesEq "read updated metadata binds rendered mA2" renderedA2 bytes ])
    ++ outHeaderChecks "read updated metadata" 13
        (Fuse.outHeaderSize + renderedA2.size) run13.result
  let checks14 := run14.checks
    ++ okAttrChecks "getattr updated metadata" run14.result (fun out =>
      [ checkEq "getattr updated metadata attr ino stays 3" (3 : UInt64) out.attr.ino
      , checkEq "getattr updated metadata attr size binds rendered mA2"
          (UInt64.ofNat renderedA2.size) out.attr.size
      , checkEq "getattr updated metadata attr mtime binds mA2 version" mA2.version
          out.attr.mtime
      ])
    ++ outHeaderChecks "getattr updated metadata" 14
        (Fuse.outHeaderSize + Fuse.attrOutSize) run14.result
    ++ [ checkEq "getattr updated metadata handle 1 pins mA1"
           (some { fh := 1, nodeId := metaNode, payload := .virtual { version := mA1.version, data := renderedA1 } })
           (run14.mem.handles.findHandle? 1)
       , checkEq "getattr updated metadata handle 2 pins mA2"
           (some { fh := 2, nodeId := metaNode, payload := .virtual { version := mA2.version, data := renderedA2 } })
           (run14.mem.handles.findHandle? 2)
       , checkEq "getattr updated metadata holds two distinct handles" 2
           run14.mem.handles.handles.length
       ]
  let checks15 := run15.checks
    ++ okEmptyChecks "release fh 1" run15.result
    ++ outHeaderChecks "release fh 1" 15 Fuse.outHeaderSize run15.result
    ++ [ checkEq "release fh 1 removes handle" (none : Option Handle)
           (run15.mem.handles.findHandle? 1)
       , checkEq "release fh 1 keeps handle 2"
           (some { fh := 2, nodeId := metaNode, payload := .virtual { version := mA2.version, data := renderedA2 } })
           (run15.mem.handles.findHandle? 2)
       ]
  let checks16 := run16.checks
    ++ okEmptyChecks "repeat release fh 1" run16.result
    ++ outHeaderChecks "repeat release fh 1" 16 Fuse.outHeaderSize run16.result
    ++ [ checkEq "repeat release handle table unchanged" run15.mem.handles run16.mem.handles ]
  let checks17 := run17.checks
    ++ okEmptyChecks "release unknown fh 99" run17.result
    ++ outHeaderChecks "release unknown fh 99" 17 Fuse.outHeaderSize run17.result
    ++ [ checkEq "release unknown handle table unchanged" run16.mem.handles run17.mem.handles ]
  let checks18 := run18.checks
    ++ errorReplyChecks "read released fh 1" .badf run18.result
    ++ outHeaderChecks "read released fh 1" 18 Fuse.outHeaderSize run18.result
    ++ [ checkEq "released fh 1 absent from handle table" (none : Option Handle)
           (run18.mem.handles.findHandle? 1)
       , checkEq "released fh 1 still keeps fh 2"
           (some { fh := 2, nodeId := metaNode, payload := .virtual { version := mA2.version, data := renderedA2 } })
           (run18.mem.handles.findHandle? 2)
       ]
    ++ okDataChecks "fh 2 remains readable after fh 1 release" fh2ReadResult (fun bytes =>
      [ checkBytesEq "fh 2 read binds rendered mA2" renderedA2 bytes ])
  let checksAB := initAB.checks
    ++ abRun1.checks
    ++ okEntryChecks "scopeB lookup data" abRun1.result (fun entry =>
      [ checkEq "scopeB data nodeid logical id 2" (2 : UInt64) entry.nodeid
      , checkEq "scopeB data attr ino binds node id" (2 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "scopeB lookup data" 2
        (Fuse.outHeaderSize + Fuse.entryOutSize) abRun1.result
    ++ abRun2.checks
    ++ okEntryChecks "scopeB lookup metadata" abRun2.result (fun entry =>
      [ checkEq "scopeB metadata nodeid logical id 3" (3 : UInt64) entry.nodeid
      , checkEq "scopeB metadata attr uid binds scopeB" scopeB.uid entry.attr.uid
      , checkEq "scopeB metadata attr gid binds scopeB" scopeB.gid entry.attr.gid
      , checkEq "scopeB metadata attr size binds rendered mB"
          (UInt64.ofNat renderedB.size) entry.attr.size
      ])
    ++ outHeaderChecks "scopeB lookup metadata" 3
        (Fuse.outHeaderSize + Fuse.entryOutSize) abRun2.result
    ++ abRun3.checks
    ++ okOpenChecks "scopeB open metadata" abRun3.result (fun openOut =>
      [ checkEq "scopeB open metadata fh binds first handle" (1 : UInt64) openOut.fh
      , checkEq "scopeB open metadata openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "scopeB open metadata backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "scopeB open metadata" 4
        (Fuse.outHeaderSize + Fuse.openOutSize) abRun3.result
    ++ abRun4.checks
    ++ okDataChecks "scopeB read metadata" abRun4.result (fun bytes =>
      [ checkBytesEq "scopeB read metadata binds rendered mB" renderedB bytes ])
    ++ outHeaderChecks "scopeB read metadata" 5
        (Fuse.outHeaderSize + renderedB.size) abRun4.result
    ++ [ checkEq "scopeB logical data node id stays 2" (some (2 : NodeId))
           (Fuse.Mem.nodeId? abRun2.mem ["data"])
       , checkEq "scopeB logical metadata node id stays 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? abRun2.mem ["data", ".metadata.json"])
       , checkBool "scopeB rendered differs from scopeA mA1" (renderedB != renderedA1)
       , checkBool "scopeB rendered differs from scopeA mA2" (renderedB != renderedA2)
       ]
  let checksNM := initNM.checks
    ++ nmRun1.checks
    ++ okEntryChecks "no metadata lookup data" nmRun1.result (fun entry =>
      [ checkEq "no metadata data nodeid logical id 2" (2 : UInt64) entry.nodeid
      , checkEq "no metadata data attr ino binds node id" (2 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "no metadata lookup data" 2
        (Fuse.outHeaderSize + Fuse.entryOutSize) nmRun1.result
    ++ nmRun2.checks
    ++ errorReplyChecks "no metadata lookup .metadata.json" .noent nmRun2.result
    ++ outHeaderChecks "no metadata lookup .metadata.json" 3 Fuse.outHeaderSize nmRun2.result
    ++ [ checkBytesEq "no metadata reply payload empty"
           expectedEmpty (nmRun2.replyBytes.extract Fuse.outHeaderSize nmRun2.replyBytes.size)
       , checkEq "no metadata leaves .metadata.json unbound" (none : Option NodeId)
           (Fuse.Mem.nodeId? nmRun2.mem ["data", ".metadata.json"])
       , checkEq "no metadata nextNodeId binds only data" (3 : NodeId)
           nmRun2.mem.nextNodeId
       , checkEq "no metadata data node bound" (some (2 : NodeId))
           (Fuse.Mem.nodeId? nmRun2.mem ["data"])
       ]
  let cases : List CheckCase :=
    initRun.checks ++ checks2 ++ checks3 ++ checks4 ++ checks5 ++ checks6 ++ checks7
      ++ checks8 ++ checks9 ++ checks10 ++ checks11 ++ checks12 ++ checks13 ++ checks14
      ++ checks15 ++ checks16 ++ checks17 ++ checks18 ++ checksAB ++ checksNM
  { name := "MEM9", cases := cases }

-- MEM10 -----------------------------------------------------------------------------------------

def direntListSize (entries : List Dirent) : Nat :=
  entries.foldl (fun acc entry => acc + Fuse.direntSize entry.name.size) 0

def mem10Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let storeDirAttr := dirAttr 10 1
  let subAttr := dirAttr 14 2
  let baseAttr := backingAttr 12 20 10
  let storedContent : VirtualContent := { version := 3, data := bytesOf [1, 2, 3] }
  let storedAttr := backingAttr 13 3 11
  let shadowedBaseAttr := backingAttr 15 80 12
  let shadowedContent : VirtualContent := { version := 9, data := bytesOf [4] }
  let shadowedShadowAttr := backingAttr 16 1 13
  let storedMetaAttr := backingAttr 17 90 14
  let actualDirAttr := dirAttr 20 1
  let remappedAttr := backingAttr 21 70 15
  let lockedDirAttr := dirAttr 30 1
  let ownerDirAttr : NodeAttr :=
    { dirAttr 31 1 with mode := 0x100, uid := 1000, gid := 2000 }
  let storeMeta : Metadata := { version := 2, entries := [("k", "v")] }
  let actualMeta : Metadata := { version := 3, entries := [] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["store"], kind := .directory, attr := storeDirAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["store", "sub"], kind := .directory, attr := subAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["store", "base.bin"], kind := .backing 2, attr := baseAttr }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["store", "stored.txt"], kind := .virtual storedContent, attr := storedAttr }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["store", "shadowed"], kind := .backing 5, attr := shadowedBaseAttr }
    let s6 := Fuse.Mem.putShadowEntry s5
      { path := ["store", "shadowed"], kind := .virtual shadowedContent,
        attr := shadowedShadowAttr }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["store", ".metadata.json"], kind := .backing 77, attr := storedMetaAttr }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["actual"], kind := .directory, attr := actualDirAttr }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["actual", "remapped.bin"], kind := .backing 8, attr := remappedAttr }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["locked"], kind := .directory, attr := lockedDirAttr }
    let s11 := Fuse.Mem.putPolicy s10 ["locked"] (.deny .perm)
    let s12 := Fuse.Mem.putBaseEntry s11
      { path := ["owner-dir"], kind := .directory, attr := ownerDirAttr }
    let s13 := Fuse.Mem.putRemap s12 { source := ["view"], target := ["actual"] }
    let s14 := Fuse.Mem.putMetadata s13 scopeA ["store"] storeMeta
    Fuse.Mem.putMetadata s14 scopeA ["actual"] actualMeta
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 1000 2000 "store"
  let run2 := driveRequest initRun.session state req2
  let storeNode := entryNodeIdOf run2.result
  let req3 := opendirRequest 3 storeNode 1000 2000
  let run3 := driveRequest run2.session run2.mem req3
  let fh1 := openFhOf run3.result
  let req4 := readdirRequest 4 fh1 0 4096 1000 2000
  let run4 := driveRequest run3.session run3.mem req4
  let req5 := readdirRequest 5 fh1 2 4096 1000 2000
  let run5 := driveRequest run4.session run4.mem req5
  let req6 := readdirRequest 6 fh1 0 40 1000 2000
  let run6 := driveRequest run5.session run5.mem req6
  let req7 := readdirRequest 7 fh1 0 72 1000 2000
  let run7 := driveRequest run6.session run6.mem req7
  let req8 := readdirRequest 8 fh1 2 72 1000 2000
  let run8 := driveRequest run7.session run7.mem req8
  let req9 := readdirRequest 9 fh1 5 4096 1000 2000
  let run9 := driveRequest run8.session run8.mem req9
  let req10 := readdirRequest 10 99 0 4096 1000 2000
  let run10 := driveRequest run9.session run9.mem req10
  let req11 := releasedirRequest 11 fh1 1000 2000
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := readdirRequest 12 fh1 0 4096 1000 2000
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := releasedirRequest 13 fh1 1000 2000
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := releasedirRequest 14 99 1000 2000
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := lookupRequest 15 1 1000 2000 "view"
  let run15 := driveRequest run14.session run14.mem req15
  let viewNode := entryNodeIdOf run15.result
  let req16 := opendirRequest 16 viewNode 1000 2000
  let run16 := driveRequest run15.session run15.mem req16
  let fh2 := openFhOf run16.result
  let req17 := readdirRequest 17 fh2 0 4096 1000 2000
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := lookupRequest 18 1 1000 2000 "locked"
  let run18 := driveRequest run17.session run17.mem req18
  let lockedNode := entryNodeIdOf run18.result
  let req19 := opendirRequest 19 lockedNode 1000 2000
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := lookupRequest 20 1 1000 2000 "owner-dir"
  let run20 := driveRequest run19.session run19.mem req20
  let ownerDirNode := entryNodeIdOf run20.result
  let req21 := opendirRequest 21 ownerDirNode 1000 2000
  let run21 := driveRequest run20.session run20.mem req21
  let fh3 := openFhOf run21.result
  let req22 := opendirRequest 22 ownerDirNode 9999 9999
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := opendirRequest 23 999 1000 2000
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := lookupRequest 24 storeNode 1000 2000 "base.bin"
  let run24 := driveRequest run23.session run23.mem req24
  let baseBinNode := entryNodeIdOf run24.result
  let req25 := opendirRequest 25 baseBinNode 1000 2000
  let run25 := driveRequest run24.session run24.mem req25
  let metadataDirent : Dirent :=
    { ino := 3, off := 1, direntType := 8, name := ".metadata.json".toUTF8 }
  let baseDirent : Dirent :=
    { ino := 4, off := 2, direntType := 8, name := "base.bin".toUTF8 }
  let shadowedDirent : Dirent :=
    { ino := 5, off := 3, direntType := 8, name := "shadowed".toUTF8 }
  let storedDirent : Dirent :=
    { ino := 6, off := 4, direntType := 8, name := "stored.txt".toUTF8 }
  let subDirent : Dirent :=
    { ino := 7, off := 5, direntType := 4, name := "sub".toUTF8 }
  let storeDirents : List Dirent :=
    [metadataDirent, baseDirent, shadowedDirent, storedDirent, subDirent]
  let viewMetadataDirent : Dirent :=
    { ino := 9, off := 1, direntType := 8, name := ".metadata.json".toUTF8 }
  let viewRemappedDirent : Dirent :=
    { ino := 10, off := 2, direntType := 8, name := "remapped.bin".toUTF8 }
  let viewDirents : List Dirent := [viewMetadataDirent, viewRemappedDirent]
  let allocatedDirFhs : List UInt64 :=
    [openFhOf run3.result, openFhOf run16.result, openFhOf run21.result]
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    ++ run17.checks ++ run18.checks ++ run19.checks ++ run20.checks ++ run21.checks
    ++ run22.checks ++ run23.checks ++ run24.checks ++ run25.checks
  let cases : List CheckCase := runChecks ++
    okEntryChecks "lookup store" run2.result (fun entry =>
      [ checkEq "lookup store nodeid binds logical id 2" (2 : UInt64) entry.nodeid
      , checkEq "lookup store attr ino binds node id" (2 : UInt64) entry.attr.ino
      , checkEq "lookup store attr mode binds directory bits" (0x41ed : UInt32) entry.attr.mode
      ])
    ++ outHeaderChecks "lookup store" 2 (Fuse.outHeaderSize + Fuse.entryOutSize) run2.result
    ++ [ checkEq "lookup store logical node id binds 2" (some (2 : NodeId))
           (Fuse.Mem.nodeId? run2.mem ["store"])
       ]
    ++ okOpenChecks "opendir store" run3.result (fun openOut =>
      [ checkEq "opendir store fh binds 1" (1 : UInt64) openOut.fh
      , checkEq "opendir store openFlags binds zero" (0 : UInt32) openOut.openFlags
      , checkEq "opendir store backingId binds zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "opendir store" 3 (Fuse.outHeaderSize + Fuse.openOutSize) run3.result
    ++ [ checkEq "opendir store fh variable binds reply" (1 : UInt64) fh1
       , checkEq "opendir store dirHandles contains exact handle"
           [{ fh := 1, nodeId := storeNode }] run3.mem.dirHandles
       , checkEq "opendir store nextDirFh binds 2" (2 : UInt64) run3.mem.nextDirFh
       ]
    ++ okDirectoryChecks "readdir store offset 0" run4.result (fun entries =>
      [ checkEq "readdir store entries bind sorted union" storeDirents entries
      ])
    ++ outHeaderChecks "readdir store offset 0" 4
        (Fuse.outHeaderSize + direntListSize storeDirents) run4.result
    ++ [ checkEq "readdir store .metadata.json node binds path"
           (some (["store", ".metadata.json"] : Path)) (Fuse.Mem.nodePath? run4.mem 3)
       , checkEq "readdir store base.bin node binds path"
           (some (["store", "base.bin"] : Path)) (Fuse.Mem.nodePath? run4.mem 4)
       , checkEq "readdir store shadowed node binds path"
           (some (["store", "shadowed"] : Path)) (Fuse.Mem.nodePath? run4.mem 5)
       , checkEq "readdir store stored.txt node binds path"
           (some (["store", "stored.txt"] : Path)) (Fuse.Mem.nodePath? run4.mem 6)
       , checkEq "readdir store sub node binds path"
           (some (["store", "sub"] : Path)) (Fuse.Mem.nodePath? run4.mem 7)
       , checkEq "readdir store shadowed nodeId binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? run4.mem ["store", "shadowed"])
       ]
    ++ okDirectoryChecks "readdir store offset 2" run5.result (fun entries =>
      [ checkEq "readdir store offset 2 returns remaining three dirents"
          (storeDirents.drop 2) entries
      ])
    ++ outHeaderChecks "readdir store offset 2" 5
        (Fuse.outHeaderSize + direntListSize (storeDirents.drop 2)) run5.result
    ++ [ checkEq "readdir store offset 2 keeps node ids stable"
           run4.mem.nodes run5.mem.nodes
       , checkEq "readdir store offset 2 keeps nextNodeId stable"
           run4.mem.nextNodeId run5.mem.nextNodeId
       ]
    ++ okDirectoryChecks "readdir store size 40" run6.result (fun entries =>
      [ checkEq "readdir store size 40 returns single metadata dirent"
          [metadataDirent] entries
      , checkEq "readdir store metadata dirent size binds 40" 40
          (Fuse.direntSize metadataDirent.name.size)
      ])
    ++ outHeaderChecks "readdir store size 40" 6
        (Fuse.outHeaderSize + direntListSize [metadataDirent]) run6.result
    ++ okDirectoryChecks "readdir store size 72 offset 0" run7.result (fun entries =>
      [ checkEq "readdir store size 72 returns metadata and base dirents"
          [metadataDirent, baseDirent] entries
      ])
    ++ outHeaderChecks "readdir store size 72 offset 0" 7
        (Fuse.outHeaderSize + direntListSize [metadataDirent, baseDirent]) run7.result
    ++ okDirectoryChecks "readdir store size 72 offset 2" run8.result (fun entries =>
      [ checkEq "readdir store size 72 offset 2 returns shadowed and stored dirents"
          [shadowedDirent, storedDirent] entries
      ])
    ++ outHeaderChecks "readdir store size 72 offset 2" 8
        (Fuse.outHeaderSize + direntListSize [shadowedDirent, storedDirent]) run8.result
    ++ okDirectoryChecks "readdir store offset 5" run9.result (fun entries =>
      [ checkEq "readdir store past last entry empty" ([] : List Dirent) entries
      ])
    ++ outHeaderChecks "readdir store offset 5" 9 Fuse.outHeaderSize run9.result
    ++ errorReplyChecks "readdir unknown fh 99" .badf run10.result
    ++ outHeaderChecks "readdir unknown fh 99" 10 Fuse.outHeaderSize run10.result
    ++ okEmptyChecks "releasedir fh 1" run11.result
    ++ outHeaderChecks "releasedir fh 1" 11 Fuse.outHeaderSize run11.result
    ++ [ checkEq "releasedir fh 1 leaves empty dir handle list"
           ([] : List Fuse.Mem.DirHandle) run11.mem.dirHandles
       , checkEq "releasedir fh 1 keeps nextDirFh at 2" (2 : UInt64) run11.mem.nextDirFh
       ]
    ++ errorReplyChecks "readdir released fh 1" .badf run12.result
    ++ outHeaderChecks "readdir released fh 1" 12 Fuse.outHeaderSize run12.result
    ++ okEmptyChecks "releasedir fh 1 repeated" run13.result
    ++ outHeaderChecks "releasedir fh 1 repeated" 13 Fuse.outHeaderSize run13.result
    ++ [ checkEq "releasedir fh 1 repeated leaves dir handles unchanged"
           run12.mem.dirHandles run13.mem.dirHandles
       , checkEq "releasedir fh 1 repeated leaves nextDirFh unchanged"
           run12.mem.nextDirFh run13.mem.nextDirFh
       ]
    ++ okEmptyChecks "releasedir unknown fh 99" run14.result
    ++ outHeaderChecks "releasedir unknown fh 99" 14 Fuse.outHeaderSize run14.result
    ++ [ checkEq "releasedir unknown leaves dir handles unchanged"
           run13.mem.dirHandles run14.mem.dirHandles
       , checkEq "releasedir unknown leaves nextDirFh unchanged"
           run13.mem.nextDirFh run14.mem.nextDirFh
       ]
    ++ okEntryChecks "lookup view" run15.result (fun entry =>
      [ checkEq "lookup view nodeid binds logical path id 8" (8 : UInt64) entry.nodeid
      , checkEq "lookup view attr ino binds node id" (8 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "lookup view" 15 (Fuse.outHeaderSize + Fuse.entryOutSize) run15.result
    ++ [ checkEq "lookup view variable binds returned nodeid" (8 : UInt64) viewNode
       , checkEq "lookup view logical node path binds node id" (some (8 : NodeId))
           (Fuse.Mem.nodeId? run15.mem ["view"])
       , checkEq "lookup view nodePath binds logical path" (some (["view"] : Path))
           (Fuse.Mem.nodePath? run15.mem 8)
       , checkEq "lookup view storage path not bound" (none : Option NodeId)
           (Fuse.Mem.nodeId? run15.mem ["actual"])
       ]
    ++ okOpenChecks "opendir view" run16.result (fun openOut =>
      [ checkEq "opendir view fh binds 2" (2 : UInt64) openOut.fh
      , checkEq "opendir view openFlags binds zero" (0 : UInt32) openOut.openFlags
      , checkEq "opendir view backingId binds zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "opendir view" 16 (Fuse.outHeaderSize + Fuse.openOutSize) run16.result
    ++ [ checkEq "opendir view fh variable binds reply" (2 : UInt64) fh2
       , checkEq "opendir view dirHandles contains exact handle"
           [{ fh := 2, nodeId := 8 }] run16.mem.dirHandles
       , checkEq "opendir view nextDirFh binds 3" (3 : UInt64) run16.mem.nextDirFh
       ]
    ++ okDirectoryChecks "readdir view" run17.result (fun entries =>
      [ checkEq "readdir view entries bind mapped child names" viewDirents entries
      ])
    ++ outHeaderChecks "readdir view" 17
        (Fuse.outHeaderSize + direntListSize viewDirents) run17.result
    ++ [ checkEq "readdir view metadata node binds logical path"
           (some (["view", ".metadata.json"] : Path)) (Fuse.Mem.nodePath? run17.mem 9)
       , checkEq "readdir view remapped node binds logical path"
           (some (["view", "remapped.bin"] : Path)) (Fuse.Mem.nodePath? run17.mem 10)
       , checkEq "readdir view remapped nodeId binds 10" (some (10 : NodeId))
           (Fuse.Mem.nodeId? run17.mem ["view", "remapped.bin"])
       , checkEq "readdir view storage path not bound" (none : Option NodeId)
           (Fuse.Mem.nodeId? run17.mem ["actual", "remapped.bin"])
       ]
    ++ okEntryChecks "lookup locked" run18.result (fun entry =>
      [ checkEq "lookup locked nodeid binds 11" (11 : UInt64) entry.nodeid
      , checkEq "lookup locked attr ino binds node id" (11 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "lookup locked" 18 (Fuse.outHeaderSize + Fuse.entryOutSize) run18.result
    ++ [ checkEq "lookup locked variable binds returned nodeid" (11 : UInt64) lockedNode
       ]
    ++ errorReplyChecks "opendir locked" .perm run19.result
    ++ outHeaderChecks "opendir locked" 19 Fuse.outHeaderSize run19.result
    ++ [ checkEq "opendir locked appends no dir handle"
           run18.mem.dirHandles run19.mem.dirHandles
       , checkEq "opendir locked leaves nextDirFh unchanged"
           run18.mem.nextDirFh run19.mem.nextDirFh
       ]
    ++ okEntryChecks "lookup owner-dir" run20.result (fun entry =>
      [ checkEq "lookup owner-dir nodeid binds 12" (12 : UInt64) entry.nodeid
      , checkEq "lookup owner-dir attr ino binds node id" (12 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "lookup owner-dir" 20
        (Fuse.outHeaderSize + Fuse.entryOutSize) run20.result
    ++ [ checkEq "lookup owner-dir variable binds returned nodeid" (12 : UInt64)
           ownerDirNode
       ]
    ++ okOpenChecks "opendir owner-dir owner" run21.result (fun openOut =>
      [ checkEq "opendir owner-dir owner fh binds 3" (3 : UInt64) openOut.fh
      , checkEq "opendir owner-dir owner openFlags binds zero" (0 : UInt32)
          openOut.openFlags
      , checkEq "opendir owner-dir owner backingId binds zero" (0 : Int32)
          openOut.backingId
      ])
    ++ outHeaderChecks "opendir owner-dir owner" 21
        (Fuse.outHeaderSize + Fuse.openOutSize) run21.result
    ++ [ checkEq "opendir owner-dir owner fh variable binds reply" (3 : UInt64) fh3
       , checkEq "opendir owner-dir owner dirHandles contains exact handles"
           [{ fh := 2, nodeId := 8 }, { fh := 3, nodeId := 12 }] run21.mem.dirHandles
       , checkEq "opendir owner-dir owner nextDirFh binds 4" (4 : UInt64)
           run21.mem.nextDirFh
       ]
    ++ errorReplyChecks "opendir owner-dir other" .acces run22.result
    ++ outHeaderChecks "opendir owner-dir other" 22 Fuse.outHeaderSize run22.result
    ++ [ checkEq "opendir owner-dir other keeps nextDirFh at 4" (4 : UInt64)
           run22.mem.nextDirFh
       , checkEq "opendir owner-dir other leaves dir handles unchanged"
           run21.mem.dirHandles run22.mem.dirHandles
       , checkEq "opendir owner-dir other appends no fh 4 handle"
           (none : Option Fuse.Mem.DirHandle)
           (run22.mem.dirHandles.find? (fun handle => handle.fh == 4))
       , checkEq "opendir allocated fh values bind 1, 2, 3 only"
           ([1, 2, 3] : List UInt64) allocatedDirFhs
       ]
    ++ errorReplyChecks "opendir unknown node 999" .noent run23.result
    ++ outHeaderChecks "opendir unknown node 999" 23 Fuse.outHeaderSize run23.result
    ++ [ checkEq "opendir unknown node leaves dir handles unchanged"
           run22.mem.dirHandles run23.mem.dirHandles
       , checkEq "opendir unknown node leaves nextDirFh unchanged"
           run22.mem.nextDirFh run23.mem.nextDirFh
       ]
    ++ okEntryChecks "lookup base.bin through store node" run24.result (fun entry =>
      [ checkEq "lookup base.bin reuses listing node id 4" (4 : UInt64) entry.nodeid
      , checkEq "lookup base.bin attr ino binds node id" (4 : UInt64) entry.attr.ino
      ])
    ++ outHeaderChecks "lookup base.bin through store node" 24
        (Fuse.outHeaderSize + Fuse.entryOutSize) run24.result
    ++ [ checkEq "lookup base.bin variable binds returned nodeid" (4 : UInt64)
           baseBinNode
       , checkEq "lookup base.bin logical node remains bound"
           (some (["store", "base.bin"] : Path)) (Fuse.Mem.nodePath? run24.mem 4)
       ]
    ++ errorReplyChecks "opendir non-directory base.bin" .notdir run25.result
    ++ outHeaderChecks "opendir non-directory base.bin" 25 Fuse.outHeaderSize run25.result
    ++ [ checkEq "opendir non-directory leaves dir handles unchanged"
           run24.mem.dirHandles run25.mem.dirHandles
       , checkEq "opendir non-directory leaves nextDirFh unchanged"
           run24.mem.nextDirFh run25.mem.nextDirFh
       ]
  { name := "MEM10", cases := cases }

-- MEM11 -----------------------------------------------------------------------------------------

def mem11Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataDirAttr := dirAttr 1 1
  let blobAttr := backingAttr 21 9000 10
  let privateAttr : NodeAttr := { backingAttr 22 10 11 with mode := 0x100 }
  let noteContent : VirtualContent := { version := 3, data := bytesOf [10, 20, 30, 40, 50] }
  let noteAttr := backingAttr 23 5 12
  let subAttr := dirAttr 24 13
  let metaVal : Metadata := { version := 2, entries := [("k", "v")] }
  let renderedMeta := Metadata.renderJson metaVal
  let expectedEmpty : ByteArray := ByteArray.mk #[]
  let expectedStatfs : KStatfs :=
    { blocks := 0, bfree := 0, bavail := 0, files := 0, ffree := 0,
      bsize := 4096, namelen := 255, frsize := 4096, padding := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "blob.bin"], kind := .backing 42, attr := blobAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "private"], kind := .backing 43, attr := privateAttr }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "note.txt"], kind := .virtual noteContent, attr := noteAttr }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "sub"], kind := .directory, attr := subAttr }
    Fuse.Mem.putMetadata s5 scopeA ["data"] metaVal
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 1000 2000 "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode 1000 2000 "blob.bin"
  let run3 := driveRequest run2.session run2.mem req3
  let blobNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode 1000 2000 "private"
  let run4 := driveRequest run3.session run3.mem req4
  let privateNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode 1000 2000 "note.txt"
  let run5 := driveRequest run4.session run4.mem req5
  let noteNode := entryNodeIdOf run5.result
  let req6 := lookupRequest 6 dataNode 1000 2000 ".metadata.json"
  let run6 := driveRequest run5.session run5.mem req6
  let metaNode := entryNodeIdOf run6.result
  let req7 := lookupRequest 7 dataNode 1000 2000 "sub"
  let run7 := driveRequest run6.session run6.mem req7
  let subNode := entryNodeIdOf run7.result
  let req8 := getattrRequest 8 dataNode 1000 2000
  let run8 := driveRequest run7.session run7.mem req8
  let req9 := getattrRequest 9 999 1000 2000
  let run9 := driveRequest run8.session run8.mem req9
  let req10 := openRequest 10 blobNode 1000 2000
  let run10 := driveRequest run9.session run9.mem req10
  let fh1 := openFhOf run10.result
  let req11 := openRequest 11 privateNode 1000 2000
  let run11 := driveRequest run10.session run10.mem req11
  let fh2 := openFhOf run11.result
  let req12 := openRequest 12 privateNode 9999 9999
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := openRequest 13 dataNode 1000 2000
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := openRequest 14 999 1000 2000
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := openRequest 15 noteNode 1000 2000
  let run15 := driveRequest run14.session run14.mem req15
  let fh3 := openFhOf run15.result
  let req16 := readRequest 16 fh3 1 2 1000 2000
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := readRequest 17 fh3 0 100 1000 2000
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := readRequest 18 fh3 5 4 1000 2000
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := readRequest 19 fh3 0 0 1000 2000
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := readRequest 20 fh1 0 100 1000 2000
  let run20 := driveRequest run19.session run19.mem req20
  let req21 := readRequest 21 99 0 10 1000 2000
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := openRequest 22 metaNode 1000 2000
  let run22 := driveRequest run21.session run21.mem req22
  let fh4 := openFhOf run22.result
  let req23 := readRequest 23 fh4 0 1000 1000 2000
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := releaseRequest 24 fh4 1000 2000
  let run24 := driveRequest run23.session run23.mem req24
  let req25 := releaseRequest 25 99 1000 2000
  let run25 := driveRequest run24.session run24.mem req25
  let req26 := readRequest 26 fh4 0 1000 1000 2000
  let run26 := driveRequest run25.session run25.mem req26
  let req27 := accessRequest 27 dataNode 1000 2000 4
  let run27 := driveRequest run26.session run26.mem req27
  let req28 := accessRequest 28 dataNode 1000 2000 1
  let run28 := driveRequest run27.session run27.mem req28
  let req29 := accessRequest 29 dataNode 1000 2000 6
  let run29 := driveRequest run28.session run28.mem req29
  let req30 := accessRequest 30 privateNode 1000 2000 4
  let run30 := driveRequest run29.session run29.mem req30
  let req31 := accessRequest 31 privateNode 9999 9999 4
  let run31 := driveRequest run30.session run30.mem req31
  let req32 := accessRequest 32 privateNode 1000 2000 1
  let run32 := driveRequest run31.session run31.mem req32
  let req33 := accessRequest 33 subNode 9999 9999 1
  let run33 := driveRequest run32.session run32.mem req33
  let req34 := accessRequest 34 subNode 9999 9999 2
  let run34 := driveRequest run33.session run33.mem req34
  let req35 := statfsRequest 35 1000 2000
  let run35 := driveRequest run34.session run34.mem req35
  let req36 := lookupRequest 36 999 1000 2000 "x"
  let run36 := driveRequest run35.session run35.mem req36
  let req37 := lookupRequest 37 blobNode 1000 2000 "x"
  let run37 := driveRequest run36.session run36.mem req37
  let req38 := lookupRequest 38 dataNode 1000 2000 "missing"
  let run38 := driveRequest run37.session run37.mem req38
  let req39 := lookupRequest 39 dataNode 1000 2000 "."
  let run39 := driveRequest run38.session run38.mem req39
  let req40 := lookupRequest 40 dataNode 1000 2000 ".."
  let run40 := driveRequest run39.session run39.mem req40
  let req41 := lookupRequest 41 dataNode 1000 2000 "a/b"
  let run41 := driveRequest run40.session run40.mem req41
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    ++ run17.checks ++ run18.checks ++ run19.checks ++ run20.checks ++ run21.checks
    ++ run22.checks ++ run23.checks ++ run24.checks ++ run25.checks ++ run26.checks
    ++ run27.checks ++ run28.checks ++ run29.checks ++ run30.checks ++ run31.checks
    ++ run32.checks ++ run33.checks ++ run34.checks ++ run35.checks ++ run36.checks
    ++ run37.checks ++ run38.checks ++ run39.checks ++ run40.checks ++ run41.checks
  let expectedHandles : List Handle :=
    [ { fh := 1, nodeId := blobNode, payload := .passthrough 42 }
    , { fh := 2, nodeId := privateNode, payload := .passthrough 43 }
    , { fh := 3, nodeId := noteNode, payload := .virtual noteContent }
    ]
  let cases : List CheckCase := runChecks ++
    okEntryChecks "lookup data" run2.result (fun entry =>
      [ checkEq "lookup data nodeid binds 2" (2 : UInt64) entry.nodeid
      , checkEq "lookup data attr ino binds 2" (2 : UInt64) entry.attr.ino
      , checkEq "lookup data entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup data attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup data" 2 (Fuse.outHeaderSize + Fuse.entryOutSize) run2.result
    ++ okEntryChecks "lookup blob" run3.result (fun entry =>
      [ checkEq "lookup blob nodeid binds 3" (3 : UInt64) entry.nodeid
      , checkEq "lookup blob attr ino binds 3" (3 : UInt64) entry.attr.ino
      , checkEq "lookup blob entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup blob attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup blob" 3 (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
    ++ okEntryChecks "lookup private" run4.result (fun entry =>
      [ checkEq "lookup private nodeid binds 4" (4 : UInt64) entry.nodeid
      , checkEq "lookup private attr ino binds 4" (4 : UInt64) entry.attr.ino
      , checkEq "lookup private entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup private attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup private" 4 (Fuse.outHeaderSize + Fuse.entryOutSize) run4.result
    ++ okEntryChecks "lookup note" run5.result (fun entry =>
      [ checkEq "lookup note nodeid binds 5" (5 : UInt64) entry.nodeid
      , checkEq "lookup note attr ino binds 5" (5 : UInt64) entry.attr.ino
      , checkEq "lookup note entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup note attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup note" 5 (Fuse.outHeaderSize + Fuse.entryOutSize) run5.result
    ++ okEntryChecks "lookup metadata" run6.result (fun entry =>
      [ checkEq "lookup metadata nodeid binds 6" (6 : UInt64) entry.nodeid
      , checkEq "lookup metadata attr ino binds 6" (6 : UInt64) entry.attr.ino
      , checkEq "lookup metadata entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup metadata attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup metadata" 6 (Fuse.outHeaderSize + Fuse.entryOutSize) run6.result
    ++ okEntryChecks "lookup sub" run7.result (fun entry =>
      [ checkEq "lookup sub nodeid binds 7" (7 : UInt64) entry.nodeid
      , checkEq "lookup sub attr ino binds 7" (7 : UInt64) entry.attr.ino
      , checkEq "lookup sub entryValid zero" (0 : UInt64) entry.entryValid
      , checkEq "lookup sub attrValid zero" (0 : UInt64) entry.attrValid
      ])
    ++ outHeaderChecks "lookup sub" 7 (Fuse.outHeaderSize + Fuse.entryOutSize) run7.result
    ++ okAttrChecks "getattr data" run8.result (fun out =>
      [ checkEq "getattr data attrValid zero" (0 : UInt64) out.attrValid
      , checkEq "getattr data attrValidNsec zero" (0 : UInt32) out.attrValidNsec
      , checkEq "getattr data dummy zero" (0 : UInt32) out.dummy
      , checkEq "getattr data attr ino binds 2" (2 : UInt64) out.attr.ino
      , checkEq "getattr data attr mode binds directory bits" (0x41ed : UInt32)
          out.attr.mode
      , checkEq "getattr data attr nlink binds 2" (2 : UInt32) out.attr.nlink
      , checkEq "getattr data attr size binds 0" (0 : UInt64) out.attr.size
      , checkEq "getattr data attr uid binds 0" (0 : UInt32) out.attr.uid
      , checkEq "getattr data attr gid binds 0" (0 : UInt32) out.attr.gid
      , checkEq "getattr data attr mtime binds 1" (1 : UInt64) out.attr.mtime
      , checkEq "getattr data attr mtimensec binds 0" (0 : UInt32) out.attr.mtimensec
      , checkEq "getattr data attr blocks binds 0" (0 : UInt64) out.attr.blocks
      , checkEq "getattr data attr blksize binds 4096" (4096 : UInt32) out.attr.blksize
      ])
    ++ outHeaderChecks "getattr data" 8 (Fuse.outHeaderSize + Fuse.attrOutSize) run8.result
    ++ errorReplyChecks "getattr unknown node 999" .noent run9.result
    ++ outHeaderChecks "getattr unknown node 999" 9 Fuse.outHeaderSize run9.result
    ++ okOpenChecks "open blob" run10.result (fun openOut =>
      [ checkEq "open blob fh binds 1" (1 : UInt64) openOut.fh
      , checkEq "open blob openFlags binds 0" (0 : UInt32) openOut.openFlags
      , checkEq "open blob backingId binds 42" (42 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open blob" 10 (Fuse.outHeaderSize + Fuse.openOutSize) run10.result
    ++ [ checkEq "open blob fh variable binds reply" (1 : UInt64) fh1 ]
    ++ okOpenChecks "open private owner" run11.result (fun openOut =>
      [ checkEq "open private owner fh binds 2" (2 : UInt64) openOut.fh
      , checkEq "open private owner openFlags binds 0" (0 : UInt32) openOut.openFlags
      , checkEq "open private owner backingId binds 43" (43 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open private owner" 11
        (Fuse.outHeaderSize + Fuse.openOutSize) run11.result
    ++ [ checkEq "open private owner fh variable binds reply" (2 : UInt64) fh2 ]
    ++ errorReplyChecks "open private other" .acces run12.result
    ++ outHeaderChecks "open private other" 12 Fuse.outHeaderSize run12.result
    ++ [ checkEq "open private other leaves handles fh 1 and 2 only"
           [ { fh := 1, nodeId := blobNode, payload := .passthrough 42 }
           , { fh := 2, nodeId := privateNode, payload := .passthrough 43 } ]
           run12.mem.handles.handles
       , checkEq "open private other nextFh binds 3" (3 : UInt64)
           run12.mem.handles.nextFh
       ]
    ++ errorReplyChecks "open directory node" .isdir run13.result
    ++ outHeaderChecks "open directory node" 13 Fuse.outHeaderSize run13.result
    ++ [ checkEq "open directory node leaves handles unchanged"
           run12.mem.handles run13.mem.handles
       , checkEq "open directory node nextFh stays 3" (3 : UInt64)
           run13.mem.handles.nextFh
       ]
    ++ errorReplyChecks "open unknown node 999" .noent run14.result
    ++ outHeaderChecks "open unknown node 999" 14 Fuse.outHeaderSize run14.result
    ++ [ checkEq "open unknown node leaves handles unchanged"
           run13.mem.handles run14.mem.handles
       ]
    ++ okOpenChecks "open note" run15.result (fun openOut =>
      [ checkEq "open note fh binds 3" (3 : UInt64) openOut.fh
      , checkEq "open note openFlags binds 0" (0 : UInt32) openOut.openFlags
      , checkEq "open note backingId binds 0" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open note" 15 (Fuse.outHeaderSize + Fuse.openOutSize) run15.result
    ++ [ checkEq "open note fh variable binds reply" (3 : UInt64) fh3 ]
    ++ okDataChecks "read note window" run16.result (fun bytes =>
      [ checkBytesEq "read note bytes bind [20, 30]" (bytesOf [20, 30]) bytes ])
    ++ outHeaderChecks "read note window" 16 (Fuse.outHeaderSize + 2) run16.result
    ++ okDataChecks "read note bounded by snapshot" run17.result (fun bytes =>
      [ checkBytesEq "read note bytes bind full note content" noteContent.data bytes
      , checkEq "read note length binds snapshot size" 5 bytes.size
      ])
    ++ outHeaderChecks "read note bounded by snapshot" 17
        (Fuse.outHeaderSize + noteContent.data.size) run17.result
    ++ okDataChecks "read note at EOF" run18.result (fun bytes =>
      [ checkBytesEq "read note at EOF empty" expectedEmpty bytes ])
    ++ outHeaderChecks "read note at EOF" 18 Fuse.outHeaderSize run18.result
    ++ okDataChecks "read note zero length" run19.result (fun bytes =>
      [ checkBytesEq "read note zero length empty" expectedEmpty bytes ])
    ++ outHeaderChecks "read note zero length" 19 Fuse.outHeaderSize run19.result
    ++ errorReplyChecks "read passthrough handle" .nosys run20.result
    ++ outHeaderChecks "read passthrough handle" 20 Fuse.outHeaderSize run20.result
    ++ errorReplyChecks "read unknown fh 99" .badf run21.result
    ++ outHeaderChecks "read unknown fh 99" 21 Fuse.outHeaderSize run21.result
    ++ okOpenChecks "open metadata" run22.result (fun openOut =>
      [ checkEq "open metadata fh binds 4" (4 : UInt64) openOut.fh
      , checkEq "open metadata openFlags binds 0" (0 : UInt32) openOut.openFlags
      , checkEq "open metadata backingId binds 0" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks "open metadata" 22 (Fuse.outHeaderSize + Fuse.openOutSize) run22.result
    ++ [ checkEq "open metadata fh variable binds reply" (4 : UInt64) fh4 ]
    ++ okDataChecks "read metadata" run23.result (fun bytes =>
      [ checkBytesEq "read metadata bytes bind rendered metadata" renderedMeta bytes ])
    ++ outHeaderChecks "read metadata" 23
        (Fuse.outHeaderSize + renderedMeta.size) run23.result
    ++ okEmptyChecks "release fh 4" run24.result
    ++ outHeaderChecks "release fh 4" 24 Fuse.outHeaderSize run24.result
    ++ [ checkEq "release fh 4 removes handle" (none : Option Handle)
           (run24.mem.handles.findHandle? 4)
       , checkEq "release fh 4 leaves handles fh 1, 2, 3 only"
           expectedHandles run24.mem.handles.handles
       , checkEq "release fh 4 nextFh binds 5" (5 : UInt64) run24.mem.handles.nextFh
       ]
    ++ okEmptyChecks "release unknown fh 99" run25.result
    ++ outHeaderChecks "release unknown fh 99" 25 Fuse.outHeaderSize run25.result
    ++ [ checkEq "release unknown fh leaves handles unchanged"
           run24.mem.handles run25.mem.handles
       ]
    ++ errorReplyChecks "read released fh 4" .badf run26.result
    ++ outHeaderChecks "read released fh 4" 26 Fuse.outHeaderSize run26.result
    ++ okEmptyChecks "access data read as other" run27.result
    ++ outHeaderChecks "access data read as other" 27 Fuse.outHeaderSize run27.result
    ++ okEmptyChecks "access data execute as other" run28.result
    ++ outHeaderChecks "access data execute as other" 28 Fuse.outHeaderSize run28.result
    ++ errorReplyChecks "access data write mask rofs" .rofs run29.result
    ++ outHeaderChecks "access data write mask rofs" 29 Fuse.outHeaderSize run29.result
    ++ okEmptyChecks "access private read as owner" run30.result
    ++ outHeaderChecks "access private read as owner" 30 Fuse.outHeaderSize run30.result
    ++ errorReplyChecks "access private read as other acces" .acces run31.result
    ++ outHeaderChecks "access private read as other acces" 31 Fuse.outHeaderSize run31.result
    ++ errorReplyChecks "access private execute as owner acces" .acces run32.result
    ++ outHeaderChecks "access private execute as owner acces" 32 Fuse.outHeaderSize run32.result
    ++ okEmptyChecks "access sub execute as other" run33.result
    ++ outHeaderChecks "access sub execute as other" 33 Fuse.outHeaderSize run33.result
    ++ errorReplyChecks "access sub write mask rofs" .rofs run34.result
    ++ outHeaderChecks "access sub write mask rofs" 34 Fuse.outHeaderSize run34.result
    ++ okStatfsChecks "statfs" run35.result (fun out =>
      [ checkEq "statfs st binds fixed constants" expectedStatfs out.st
      , checkEq "statfs blocks binds 0" (0 : UInt64) out.st.blocks
      , checkEq "statfs bsize binds 4096" (4096 : UInt32) out.st.bsize
      , checkEq "statfs namelen binds 255" (255 : UInt32) out.st.namelen
      , checkEq "statfs frsize binds 4096" (4096 : UInt32) out.st.frsize
      ])
    ++ outHeaderChecks "statfs" 35 (Fuse.outHeaderSize + Fuse.statfsOutSize) run35.result
    ++ errorReplyChecks "lookup unknown parent 999" .noent run36.result
    ++ outHeaderChecks "lookup unknown parent 999" 36 Fuse.outHeaderSize run36.result
    ++ errorReplyChecks "lookup non-directory parent" .notdir run37.result
    ++ outHeaderChecks "lookup non-directory parent" 37 Fuse.outHeaderSize run37.result
    ++ errorReplyChecks "lookup missing child" .noent run38.result
    ++ outHeaderChecks "lookup missing child" 38 Fuse.outHeaderSize run38.result
    ++ errorReplyChecks "lookup dot name" .inval run39.result
    ++ outHeaderChecks "lookup dot name" 39 Fuse.outHeaderSize run39.result
    ++ errorReplyChecks "lookup dotdot name" .inval run40.result
    ++ outHeaderChecks "lookup dotdot name" 40 Fuse.outHeaderSize run40.result
    ++ errorReplyChecks "lookup slash name" .inval run41.result
    ++ outHeaderChecks "lookup slash name" 41 Fuse.outHeaderSize run41.result
    ++ [ checkEq "final nodePath root binds 1" (some ([] : Path))
           (Fuse.Mem.nodePath? run41.mem 1)
       , checkEq "final nodePath data binds 2" (some (["data"] : Path))
           (Fuse.Mem.nodePath? run41.mem 2)
       , checkEq "final nodePath blob binds 3" (some (["data", "blob.bin"] : Path))
           (Fuse.Mem.nodePath? run41.mem 3)
       , checkEq "final nodePath private binds 4" (some (["data", "private"] : Path))
           (Fuse.Mem.nodePath? run41.mem 4)
       , checkEq "final nodePath note binds 5" (some (["data", "note.txt"] : Path))
           (Fuse.Mem.nodePath? run41.mem 5)
       , checkEq "final nodePath metadata binds 6"
           (some (["data", ".metadata.json"] : Path)) (Fuse.Mem.nodePath? run41.mem 6)
       , checkEq "final nodePath sub binds 7" (some (["data", "sub"] : Path))
           (Fuse.Mem.nodePath? run41.mem 7)
       , checkEq "final node bindings count binds seven" 7 run41.mem.nodes.length
       , checkEq "final nextNodeId binds 8" (8 : NodeId) run41.mem.nextNodeId
       , checkEq "final handle table binds fh 1, 2, 3 only" expectedHandles
           run41.mem.handles.handles
       , checkEq "final nextFh binds 5" (5 : UInt64) run41.mem.handles.nextFh
       ]
  { name := "MEM11", cases := cases }

-- MEM12 -----------------------------------------------------------------------------------------

def mem12Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataDirAttr := dirAttr 1 1
  let blobAttr := backingAttr 21 9000 10
  let noteContent : VirtualContent := { version := 3, data := bytesOf [10, 20, 30, 40, 50] }
  let noteAttr := backingAttr 23 5 12
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "blob.bin"], kind := .backing 42, attr := blobAttr }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "note.txt"], kind := .virtual noteContent, attr := noteAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 scopeA.uid scopeA.gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode scopeA.uid scopeA.gid "blob.bin"
  let run3 := driveRequest run2.session run2.mem req3
  let blobNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode scopeA.uid scopeA.gid "note.txt"
  let run4 := driveRequest run3.session run3.mem req4
  let noteNode := entryNodeIdOf run4.result
  let req10 := openFlagsRequest 10 blobNode 0x1 scopeA.uid scopeA.gid
  let run10 := driveRequest run4.session run4.mem req10
  let req11 := openFlagsRequest 11 blobNode 0x2 scopeA.uid scopeA.gid
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := openFlagsRequest 12 blobNode 0x3 scopeA.uid scopeA.gid
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := openFlagsRequest 13 blobNode 0x200 scopeA.uid scopeA.gid
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := openFlagsRequest 14 blobNode 0x400 scopeA.uid scopeA.gid
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := openFlagsRequest 15 blobNode 0x201 scopeA.uid scopeA.gid
  let run15 := driveRequest run14.session run14.mem req15
  let req16 := openFlagsRequest 16 blobNode 0x402 scopeA.uid scopeA.gid
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := openFlagsRequest 17 blobNode 0x603 scopeA.uid scopeA.gid
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := openFlagsRequest 18 noteNode 0x1 scopeA.uid scopeA.gid
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := openFlagsRequest 19 blobNode 0x0 scopeA.uid scopeA.gid
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := openFlagsRequest 20 blobNode 0x800 scopeA.uid scopeA.gid
  let run20 := driveRequest run19.session run19.mem req20
  let req21 := openFlagsRequest 21 blobNode 0x80000 scopeA.uid scopeA.gid
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := openFlagsRequest 22 blobNode 0x80800 scopeA.uid scopeA.gid
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := openFlagsRequest 23 noteNode 0x80000 scopeA.uid scopeA.gid
  let run23 := driveRequest run22.session run22.mem req23
  let writeChecks (label : String) (unique : UInt64) (run prev : KernelRun) :
      List CheckCase :=
    errorReplyChecks label .rofs run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} handles unchanged" prev.mem.handles run.mem.handles
       , checkEq s!"{label} nextFh unchanged" prev.mem.handles.nextFh run.mem.handles.nextFh
       , checkEq s!"{label} nodes unchanged" prev.mem.nodes run.mem.nodes
       , checkEq s!"{label} nextNodeId unchanged" prev.mem.nextNodeId run.mem.nextNodeId
       , checkEq s!"{label} dirHandles unchanged" prev.mem.dirHandles run.mem.dirHandles
       , checkEq s!"{label} nextDirFh unchanged" prev.mem.nextDirFh run.mem.nextDirFh
       , checkEq s!"{label} provider unchanged" prev.mem.provider run.mem.provider
       ]
  let blobReadChecks (label : String) (unique : UInt64) (expectedFh : UInt64)
      (run prev : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun openOut =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh openOut.fh
      , checkEq s!"{label} fh binds prior nextFh" prev.mem.handles.nextFh openOut.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq s!"{label} backingId binds entry backing id" (42 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds node and payload"
           (some { fh := expectedFh, nodeId := blobNode, payload := .passthrough 42 })
           (run.mem.handles.findHandle? expectedFh)
       , checkEq s!"{label} nextFh incremented" (expectedFh + 1) run.mem.handles.nextFh
       , checkEq s!"{label} handle count grows by one"
           (prev.mem.handles.handles.length + 1) run.mem.handles.handles.length
       ]
  let virtualReadChecks (label : String) (unique : UInt64) (expectedFh : UInt64)
      (run prev : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun openOut =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh openOut.fh
      , checkEq s!"{label} fh binds prior nextFh" prev.mem.handles.nextFh openOut.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds node and virtual snapshot"
           (some { fh := expectedFh, nodeId := noteNode, payload := .virtual noteContent })
           (run.mem.handles.findHandle? expectedFh)
       , checkEq s!"{label} nextFh incremented" (expectedFh + 1) run.mem.handles.nextFh
       , checkEq s!"{label} handle count grows by one"
           (prev.mem.handles.handles.length + 1) run.mem.handles.handles.length
       ]
  let cases : List CheckCase :=
    [ checkEq "rofs errno encodes -30" (-30 : Int32) Errno.rofs.toInt32
    , checkEq "lookup data nodeid binds 2" (2 : UInt64) dataNode
    , checkEq "lookup blob nodeid binds 3" (3 : UInt64) blobNode
    , checkEq "lookup note nodeid binds 4" (4 : UInt64) noteNode
    ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks
    ++ run10.checks ++ writeChecks "write open blob O_WRONLY (0x1)" 10 run10 run4
    ++ run11.checks ++ writeChecks "write open blob O_RDWR (0x2)" 11 run11 run10
    ++ run12.checks ++ writeChecks "write open blob access 0x3" 12 run12 run11
    ++ run13.checks ++ writeChecks "write open blob O_TRUNC (0x200)" 13 run13 run12
    ++ run14.checks ++ writeChecks "write open blob O_APPEND (0x400)" 14 run14 run13
    ++ run15.checks ++ writeChecks "write open blob O_WRONLY|O_TRUNC (0x201)" 15 run15 run14
    ++ run16.checks ++ writeChecks "write open blob O_APPEND|O_RDWR (0x402)" 16 run16 run15
    ++ run17.checks ++ writeChecks "write open blob O_TRUNC|O_APPEND|O_WRONLY (0x603)" 17 run17 run16
    ++ run18.checks ++ writeChecks "write open note O_WRONLY (0x1)" 18 run18 run17
    ++ run19.checks ++ blobReadChecks "read open blob O_RDONLY (0x0)" 19 1 run19 run18
    ++ run20.checks ++ blobReadChecks "read open blob O_NONBLOCK (0x800)" 20 2 run20 run19
    ++ run21.checks ++ blobReadChecks "read open blob O_CLOEXEC (0x80000)" 21 3 run21 run20
    ++ run22.checks
      ++ blobReadChecks "read open blob O_CLOEXEC|O_NONBLOCK (0x80800)" 22 4 run22 run21
    ++ run23.checks
      ++ virtualReadChecks "read open note O_CLOEXEC (0x80000)" 23 5 run23 run22
  { name := "MEM12", cases := cases }

-- MEM13 -----------------------------------------------------------------------------------------

def mem13Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let dataDirAttr := dirAttr 1 1
  let blobAttr := backingAttr 2 100 10
  let otherDirAttr := dirAttr 4 1
  let otherXAttr := backingAttr 5 10 12
  let metaA : Metadata := { version := 1, entries := [("a", "1")] }
  let metaB : Metadata := { version := 2, entries := [("b", "2")] }
  let blobPath : Path := ["data", "blob"]
  let metaPath : Path := ["data", metadataFileName]
  let otherXPath : Path := ["other", "x"]
  let r1 : RemapRule := { source := ["alias"], target := ["data"] }
  let r2 : RemapRule := { source := ["alias"], target := ["other"] }
  let r3 : RemapRule := { source := ["logs"], target := ["other"] }
  let absentRule : RemapRule := { source := ["absent"], target := ["nowhere"] }
  let base : State :=
    let s0 := putBaseEntry {}
      { path := ["data"], kind := .directory, attr := dataDirAttr }
    let s1 := putBaseEntry s0
      { path := blobPath, kind := .backing 3, attr := blobAttr }
    let s2 := putBaseEntry s1
      { path := ["other"], kind := .directory, attr := otherDirAttr }
    let s3 := putBaseEntry s2
      { path := otherXPath, kind := .backing 9, attr := otherXAttr }
    let s4 := putMetadata s3 scopeA ["data"] metaA
    let s5 := putMetadata s4 scopeB ["data"] metaB
    let s6 := putPolicy s5 blobPath (.deny .acces)
    let s7 := putPolicy s6 metaPath (.deny .perm)
    let s8 := putPolicy s7 otherXPath .allow
    let s9 := addRemap s8 r1
    let s10 := addRemap s9 r2
    let s11 := addRemap s10 r3
    addRemap s11 r1
  let cacheBOther : CacheEntry := { scope := scopeB, path := otherXPath, version := 0 }
  let cacheAOther : CacheEntry := { scope := scopeA, path := otherXPath, version := 0 }
  let cacheBMeta : CacheEntry :=
    { scope := scopeB, path := metaPath, version := metaB.version }
  let cacheAMeta : CacheEntry :=
    { scope := scopeA, path := metaPath, version := metaA.version }
  let cacheBBlob : CacheEntry := { scope := scopeB, path := blobPath, version := 9 }
  let cacheABlob : CacheEntry := { scope := scopeA, path := blobPath, version := 9 }
  let cached : State :=
    let c1 := markCached base scopeA blobPath 9
    let c2 := markCached c1 scopeB blobPath 9
    let c3 := markCached c2 scopeA metaPath metaA.version
    let c4 := markCached c3 scopeB metaPath metaB.version
    let c5 := markCached c4 scopeA otherXPath 0
    markCached c5 scopeB otherXPath 0
  let policyRemoved := removePolicy cached blobPath
  let policyRemoved2 := removePolicy policyRemoved blobPath
  let metaRemoved := removeMetadata cached scopeA ["data"]
  let metaRemoved2 := removeMetadata metaRemoved scopeA ["data"]
  let ruleRemoved := removeRemap cached r1
  let ruleRemoved2 := removeRemap ruleRemoved r1
  let absentRemoved := removeRemap cached absentRule
  let absentRemoved2 := removeRemap absentRemoved absentRule
  let cases : List CheckCase :=
    -- removePolicy blobPath
    missFetchChecks "removePolicy scopeA blob" blobPath 3 blobAttr.size
      (resolve policyRemoved scopeA blobPath)
    ++ foundTargetChecks "removePolicy scopeA blob" (resolve policyRemoved scopeA blobPath)
      (fun target =>
        [ checkEq "removePolicy scopeA blob openPolicy restores default mode"
            OpenPolicy.mode target.openPolicy
        , checkEq "removePolicy scopeA blob kind binds backing id" (NodeKind.backing 3)
            target.kind
        , checkEq "removePolicy scopeA blob attr binds entry" blobAttr target.attr
        ])
    ++ missFetchChecks "removePolicy scopeB blob" blobPath 3 blobAttr.size
      (resolve policyRemoved scopeB blobPath)
    ++ foundTargetChecks "removePolicy scopeB blob" (resolve policyRemoved scopeB blobPath)
      (fun target =>
        [ checkEq "removePolicy scopeB blob openPolicy restores default mode"
            OpenPolicy.mode target.openPolicy
        , checkEq "removePolicy scopeB blob kind binds backing id" (NodeKind.backing 3)
            target.kind
        ])
    ++ virtualTargetChecks "removePolicy scopeA metadata" metaA.version
        (Metadata.renderJson metaA) (resolve policyRemoved scopeA metaPath)
        (fun content target =>
          [ checkEq "removePolicy scopeA metadata openPolicy keeps override"
              (OpenPolicy.deny .perm) target.openPolicy
          , checkEq "removePolicy scopeA metadata content version" metaA.version
              content.version
          ])
    ++ missNoneChecks "removePolicy scopeA metadata cached"
        (resolve policyRemoved scopeA metaPath)
    ++ virtualTargetChecks "removePolicy scopeB metadata" metaB.version
        (Metadata.renderJson metaB) (resolve policyRemoved scopeB metaPath)
        (fun content target =>
          [ checkEq "removePolicy scopeB metadata openPolicy keeps override"
              (OpenPolicy.deny .perm) target.openPolicy
          , checkEq "removePolicy scopeB metadata content version" metaB.version
              content.version
          ])
    ++ missNoneChecks "removePolicy scopeB metadata cached"
        (resolve policyRemoved scopeB metaPath)
    ++ missNoneChecks "removePolicy scopeA other x cached"
        (resolve policyRemoved scopeA otherXPath)
    ++ foundTargetChecks "removePolicy scopeA other x" (resolve policyRemoved scopeA otherXPath)
        (fun target =>
          [ checkEq "removePolicy scopeA other x openPolicy keeps allow" OpenPolicy.allow
              target.openPolicy
          , checkEq "removePolicy scopeA other x kind" (NodeKind.backing 9) target.kind
          , checkEq "removePolicy scopeA other x attr" otherXAttr target.attr
          ])
    ++ missNoneChecks "removePolicy scopeB other x cached"
        (resolve policyRemoved scopeB otherXPath)
    ++ foundTargetChecks "removePolicy scopeB other x" (resolve policyRemoved scopeB otherXPath)
        (fun target =>
          [ checkEq "removePolicy scopeB other x openPolicy keeps allow" OpenPolicy.allow
              target.openPolicy
          ])
    ++ [ checkEq "removePolicy drops all cache entries at blob path"
           ([] : List CacheEntry)
           (policyRemoved.cache.filter (fun cached => cached.path == blobPath))
       , checkEq "removePolicy keeps four unrelated cache entries"
           [cacheBOther, cacheAOther, cacheBMeta, cacheAMeta] policyRemoved.cache
       , checkEq "removePolicy repeated equals first" policyRemoved policyRemoved2
       ]
    -- removeMetadata scopeA ["data"]
    ++ pendingGenerateChecks "removeMetadata scopeA metadata" scopeA ["data"]
        (resolve metaRemoved scopeA metaPath)
    ++ [ checkEq "removeMetadata scopeA record absent" ([] : List MetadataRecord)
           (metaRemoved.metadata.filter (fun record =>
             record.scope == scopeA && record.path == ["data"]))
       , checkEq "removeMetadata keeps scopeB metadata record"
           [{ scope := scopeB, path := ["data"], metadata := metaB }] metaRemoved.metadata
       , checkEq "removeMetadata drops only scopeA metadata cache entry"
           [cacheBOther, cacheAOther, cacheBMeta, cacheBBlob, cacheABlob] metaRemoved.cache
       , checkEq "removeMetadata repeated equals first" metaRemoved metaRemoved2
       ]
    ++ virtualTargetChecks "removeMetadata scopeB metadata" metaB.version
        (Metadata.renderJson metaB) (resolve metaRemoved scopeB metaPath)
        (fun content target =>
          [ checkEq "removeMetadata scopeB metadata openPolicy keeps override"
              (OpenPolicy.deny .perm) target.openPolicy
          , checkEq "removeMetadata scopeB metadata content version" metaB.version
              content.version
          , checkBytesEq "removeMetadata scopeB metadata content binds rendered metaB"
              (Metadata.renderJson metaB) content.data
          ])
    ++ missNoneChecks "removeMetadata scopeB metadata cached"
        (resolve metaRemoved scopeB metaPath)
    ++ missNoneChecks "removeMetadata keeps scopeA blob cached"
        (resolve metaRemoved scopeA blobPath)
    ++ missNoneChecks "removeMetadata keeps scopeA other x cached"
        (resolve metaRemoved scopeA otherXPath)
    -- removeRemap r1
    ++ missNoneChecks "removeRemap affirmative control alias blob via r1"
        (resolve cached scopeA ["alias", "blob"])
    ++ foundTargetChecks "removeRemap affirmative control alias blob via r1"
        (resolve cached scopeA ["alias", "blob"])
        (fun target =>
          [ checkEq "affirmative control alias blob kind" (NodeKind.backing 3) target.kind
          , checkEq "affirmative control alias blob attr" blobAttr target.attr
          , checkEq "affirmative control alias blob openPolicy" (OpenPolicy.deny .acces)
              target.openPolicy
          ])
    ++ [ checkEq "removeRemap drops structurally equal r1 and keeps order"
           [r2, r3] ruleRemoved.remaps
       , checkEq "removeRemap clears entire cache" ([] : List CacheEntry) ruleRemoved.cache
       ]
    ++ missFetchChecks "removeRemap alias x resolves via r2" otherXPath 9 otherXAttr.size
        (resolve ruleRemoved scopeA ["alias", "x"])
    ++ foundTargetChecks "removeRemap alias x resolves via r2"
        (resolve ruleRemoved scopeA ["alias", "x"])
        (fun target =>
          [ checkEq "removeRemap alias x kind binds other x" (NodeKind.backing 9)
              target.kind
          , checkEq "removeRemap alias x attr binds other x" otherXAttr target.attr
          , checkEq "removeRemap alias x openPolicy binds allow" OpenPolicy.allow
              target.openPolicy
          ])
    ++ [ checkEq "removeRemap removed r1 alias blob notFound" Resolution.notFound
           (resolve ruleRemoved scopeA ["alias", "blob"])
       ]
    ++ missFetchChecks "removeRemap clears blob cache" blobPath 3 blobAttr.size
        (resolve ruleRemoved scopeA blobPath)
    ++ [ checkEq "absent remap removal keeps remaps" cached.remaps absentRemoved.remaps
       , checkEq "absent remap removal clears cache" ([] : List CacheEntry)
           absentRemoved.cache
       , checkEq "removeRemap repeated equals first" ruleRemoved ruleRemoved2
       , checkEq "removeRemap absent repeated equals first" absentRemoved absentRemoved2
       ]
  { name := "MEM13", cases := cases }

def main : IO Unit := do
  let groups :=
    [ mem1Group, mem2Group, mem3Group, mem4Group, mem5Group, mem6Group,
      mem7Group, mem8Group, mem9Group, mem10Group, mem11Group, mem12Group,
      mem13Group ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseMemCheck

def main : IO Unit := FuseMemCheck.main
