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
    body := .init { major := 7, minor := 50, maxReadahead := 0, flags := Fuse.setxattrExt, flags2 := 0 } }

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
  replyBytes : ByteArray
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

-- WM1 ------------------------------------------------------------------------------------------

def writeRequest (unique fh offset : UInt64) (size : UInt32) (data : ByteArray)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.write
      { fh := fh, offset := offset, size := size, writeFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } data }

def wm1Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let wfileContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30, 40, 50] }
  let wfileAttr : NodeAttr :=
    { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dirAttr 10 1 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "wfile"], kind := .virtual wfileContent, writable := true,
        openPolicy := .mode, attr := wfileAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "mode-denied"],
        kind := .virtual { version := 1, data := bytesOf [7] }, writable := true,
        openPolicy := .mode,
        attr :=
          { ino := 12, size := 1, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
            mtime := 11, mtimeNsec := 0 } }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "policy-denied"],
        kind := .virtual { version := 1, data := emptyBytes }, writable := true,
        openPolicy := .deny .perm,
        attr :=
          { ino := 13, size := 0, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
            mtime := 12, mtimeNsec := 0 } }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "allow-open"],
        kind := .virtual { version := 5, data := emptyBytes }, writable := true,
        openPolicy := .allow,
        attr :=
          { ino := 14, size := 0, mode := 0, nlink := 1, uid := 1000, gid := 2000,
            mtime := 13, mtimeNsec := 0 } }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "rofile"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3] },
        openPolicy := .mode,
        attr :=
          { ino := 15, size := 3, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
            mtime := 14, mtimeNsec := 0 } }
    Fuse.Mem.putBaseEntry s6
      { path := ["data", "backing.bin"], kind := .backing 42, openPolicy := .mode,
        attr :=
          { ino := 16, size := 9000, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
            mtime := 15, mtimeNsec := 0 } }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "wfile"
  let run3 := driveRequest run2.session run2.mem req3
  let wfileNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "mode-denied"
  let run4 := driveRequest run3.session run3.mem req4
  let modeDeniedNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "policy-denied"
  let run5 := driveRequest run4.session run4.mem req5
  let policyDeniedNode := entryNodeIdOf run5.result
  let req6 := lookupRequest 6 dataNode uid gid "allow-open"
  let run6 := driveRequest run5.session run5.mem req6
  let allowNode := entryNodeIdOf run6.result
  let req7 := lookupRequest 7 dataNode uid gid "rofile"
  let run7 := driveRequest run6.session run6.mem req7
  let rofileNode := entryNodeIdOf run7.result
  let req8 := lookupRequest 8 dataNode uid gid "backing.bin"
  let run8 := driveRequest run7.session run7.mem req8
  let backingNode := entryNodeIdOf run8.result
  let req10 := openFlagsRequest 10 wfileNode 0x0 uid gid
  let run10 := driveRequest run8.session run8.mem req10
  let fh1 := openFhOf run10.result
  let req11 := openFlagsRequest 11 wfileNode 0x1 uid gid
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := openFlagsRequest 12 wfileNode 0x201 uid gid
  let run12 := driveRequest run11.session run11.mem req12
  let fh3 := openFhOf run12.result
  let req13 := readRequest 13 fh1 0 16 uid gid
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := readRequest 14 fh3 0 16 uid gid
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := openFlagsRequest 15 wfileNode 0x0 uid gid
  let run15 := driveRequest run14.session run14.mem req15
  let fh4 := openFhOf run15.result
  let req16 := readRequest 16 fh4 0 16 uid gid
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := openFlagsRequest 17 wfileNode 0x401 uid gid
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := openFlagsRequest 18 modeDeniedNode 0x1 uid gid
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := openFlagsRequest 19 policyDeniedNode 0x1 uid gid
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := openFlagsRequest 20 allowNode 0x1 uid gid
  let run20 := driveRequest run19.session run19.mem req20
  let req21 := openFlagsRequest 21 rofileNode 0x1 uid gid
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := openFlagsRequest 22 backingNode 0x1 uid gid
  let run22 := driveRequest run21.session run21.mem req22
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider ["data", "wfile"]
  let openChecks (label : String) (unique expectedFh : UInt64) (nodeId : NodeId)
      (payload : HandlePayload) (run prev : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun openOut =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh openOut.fh
      , checkEq s!"{label} fh binds prior nextFh" prev.mem.handles.nextFh openOut.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds fh, nodeId, payload"
           (some { fh := expectedFh, nodeId := nodeId, payload := payload })
           (handleOf run.mem expectedFh)
       , checkEq s!"{label} nextFh incremented" (expectedFh + 1) run.mem.handles.nextFh
       , checkEq s!"{label} handle count grows by one"
           (prev.mem.handles.handles.length + 1) run.mem.handles.handles.length
       ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (run prev : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} state unchanged" prev.mem run.mem
       , checkEq s!"{label} handles unchanged" prev.mem.handles run.mem.handles
       , checkEq s!"{label} nextFh unchanged" prev.mem.handles.nextFh
           run.mem.handles.nextFh
       , checkEq s!"{label} nodes unchanged" prev.mem.nodes run.mem.nodes
       , checkEq s!"{label} nextNodeId unchanged" prev.mem.nextNodeId run.mem.nextNodeId
       , checkEq s!"{label} provider unchanged" prev.mem.provider run.mem.provider
       , checkEq s!"{label} clock unchanged" prev.mem.clock run.mem.clock
       , checkEq s!"{label} dirHandles unchanged" prev.mem.dirHandles run.mem.dirHandles
       , checkEq s!"{label} nextDirFh unchanged" prev.mem.nextDirFh run.mem.nextDirFh
       ]
  let dataChecks (label : String) (unique : UInt64) (expected : ByteArray)
      (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expected bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expected.size) run.result
  let initialEntry : Provider.Entry :=
    { path := ["data", "wfile"], kind := .virtual wfileContent, writable := true,
      openPolicy := .mode, attr := wfileAttr }
  let truncatedEntry : Provider.Entry :=
    { path := ["data", "wfile"], kind := .virtual { version := 2, data := emptyBytes },
      writable := true, openPolicy := .mode,
      attr :=
        { ino := 11, size := 0, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 } }
  let allowEntry : Provider.Entry :=
    { path := ["data", "allow-open"], kind := .virtual { version := 5, data := emptyBytes },
      writable := true, openPolicy := .allow,
      attr :=
        { ino := 14, size := 0, mode := 0, nlink := 1, uid := 1000, gid := 2000,
          mtime := 13, mtimeNsec := 0 } }
  let snapshotHandle : Handle :=
    { fh := 1, nodeId := wfileNode, payload := .virtual wfileContent }
  let cases : List CheckCase :=
    [ checkEq "lookup data nodeid binds 2" (2 : UInt64) dataNode
    , checkEq "lookup wfile nodeid binds 3" (3 : UInt64) wfileNode
    , checkEq "lookup mode-denied nodeid binds 4" (4 : UInt64) modeDeniedNode
    , checkEq "lookup policy-denied nodeid binds 5" (5 : UInt64) policyDeniedNode
    , checkEq "lookup allow-open nodeid binds 6" (6 : UInt64) allowNode
    , checkEq "lookup rofile nodeid binds 7" (7 : UInt64) rofileNode
    , checkEq "lookup backing nodeid binds 8" (8 : UInt64) backingNode
    , checkEq "setup nextNodeId binds 9" (9 : NodeId) run8.mem.nextNodeId
    ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks
    ++ run10.checks
    ++ openChecks "read open wfile 0x0" 10 1 wfileNode (.virtual wfileContent) run10 run8
    ++ [ checkEq "read open wfile clock stays 0" (0 : UInt64) run10.mem.clock
       , checkEq "read open wfile provider entry unchanged" (some initialEntry)
           (entryOf run10.mem)
       ]
    ++ run11.checks
    ++ openChecks "write open wfile 0x1" 11 2 wfileNode (.writableVirtual false) run11 run10
    ++ [ checkEq "write open wfile clock stays 0" (0 : UInt64) run11.mem.clock
       , checkEq "write open wfile provider entry unchanged" (some initialEntry)
           (entryOf run11.mem)
       ]
    ++ run12.checks
    ++ openChecks "write open wfile O_TRUNC 0x201" 12 3 wfileNode (.writableVirtual false)
        run12 run11
    ++ [ checkEq "truncate open clock binds 1" (1 : UInt64) run12.mem.clock
       , checkEq "truncate open provider entry binds truncated entry" (some truncatedEntry)
           (entryOf run12.mem)
       ]
    ++ run13.checks
    ++ dataChecks "read fh 1 pinned snapshot" 13 (bytesOf [10, 20, 30, 40, 50]) run13
    ++ [ checkEq "read fh 1 keeps pre-truncate snapshot handle" (some snapshotHandle)
           (handleOf run13.mem 1)
       , checkEq "read fh 1 keeps provider entry truncated" (some truncatedEntry)
           (entryOf run13.mem)
       ]
    ++ run14.checks
    ++ dataChecks "read fh 3 live truncated content" 14 emptyBytes run14
    ++ run15.checks
    ++ openChecks "read open wfile after truncate 0x0" 15 4 wfileNode
        (.virtual { version := 2, data := emptyBytes }) run15 run14
    ++ [ checkEq "read open after truncate clock stays 1" (1 : UInt64) run15.mem.clock
       , checkEq "read open after truncate provider entry unchanged" (some truncatedEntry)
           (entryOf run15.mem)
       ]
    ++ run16.checks
    ++ dataChecks "read fh 4 version-2 snapshot" 16 emptyBytes run16
    ++ run17.checks
    ++ openChecks "write open wfile O_APPEND 0x401" 17 5 wfileNode (.writableVirtual true)
        run17 run16
    ++ [ checkEq "append open clock stays 1" (1 : UInt64) run17.mem.clock
       , checkEq "append open provider entry unchanged" (some truncatedEntry)
           (entryOf run17.mem)
       ]
    ++ run18.checks
    ++ errorStateChecks "write open mode-denied 0x1" 18 .acces run18 run17
    ++ run19.checks
    ++ errorStateChecks "write open policy-denied 0x1" 19 .perm run19 run18
    ++ run20.checks
    ++ openChecks "write open allow-open 0x1" 20 6 allowNode (.writableVirtual false)
        run20 run19
    ++ [ checkEq "allow open clock stays 1" (1 : UInt64) run20.mem.clock
       , checkEq "allow open provider entry unchanged" (some allowEntry)
           (Fuse.Provider.findEntry? run20.mem.provider ["data", "allow-open"])
       ]
    ++ run21.checks
    ++ errorStateChecks "write open non-writable virtual 0x1" 21 .rofs run21 run20
    ++ run22.checks
    ++ errorStateChecks "write open backing 0x1" 22 .rofs run22 run21
  { name := "WM1", cases := cases }

-- WM2 ------------------------------------------------------------------------------------------

def wm2Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let wfileContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30, 40, 50] }
  let wfileAttr : NodeAttr :=
    { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dirAttr 10 1 }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "wfile"], kind := .virtual wfileContent, writable := true,
        openPolicy := .mode, attr := wfileAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "wfile"
  let run3 := driveRequest run2.session run2.mem req3
  let wfileNode := entryNodeIdOf run3.result
  let req4 := openFlagsRequest 4 wfileNode 0x2 uid gid
  let run4 := driveRequest run3.session run3.mem req4
  let fh1 := openFhOf run4.result
  let req5 := openFlagsRequest 5 wfileNode 0x401 uid gid
  let run5 := driveRequest run4.session run4.mem req5
  let fh2 := openFhOf run5.result
  let req6 := writeRequest 6 fh1 1 2 (bytesOf [99, 100]) uid gid
  let run6 := driveRequest run5.session run5.mem req6
  let req7 := readRequest 7 fh1 0 16 uid gid
  let run7 := driveRequest run6.session run6.mem req7
  let req8 := writeRequest 8 fh1 0 0 emptyBytes uid gid
  let run8 := driveRequest run7.session run7.mem req8
  let mismatchRequest : Request :=
    { header := memHeader 9 0 uid gid,
      body := RequestBody.write
        { fh := fh1, offset := 0, size := 3, writeFlags := 0, lockOwner := 0,
          flags := 0, padding := 0 } (bytesOf [1, 2]) }
  let mismatchResult := Fuse.Mem.handleRequest run8.mem mismatchRequest
  let req10 := writeRequest 10 fh1 7 2 (bytesOf [55, 66]) uid gid
  let run10 := driveRequest run8.session run8.mem req10
  let req11 := writeRequest 11 fh2 2 2 (bytesOf [77, 88]) uid gid
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := writeRequest 12 fh2 0 0 emptyBytes uid gid
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := readRequest 13 fh2 0 16 uid gid
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := writeRequest 14 fh1 18446744073709551615 1 (bytesOf [1]) uid gid
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := getattrRequest 15 wfileNode uid gid
  let run15 := driveRequest run14.session run14.mem req15
  let entryOf (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider ["data", "wfile"]
  let okWriteChecks (label : String) (unique : UInt64) (expectedSize : UInt32)
      (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.write out) =>
      [ checkEq s!"{label} write reply size binds length" expectedSize out.size
      , checkEq s!"{label} write reply padding zero" (0 : UInt32) out.padding
      ] ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize) run.result
    | other =>
      [ failCase s!"{label} write reply"
          s!"expected ok write reply, observed {repr other}" ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (run prev : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} state unchanged" prev.mem run.mem
       , checkEq s!"{label} handles unchanged" prev.mem.handles run.mem.handles
       , checkEq s!"{label} clock unchanged" prev.mem.clock run.mem.clock
       ]
  let dataChecks (label : String) (unique : UInt64) (expected : ByteArray)
      (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expected bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expected.size) run.result
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf m with
    | some entry =>
      checkEq s!"{label} provider entry binds expected" expected entry
      :: (match entry.kind with
          | .virtual content =>
            [ checkEq s!"{label} content size binds attr size" content.size entry.attr.size
            , checkEq s!"{label} content size binds data length"
                (UInt64.ofNat content.data.size) content.size
            ]
          | _ => [ failCase s!"{label} entry kind" "expected virtual entry" ])
    | none =>
      [ failCase s!"{label} provider entry"
          s!"expected some {repr expected}, observed none" ]
  let entryV1 : Provider.Entry :=
    { path := ["data", "wfile"], kind := .virtual wfileContent, writable := true,
      openPolicy := .mode, attr := wfileAttr }
  let entryV2 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 2, data := bytesOf [10, 99, 100, 40, 50] },
      writable := true, openPolicy := .mode,
      attr :=
        { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 } }
  let entryV3 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 3, data := bytesOf [10, 99, 100, 40, 50, 0, 0, 55, 66] },
      writable := true, openPolicy := .mode,
      attr :=
        { ino := 11, size := 9, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 } }
  let entryV4 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual
        { version := 4, data := bytesOf [10, 99, 100, 40, 50, 0, 0, 55, 66, 77, 88] },
      writable := true, openPolicy := .mode,
      attr :=
        { ino := 11, size := 11, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 3, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
          ctimeNsec := 0 } }
  let cases : List CheckCase :=
    [ checkEq "lookup data nodeid binds 2" (2 : UInt64) dataNode
    , checkEq "lookup wfile nodeid binds 3" (3 : UInt64) wfileNode
    , checkEq "setup first write handle fh binds 1" (1 : UInt64) fh1
    , checkEq "setup append handle fh binds 2" (2 : UInt64) fh2
    , checkEq "setup nextFh binds 3" (3 : UInt64) run5.mem.handles.nextFh
    , checkEq "setup clock binds 0" (0 : UInt64) run5.mem.clock
    , checkEq "setup provider entry binds version 1" (some entryV1) (entryOf run5.mem)
    ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks
    ++ okWriteChecks "write overwrite fh 1 offset 1" 6 2 run6
    ++ entryChecks "write overwrite fh 1 offset 1" entryV2 run6.mem
    ++ [ checkEq "write overwrite clock binds 1" (1 : UInt64) run6.mem.clock
       , checkEq "write overwrite handles unchanged" run5.mem.handles run6.mem.handles
       ]
    ++ run7.checks
    ++ dataChecks "read after overwrite" 7 (bytesOf [10, 99, 100, 40, 50]) run7
    ++ run8.checks
    ++ okWriteChecks "zero-length write fh 1" 8 0 run8
    ++ [ checkEq "zero-length write state unchanged" run7.mem run8.mem
       , checkEq "zero-length write version stays 2" (some entryV2) (entryOf run8.mem)
       ]
    ++ (match mismatchResult.2 with
        | .error errno =>
          [ checkEq "write declared size mismatch typed result" Errno.inval errno ]
        | .ok reply =>
          [ failCase "write declared size mismatch typed result"
              s!"expected error inval, observed ok {repr reply}" ])
    ++ [ checkEq "write declared size mismatch state unchanged" run8.mem mismatchResult.1
       , checkEq "write declared size mismatch handles unchanged" run8.mem.handles
           mismatchResult.1.handles
       , checkEq "write declared size mismatch nodes unchanged" run8.mem.nodes
           mismatchResult.1.nodes
       , checkEq "write declared size mismatch nextNodeId unchanged" run8.mem.nextNodeId
           mismatchResult.1.nextNodeId
       , checkEq "write declared size mismatch provider unchanged" run8.mem.provider
           mismatchResult.1.provider
       , checkEq "write declared size mismatch clock unchanged" run8.mem.clock
           mismatchResult.1.clock
       , checkEq "write declared size mismatch dirHandles unchanged" run8.mem.dirHandles
           mismatchResult.1.dirHandles
       , checkEq "write declared size mismatch nextDirFh unchanged" run8.mem.nextDirFh
           mismatchResult.1.nextDirFh
       ]
    ++ run10.checks
    ++ okWriteChecks "write gap extension fh 1 offset 7" 10 2 run10
    ++ entryChecks "write gap extension fh 1 offset 7" entryV3 run10.mem
    ++ [ checkEq "write gap extension clock binds 2" (2 : UInt64) run10.mem.clock
       , checkEq "write gap extension handles unchanged" run5.mem.handles
           run10.mem.handles
       ]
    ++ run11.checks
    ++ okWriteChecks "write append fh 2 ignores offset 2" 11 2 run11
    ++ entryChecks "write append fh 2 ignores offset 2" entryV4 run11.mem
    ++ [ checkEq "write append clock binds 3" (3 : UInt64) run11.mem.clock
       , checkEq "write append handles unchanged" run5.mem.handles run11.mem.handles
       ]
    ++ run12.checks
    ++ okWriteChecks "zero-length append fh 2" 12 0 run12
    ++ [ checkEq "zero-length append state unchanged" run11.mem run12.mem
       , checkEq "zero-length append version stays 4" (some entryV4) (entryOf run12.mem)
       ]
    ++ run13.checks
    ++ dataChecks "read through append handle" 13
        (bytesOf [10, 99, 100, 40, 50, 0, 0, 55, 66, 77, 88]) run13
    ++ run14.checks
    ++ errorStateChecks "write offset overflow" 14 .fbig run14 run13
    ++ run15.checks
    ++ okAttrChecks "getattr wfile after writes" run15.result (fun out =>
      [ checkEq "getattr wfile attrValid zero" (0 : UInt64) out.attrValid
      , checkEq "getattr wfile attrValidNsec zero" (0 : UInt32) out.attrValidNsec
      , checkEq "getattr wfile dummy zero" (0 : UInt32) out.dummy
      , checkEq "getattr wfile attr ino binds node id" wfileNode out.attr.ino
      , checkEq "getattr wfile attr size binds 11" (11 : UInt64) out.attr.size
      , checkEq "getattr wfile attr mode binds 0x81b6" (0x81b6 : UInt32) out.attr.mode
      , checkEq "getattr wfile attr nlink binds 1" (1 : UInt32) out.attr.nlink
      , checkEq "getattr wfile attr uid binds 1000" (1000 : UInt32) out.attr.uid
      , checkEq "getattr wfile attr gid binds 2000" (2000 : UInt32) out.attr.gid
      , checkEq "getattr wfile attr atime binds 0" (0 : UInt64) out.attr.atime
      , checkEq "getattr wfile attr mtime binds 3" (3 : UInt64) out.attr.mtime
      , checkEq "getattr wfile attr ctime binds 3" (3 : UInt64) out.attr.ctime
      , checkEq "getattr wfile attr atimensec binds 0" (0 : UInt32) out.attr.atimensec
      , checkEq "getattr wfile attr mtimensec binds 0" (0 : UInt32) out.attr.mtimensec
      , checkEq "getattr wfile attr ctimensec binds 0" (0 : UInt32) out.attr.ctimensec
      , checkEq "getattr wfile attr blocks binds 0" (0 : UInt64) out.attr.blocks
      , checkEq "getattr wfile attr blksize binds 4096" (4096 : UInt32) out.attr.blksize
      ])
    ++ outHeaderChecks "getattr wfile after writes" 15
        (Fuse.outHeaderSize + Fuse.attrOutSize) run15.result
  { name := "WM2", cases := cases }

-- WM3a -----------------------------------------------------------------------------------------

def wm3aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let roContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let roAttr : NodeAttr :=
    { ino := 11, size := 3, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dirAttr 10 1 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "ro.txt"], kind := .virtual roContent, openPolicy := .mode,
        attr := roAttr }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "blob.bin"], kind := .backing 42, openPolicy := .mode,
        attr :=
          { ino := 12, size := 9000, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
            mtime := 11, mtimeNsec := 0 } }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "ro.txt"
  let run3 := driveRequest run2.session run2.mem req3
  let roNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "blob.bin"
  let run4 := driveRequest run3.session run3.mem req4
  let blobNode := entryNodeIdOf run4.result
  let req5 := openFlagsRequest 5 roNode 0x0 uid gid
  let run5 := driveRequest run4.session run4.mem req5
  let fh1 := openFhOf run5.result
  let req6 := openFlagsRequest 6 blobNode 0x0 uid gid
  let run6 := driveRequest run5.session run5.mem req6
  let fh2 := openFhOf run6.result
  let req7 := readRequest 7 fh1 0 16 uid gid
  let run7 := driveRequest run6.session run6.mem req7
  let req8 := writeRequest 8 fh1 0 1 (bytesOf [9]) uid gid
  let run8 := driveRequest run7.session run7.mem req8
  let req9 := writeRequest 9 99 0 1 (bytesOf [9]) uid gid
  let run9 := driveRequest run8.session run8.mem req9
  let req10 := writeRequest 10 fh2 0 1 (bytesOf [9]) uid gid
  let run10 := driveRequest run9.session run9.mem req10
  let req11 := accessRequest 11 dataNode uid gid 2
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := accessRequest 12 dataNode uid gid 4
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := accessRequest 13 dataNode uid gid 6
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := accessRequest 14 roNode uid gid 2
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := accessRequest 15 roNode uid gid 4
  let run15 := driveRequest run14.session run14.mem req15
  let req16 := accessRequest 16 blobNode uid gid 2
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := accessRequest 17 roNode uid gid 1
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := readRequest 18 fh1 0 16 uid gid
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := accessRequest 19 dataNode uid gid 1
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := accessRequest 20 dataNode 9999 9999 4
  let run20 := driveRequest run19.session run19.mem req20
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let openChecks (label : String) (unique expectedFh : UInt64) (nodeId : NodeId)
      (payload : HandlePayload) (expectedBackingId : Int32)
      (run prev : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun openOut =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh openOut.fh
      , checkEq s!"{label} fh binds prior nextFh" prev.mem.handles.nextFh openOut.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq s!"{label} backingId binds expected" expectedBackingId openOut.backingId
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds fh, nodeId, payload"
           (some { fh := expectedFh, nodeId := nodeId, payload := payload })
           (handleOf run.mem expectedFh)
       , checkEq s!"{label} nextFh incremented" (expectedFh + 1) run.mem.handles.nextFh
       , checkEq s!"{label} handle count grows by one"
           (prev.mem.handles.handles.length + 1) run.mem.handles.handles.length
       ]
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh
    ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyStateChecks (label : String) (unique : UInt64)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let dataStateChecks (label : String) (unique : UInt64) (expectedBytes : ByteArray)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expectedBytes bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expectedBytes.size) run.result
    ++ stateChecks label expected run
  let roResolution : Provider.Resolution :=
    .found { kind := .virtual roContent, attr := roAttr, openPolicy := .mode } .none
  let setupState := run6.mem
  let expectedFinalState : Fuse.Mem.State :=
    { run4.mem with handles := run20.mem.handles }
  let cases : List CheckCase :=
    [ checkEq "lookup data nodeid binds 2" (2 : UInt64) dataNode
    , checkEq "lookup ro.txt nodeid binds 3" (3 : UInt64) roNode
    , checkEq "lookup blob.bin nodeid binds 4" (4 : UInt64) blobNode
    , checkEq "setup nextNodeId binds 5" (5 : NodeId) run4.mem.nextNodeId
    , checkEq "setup nextFh binds 1" (1 : UInt64) run4.mem.handles.nextFh
    ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks
    ++ run5.checks
    ++ openChecks "read open ro.txt 0x0" 5 1 roNode (.virtual roContent) 0 run5 run4
    ++ run6.checks
    ++ openChecks "read open blob.bin 0x0" 6 2 blobNode (.passthrough 42) 42 run6 run5
    ++ [ checkEq "read open handles nextFh binds 3" (3 : UInt64) run6.mem.handles.nextFh
       , checkEq "read open ro.txt resolution unchanged" roResolution
           (Fuse.Provider.resolve run6.mem.provider { uid := uid, gid := gid }
             ["data", "ro.txt"])
       ]
    ++ run7.checks
    ++ dataStateChecks "read fh 1 ro.txt" 7 (bytesOf [1, 2, 3]) setupState run7
    ++ run8.checks
    ++ errorStateChecks "write read-only snapshot fh 1" 8 .badf setupState run8
    ++ [ checkEq "write read-only snapshot keeps ro.txt resolution" roResolution
           (Fuse.Provider.resolve run8.mem.provider { uid := uid, gid := gid }
             ["data", "ro.txt"])
       , checkEq "write read-only snapshot keeps ro.txt node binding" (some roNode)
           (Fuse.Mem.nodeId? run8.mem ["data", "ro.txt"])
       ]
    ++ run9.checks
    ++ errorStateChecks "write unknown handle fh 99" 9 .badf setupState run9
    ++ run10.checks
    ++ errorStateChecks "write passthrough handle fh 2" 10 .nosys setupState run10
    ++ run11.checks
    ++ errorStateChecks "access non-writable directory write" 11 .rofs setupState run11
    ++ run12.checks
    ++ okEmptyStateChecks "access directory read" 12 setupState run12
    ++ run13.checks
    ++ errorStateChecks "access directory read+write" 13 .rofs setupState run13
    ++ run14.checks
    ++ errorStateChecks "access non-writable virtual write" 14 .rofs setupState run14
    ++ run15.checks
    ++ okEmptyStateChecks "access non-writable virtual read" 15 setupState run15
    ++ run16.checks
    ++ errorStateChecks "access backing write" 16 .rofs setupState run16
    ++ run17.checks
    ++ errorStateChecks "access virtual execute without exec bit" 17 .acces setupState run17
    ++ run18.checks
    ++ dataStateChecks "read fh 1 after refusals" 18 (bytesOf [1, 2, 3]) setupState run18
    ++ run19.checks
    ++ okEmptyStateChecks "access directory execute" 19 setupState run19
    ++ run20.checks
    ++ okEmptyStateChecks "access directory other read" 20 setupState run20
    ++ [ checkEq "final non-handle state binds setup state" expectedFinalState run20.mem
       , checkEq "final handle count binds 2" (2 : Nat)
           run20.mem.handles.handles.length
       , checkEq "final nextFh binds 3" (3 : UInt64) run20.mem.handles.nextFh
       , checkEq "final handle fh 1 binds node and snapshot"
           (some { fh := 1, nodeId := roNode, payload := .virtual roContent })
           (handleOf run20.mem 1)
       , checkEq "final handle fh 2 binds node and passthrough payload"
           (some { fh := 2, nodeId := blobNode, payload := .passthrough 42 })
           (handleOf run20.mem 2)
       , checkEq "final nodes equal setup nodes" run4.mem.nodes run20.mem.nodes
       , checkEq "final nextNodeId binds setup" run4.mem.nextNodeId run20.mem.nextNodeId
       , checkEq "final provider equals setup provider" run4.mem.provider
           run20.mem.provider
       ]
  { name := "WM3a", cases := cases }

-- WM3b -----------------------------------------------------------------------------------------

def wm3bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let ownerContent1 : VirtualContent := { version := 1, data := bytesOf [1, 2, 3, 4] }
  let groupContent1 : VirtualContent := { version := 1, data := bytesOf [5, 6] }
  let otherContent1 : VirtualContent := { version := 1, data := bytesOf [7] }
  let denyContent1 : VirtualContent := { version := 1, data := bytesOf [8] }
  let allowContent1 : VirtualContent := { version := 1, data := bytesOf [9] }
  let roContent : VirtualContent := { version := 1, data := bytesOf [10] }
  let policyDenyContent : VirtualContent := { version := 1, data := bytesOf [11] }
  let ownerAttr : NodeAttr :=
    { ino := 20, size := 4, mode := 0x180, nlink := 1, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0 }
  let groupAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0x30, nlink := 1, uid := 1000, gid := 2000,
      mtime := 21, mtimeNsec := 0 }
  let otherAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0x2, nlink := 1, uid := 1000, gid := 2000,
      mtime := 22, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 23, size := 1, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 23, mtimeNsec := 0 }
  let allowAttr : NodeAttr :=
    { ino := 24, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 24, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 25, size := 1, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 25, mtimeNsec := 0 }
  let backingAttr' : NodeAttr :=
    { ino := 26, size := 9000, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 26, mtimeNsec := 0 }
  let policyDenyAttr : NodeAttr :=
    { ino := 27, size := 1, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 27, mtimeNsec := 0 }
  let mutAttr : NodeAttr :=
    { ino := 30, size := 0, mode := 0x1c0, nlink := 2, uid := 1000, gid := 2000,
      mtime := 30, mtimeNsec := 0 }
  let mutGroupAttr : NodeAttr :=
    { ino := 31, size := 0, mode := 0x38, nlink := 2, uid := 1000, gid := 2000,
      mtime := 31, mtimeNsec := 0 }
  let mutNoexecAttr : NodeAttr :=
    { ino := 32, size := 0, mode := 0x180, nlink := 2, uid := 1000, gid := 2000,
      mtime := 32, mtimeNsec := 0 }
  let mutAllowAttr : NodeAttr :=
    { ino := 33, size := 0, mode := 0, nlink := 2, uid := 1000, gid := 2000,
      mtime := 33, mtimeNsec := 0 }
  let mutDenyAttr : NodeAttr :=
    { ino := 34, size := 0, mode := 0x1c0, nlink := 2, uid := 1000, gid := 2000,
      mtime := 34, mtimeNsec := 0 }
  let roDirAttr : NodeAttr :=
    { ino := 35, size := 0, mode := 0x1c0, nlink := 2, uid := 0, gid := 0,
      mtime := 35, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dirAttr 10 1 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "owner-w"], kind := .virtual ownerContent1, writable := true,
        openPolicy := .mode, attr := ownerAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "group-w"], kind := .virtual groupContent1, writable := true,
        openPolicy := .mode, attr := groupAttr }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "other-w"], kind := .virtual otherContent1, writable := true,
        openPolicy := .mode, attr := otherAttr }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny-perm"], kind := .virtual denyContent1, writable := true,
        openPolicy := .allow, attr := denyAttr }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "allow-zero"], kind := .virtual allowContent1, writable := true,
        openPolicy := .allow, attr := allowAttr }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "ro-file"], kind := .virtual roContent, openPolicy := .allow,
        attr := roAttr }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "backing.bin"], kind := .backing 42, openPolicy := .allow,
        attr := backingAttr' }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "policy-deny"], kind := .virtual policyDenyContent,
        writable := true, openPolicy := .deny .perm, attr := policyDenyAttr }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["mut"], kind := .directory, writable := true, openPolicy := .mode,
        attr := mutAttr }
    let s11 := Fuse.Mem.putBaseEntry s10
      { path := ["mut-group"], kind := .directory, writable := true, openPolicy := .mode,
        attr := mutGroupAttr }
    let s12 := Fuse.Mem.putBaseEntry s11
      { path := ["mut-noexec"], kind := .directory, writable := true, openPolicy := .mode,
        attr := mutNoexecAttr }
    let s13 := Fuse.Mem.putBaseEntry s12
      { path := ["mut-allow"], kind := .directory, writable := true, openPolicy := .allow,
        attr := mutAllowAttr }
    let s14 := Fuse.Mem.putBaseEntry s13
      { path := ["mut-deny"], kind := .directory, writable := true,
        openPolicy := .deny .perm, attr := mutDenyAttr }
    Fuse.Mem.putBaseEntry s14
      { path := ["ro-dir"], kind := .directory, openPolicy := .allow, attr := roDirAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "owner-w"
  let run3 := driveRequest run2.session run2.mem req3
  let ownerNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "group-w"
  let run4 := driveRequest run3.session run3.mem req4
  let groupNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "other-w"
  let run5 := driveRequest run4.session run4.mem req5
  let otherNode := entryNodeIdOf run5.result
  let req6 := lookupRequest 6 dataNode uid gid "deny-perm"
  let run6 := driveRequest run5.session run5.mem req6
  let denyNode := entryNodeIdOf run6.result
  let req7 := lookupRequest 7 dataNode uid gid "allow-zero"
  let run7 := driveRequest run6.session run6.mem req7
  let allowNode := entryNodeIdOf run7.result
  let req8 := lookupRequest 8 dataNode uid gid "ro-file"
  let run8 := driveRequest run7.session run7.mem req8
  let roNode := entryNodeIdOf run8.result
  let req9 := lookupRequest 9 dataNode uid gid "backing.bin"
  let run9 := driveRequest run8.session run8.mem req9
  let backingNode := entryNodeIdOf run9.result
  let req10 := lookupRequest 10 dataNode uid gid "policy-deny"
  let run10 := driveRequest run9.session run9.mem req10
  let policyDenyNode := entryNodeIdOf run10.result
  let req11 := lookupRequest 11 1 uid gid "mut"
  let run11 := driveRequest run10.session run10.mem req11
  let mutNode := entryNodeIdOf run11.result
  let req12 := lookupRequest 12 1 uid gid "mut-group"
  let run12 := driveRequest run11.session run11.mem req12
  let mutGroupNode := entryNodeIdOf run12.result
  let req13 := lookupRequest 13 1 uid gid "mut-noexec"
  let run13 := driveRequest run12.session run12.mem req13
  let mutNoexecNode := entryNodeIdOf run13.result
  let req14 := lookupRequest 14 1 uid gid "mut-allow"
  let run14 := driveRequest run13.session run13.mem req14
  let mutAllowNode := entryNodeIdOf run14.result
  let req15 := lookupRequest 15 1 uid gid "mut-deny"
  let run15 := driveRequest run14.session run14.mem req15
  let mutDenyNode := entryNodeIdOf run15.result
  let req16 := lookupRequest 16 1 uid gid "ro-dir"
  let run16 := driveRequest run15.session run15.mem req16
  let roDirNode := entryNodeIdOf run16.result
  -- Phase A
  let req100 := openFlagsRequest 100 ownerNode 0x1 uid gid
  let run100 := driveRequest run16.session run16.mem req100
  let fh1 := openFhOf run100.result
  let req101 := openFlagsRequest 101 groupNode 0x1 groupUid gid
  let run101 := driveRequest run100.session run100.mem req101
  let fh2 := openFhOf run101.result
  let req102 := openFlagsRequest 102 otherNode 0x1 groupUid otherGid
  let run102 := driveRequest run101.session run101.mem req102
  let fh3 := openFhOf run102.result
  let req103 := openFlagsRequest 103 denyNode 0x1 uid gid
  let run103 := driveRequest run102.session run102.mem req103
  let fh4 := openFhOf run103.result
  let req104 := openFlagsRequest 104 allowNode 0x1 uid gid
  let run104 := driveRequest run103.session run103.mem req104
  let fh5 := openFhOf run104.result
  let req105 := openFlagsRequest 105 roNode 0x1 uid gid
  let run105 := driveRequest run104.session run104.mem req105
  let req106 := openFlagsRequest 106 backingNode 0x1 uid gid
  let run106 := driveRequest run105.session run105.mem req106
  let req107 := openFlagsRequest 107 policyDenyNode 0x1 uid gid
  let run107 := driveRequest run106.session run106.mem req107
  let req108 := openFlagsRequest 108 ownerNode 0x1 groupUid gid
  let run108 := driveRequest run107.session run107.mem req108
  let req109 := openFlagsRequest 109 groupNode 0x1 uid gid
  let run109 := driveRequest run108.session run108.mem req109
  let req110 := openFlagsRequest 110 groupNode 0x1 groupUid otherGid
  let run110 := driveRequest run109.session run109.mem req110
  let req111 := openFlagsRequest 111 otherNode 0x1 groupUid gid
  let run111 := driveRequest run110.session run110.mem req111
  -- Phase B
  let req112 := openFlagsRequest 112 groupNode 0x0 uid gid
  let run112 := driveRequest run111.session run111.mem req112
  let req113 := openFlagsRequest 113 groupNode 0x0 groupUid gid
  let run113 := driveRequest run112.session run112.mem req113
  let fh6 := openFhOf run113.result
  let req114 := readRequest 114 fh6 0 16 uid gid
  let run114 := driveRequest run113.session run113.mem req114
  let req115 := openFlagsRequest 115 ownerNode 0x0 uid gid
  let run115 := driveRequest run114.session run114.mem req115
  let fh7 := openFhOf run115.result
  let req116 := readRequest 116 fh7 0 16 uid gid
  let run116 := driveRequest run115.session run115.mem req116
  let req117 := openFlagsRequest 117 allowNode 0x0 uid gid
  let run117 := driveRequest run116.session run116.mem req117
  let fh8 := openFhOf run117.result
  let req118 := readRequest 118 fh8 0 16 uid gid
  let run118 := driveRequest run117.session run117.mem req118
  -- Phase C
  let req119 := accessRequest 119 mutNode uid gid 2
  let run119 := driveRequest run118.session run118.mem req119
  let req120 := accessRequest 120 mutNode groupUid gid 2
  let run120 := driveRequest run119.session run119.mem req120
  let req121 := accessRequest 121 mutNode groupUid otherGid 2
  let run121 := driveRequest run120.session run120.mem req121
  let req122 := accessRequest 122 mutNode uid gid 6
  let run122 := driveRequest run121.session run121.mem req122
  let req123 := accessRequest 123 mutNode uid gid 7
  let run123 := driveRequest run122.session run122.mem req123
  let req124 := accessRequest 124 mutNoexecNode uid gid 2
  let run124 := driveRequest run123.session run123.mem req124
  let req125 := accessRequest 125 mutGroupNode uid gid 2
  let run125 := driveRequest run124.session run124.mem req125
  let req126 := accessRequest 126 mutGroupNode groupUid gid 2
  let run126 := driveRequest run125.session run125.mem req126
  let req127 := accessRequest 127 mutGroupNode groupUid otherGid 2
  let run127 := driveRequest run126.session run126.mem req127
  let req128 := accessRequest 128 mutAllowNode groupUid otherGid 2
  let run128 := driveRequest run127.session run127.mem req128
  let req129 := accessRequest 129 mutDenyNode uid gid 2
  let run129 := driveRequest run128.session run128.mem req129
  let req130 := accessRequest 130 roDirNode 0 0 2
  let run130 := driveRequest run129.session run129.mem req130
  let req131 := accessRequest 131 ownerNode uid gid 2
  let run131 := driveRequest run130.session run130.mem req131
  let req132 := accessRequest 132 ownerNode groupUid gid 2
  let run132 := driveRequest run131.session run131.mem req132
  let req133 := accessRequest 133 groupNode uid gid 2
  let run133 := driveRequest run132.session run132.mem req133
  let req134 := accessRequest 134 groupNode groupUid gid 2
  let run134 := driveRequest run133.session run133.mem req134
  let req135 := accessRequest 135 groupNode groupUid otherGid 2
  let run135 := driveRequest run134.session run134.mem req135
  let req136 := accessRequest 136 otherNode groupUid otherGid 2
  let run136 := driveRequest run135.session run135.mem req136
  let req137 := accessRequest 137 otherNode groupUid gid 2
  let run137 := driveRequest run136.session run136.mem req137
  let req138 := accessRequest 138 roNode uid gid 2
  let run138 := driveRequest run137.session run137.mem req138
  let req139 := accessRequest 139 backingNode uid gid 2
  let run139 := driveRequest run138.session run138.mem req139
  let req140 := accessRequest 140 policyDenyNode uid gid 2
  let run140 := driveRequest run139.session run139.mem req140
  let req141 := accessRequest 141 mutNode uid gid 4
  let run141 := driveRequest run140.session run140.mem req141
  let req142 := accessRequest 142 ownerNode groupUid gid 4
  let run142 := driveRequest run141.session run141.mem req142
  let req143 := accessRequest 143 ownerNode uid gid 1
  let run143 := driveRequest run142.session run142.mem req143
  let req144 := accessRequest 144 ownerNode uid gid 6
  let run144 := driveRequest run143.session run143.mem req144
  let req145 := accessRequest 145 ownerNode uid gid 3
  let run145 := driveRequest run144.session run144.mem req145
  let req146 := accessRequest 146 roDirNode 0 0 4
  let run146 := driveRequest run145.session run145.mem req146
  -- Phase D
  let stateA := Fuse.Mem.putPolicy run146.mem ["data", "deny-perm"] (.deny .perm)
  let req147 := writeRequest 147 fh4 0 1 (bytesOf [1]) uid gid
  let run147 := driveRequest run146.session stateA req147
  let req148 := writeRequest 148 fh4 0 0 emptyBytes uid gid
  let run148 := driveRequest run147.session run147.mem req148
  let stateB := Fuse.Mem.putPolicy stateA ["data", "allow-zero"] .mode
  let req149 := writeRequest 149 fh5 0 1 (bytesOf [33]) uid gid
  let run149 := driveRequest run148.session stateB req149
  let stateC := Fuse.Mem.putPolicy stateB ["data", "allow-zero"] .allow
  let req150 := writeRequest 150 fh5 0 1 (bytesOf [33]) uid gid
  let run150 := driveRequest run149.session stateC req150
  let req151 := writeRequest 151 fh1 0 1 (bytesOf [77]) uid gid
  let run151 := driveRequest run150.session run150.mem req151
  let req152 := writeRequest 152 fh1 0 1 (bytesOf [88]) groupUid gid
  let run152 := driveRequest run151.session run151.mem req152
  let req153 := writeRequest 153 fh1 0 1 (bytesOf [88]) groupUid otherGid
  let run153 := driveRequest run152.session run152.mem req153
  let req154 := writeRequest 154 fh2 2 1 (bytesOf [66]) groupUid gid
  let run154 := driveRequest run153.session run153.mem req154
  let req155 := writeRequest 155 fh2 0 1 (bytesOf [99]) uid gid
  let run155 := driveRequest run154.session run154.mem req155
  let req156 := writeRequest 156 fh2 0 1 (bytesOf [99]) groupUid otherGid
  let run156 := driveRequest run155.session run155.mem req156
  let req157 := writeRequest 157 fh3 1 1 (bytesOf [55]) groupUid otherGid
  let run157 := driveRequest run156.session run156.mem req157
  let req158 := writeRequest 158 fh3 0 1 (bytesOf [44]) groupUid gid
  let run158 := driveRequest run157.session run157.mem req158
  let req159 := readRequest 159 fh7 0 16 uid gid
  let run159 := driveRequest run158.session run158.mem req159
  let req160 := readRequest 160 fh1 0 16 uid gid
  let run160 := driveRequest run159.session run159.mem req160
  -- Phase E
  let ownerWNonWritable : Provider.Entry :=
    { path := ["data", "owner-w"],
      kind := .virtual { version := 2, data := bytesOf [77, 2, 3, 4] },
      writable := false, openPolicy := .mode,
      attr :=
        { ino := 20, size := 4, mode := 0x180, nlink := 1, uid := 1000, gid := 2000,
          mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 } }
  let stateD := Fuse.Mem.putBaseEntry run160.mem ownerWNonWritable
  let req161 := writeRequest 161 fh1 0 1 (bytesOf [66]) uid gid
  let run161 := driveRequest run160.session stateD req161
  let req162 := accessRequest 162 ownerNode uid gid 2
  let run162 := driveRequest run161.session run161.mem req162
  let groupWBacking : Provider.Entry :=
    { path := ["data", "group-w"], kind := .backing 77, writable := false,
      openPolicy := .mode,
      attr :=
        { ino := 21, size := 3, mode := 0x30, nlink := 1, uid := 1000, gid := 2000,
          mtime := 3, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
          ctimeNsec := 0 } }
  let stateE := Fuse.Mem.putBaseEntry stateD groupWBacking
  let req163 := writeRequest 163 fh2 0 1 (bytesOf [66]) groupUid gid
  let run163 := driveRequest run162.session stateE req163
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider path
  let openChecks (label : String) (unique expectedFh : UInt64) (nodeId : NodeId)
      (payload : HandlePayload) (run prev : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun openOut =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh openOut.fh
      , checkEq s!"{label} fh binds prior nextFh" prev.mem.handles.nextFh openOut.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) openOut.backingId
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds fh, nodeId, payload"
           (some { fh := expectedFh, nodeId := nodeId, payload := payload })
           (handleOf run.mem expectedFh)
       , checkEq s!"{label} nextFh incremented" (expectedFh + 1) run.mem.handles.nextFh
       , checkEq s!"{label} handle count grows by one"
           (prev.mem.handles.handles.length + 1) run.mem.handles.handles.length
       , checkEq s!"{label} clock unchanged" prev.mem.clock run.mem.clock
       , checkEq s!"{label} provider unchanged" prev.mem.provider run.mem.provider
       ]
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh
    ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyStateChecks (label : String) (unique : UInt64)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let dataStateChecks (label : String) (unique : UInt64) (expectedBytes : ByteArray)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expectedBytes bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expectedBytes.size) run.result
    ++ stateChecks label expected run
  let okWriteChecks (label : String) (unique : UInt64) (expectedSize : UInt32)
      (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.write out) =>
      [ checkEq s!"{label} write reply size binds length" expectedSize out.size
      , checkEq s!"{label} write reply padding zero" (0 : UInt32) out.padding
      ] ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize) run.result
    | other =>
      [ failCase s!"{label} write reply"
          s!"expected ok write reply, observed {repr other}" ]
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      checkEq s!"{label} provider entry binds expected" expected entry
      :: (match entry.kind with
          | .virtual content =>
            [ checkEq s!"{label} content size binds attr size" content.size entry.attr.size
            , checkEq s!"{label} content size binds data length"
                (UInt64.ofNat content.data.size) content.size
            ]
          | _ => [ failCase s!"{label} entry kind" "expected virtual entry" ])
    | none =>
      [ failCase s!"{label} provider entry"
          s!"expected some {repr expected}, observed none" ]
  let entryAllowZeroV2 : Provider.Entry :=
    { path := ["data", "allow-zero"],
      kind := .virtual { version := 2, data := bytesOf [33] }, writable := true,
      openPolicy := .allow,
      attr :=
        { ino := 24, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 } }
  let entryOwnerWV2 : Provider.Entry :=
    { path := ["data", "owner-w"],
      kind := .virtual { version := 2, data := bytesOf [77, 2, 3, 4] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 20, size := 4, mode := 0x180, nlink := 1, uid := 1000, gid := 2000,
          mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 } }
  let entryGroupWV2 : Provider.Entry :=
    { path := ["data", "group-w"],
      kind := .virtual { version := 2, data := bytesOf [5, 6, 66] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 21, size := 3, mode := 0x30, nlink := 1, uid := 1000, gid := 2000,
          mtime := 3, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
          ctimeNsec := 0 } }
  let entryOtherWV2 : Provider.Entry :=
    { path := ["data", "other-w"],
      kind := .virtual { version := 2, data := bytesOf [7, 55] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 22, size := 2, mode := 0x2, nlink := 1, uid := 1000, gid := 2000,
          mtime := 4, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 4,
          ctimeNsec := 0 } }
  let phaseCState := run118.mem
  let cases : List CheckCase :=
    [ checkEq "lookup data nodeid binds 2" (2 : UInt64) dataNode
    , checkEq "lookup owner-w nodeid binds 3" (3 : UInt64) ownerNode
    , checkEq "lookup group-w nodeid binds 4" (4 : UInt64) groupNode
    , checkEq "lookup other-w nodeid binds 5" (5 : UInt64) otherNode
    , checkEq "lookup deny-perm nodeid binds 6" (6 : UInt64) denyNode
    , checkEq "lookup allow-zero nodeid binds 7" (7 : UInt64) allowNode
    , checkEq "lookup ro-file nodeid binds 8" (8 : UInt64) roNode
    , checkEq "lookup backing.bin nodeid binds 9" (9 : UInt64) backingNode
    , checkEq "lookup policy-deny nodeid binds 10" (10 : UInt64) policyDenyNode
    , checkEq "lookup mut nodeid binds 11" (11 : UInt64) mutNode
    , checkEq "lookup mut-group nodeid binds 12" (12 : UInt64) mutGroupNode
    , checkEq "lookup mut-noexec nodeid binds 13" (13 : UInt64) mutNoexecNode
    , checkEq "lookup mut-allow nodeid binds 14" (14 : UInt64) mutAllowNode
    , checkEq "lookup mut-deny nodeid binds 15" (15 : UInt64) mutDenyNode
    , checkEq "lookup ro-dir nodeid binds 16" (16 : UInt64) roDirNode
    , checkEq "setup nextNodeId binds 17" (17 : NodeId) run16.mem.nextNodeId
    , checkEq "setup nextFh binds 1" (1 : UInt64) run16.mem.handles.nextFh
    , checkEq "setup clock binds 0" (0 : UInt64) run16.mem.clock
    ]
    ++ initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    -- Phase A
    ++ run100.checks
    ++ openChecks "write open owner-w owner" 100 1 ownerNode (.writableVirtual false)
        run100 run16
    ++ run101.checks
    ++ openChecks "write open group-w group" 101 2 groupNode (.writableVirtual false)
        run101 run100
    ++ run102.checks
    ++ openChecks "write open other-w other" 102 3 otherNode (.writableVirtual false)
        run102 run101
    ++ run103.checks
    ++ openChecks "write open deny-perm allow" 103 4 denyNode (.writableVirtual false)
        run103 run102
    ++ run104.checks
    ++ openChecks "write open allow-zero allow" 104 5 allowNode (.writableVirtual false)
        run104 run103
    ++ run105.checks
    ++ errorStateChecks "write open ro-file refuses rofs" 105 .rofs run104.mem run105
    ++ run106.checks
    ++ errorStateChecks "write open backing refuses rofs" 106 .rofs run105.mem run106
    ++ run107.checks
    ++ errorStateChecks "write open policy-deny refuses perm" 107 .perm run106.mem run107
    ++ run108.checks
    ++ errorStateChecks "write open owner-w group refuses acces" 108 .acces run107.mem run108
    ++ run109.checks
    ++ errorStateChecks "write open group-w owner refuses acces" 109 .acces run108.mem run109
    ++ run110.checks
    ++ errorStateChecks "write open group-w other refuses acces" 110 .acces run109.mem run110
    ++ run111.checks
    ++ errorStateChecks "write open other-w group refuses acces" 111 .acces run110.mem run111
    -- Phase B
    ++ run112.checks
    ++ errorStateChecks "read open group-w owner refuses acces" 112 .acces run111.mem run112
    ++ run113.checks
    ++ openChecks "read open group-w group" 113 6 groupNode (.virtual groupContent1)
        run113 run112
    ++ run114.checks
    ++ dataStateChecks "read fh 6 group-w" 114 (bytesOf [5, 6]) run113.mem run114
    ++ run115.checks
    ++ openChecks "read open owner-w owner" 115 7 ownerNode (.virtual ownerContent1)
        run115 run114
    ++ run116.checks
    ++ dataStateChecks "read fh 7 owner-w" 116 (bytesOf [1, 2, 3, 4]) run115.mem run116
    ++ run117.checks
    ++ openChecks "read open allow-zero owner" 117 8 allowNode (.virtual allowContent1)
        run117 run116
    ++ run118.checks
    ++ dataStateChecks "read fh 8 allow-zero" 118 (bytesOf [9]) run117.mem run118
    -- Phase C
    ++ run119.checks
    ++ okEmptyStateChecks "access mut mask2 owner" 119 phaseCState run119
    ++ run120.checks
    ++ errorStateChecks "access mut mask2 group" 120 .acces phaseCState run120
    ++ run121.checks
    ++ errorStateChecks "access mut mask2 other" 121 .acces phaseCState run121
    ++ run122.checks
    ++ okEmptyStateChecks "access mut mask6 owner" 122 phaseCState run122
    ++ run123.checks
    ++ okEmptyStateChecks "access mut mask7 owner" 123 phaseCState run123
    ++ run124.checks
    ++ errorStateChecks "access mut-noexec mask2 owner" 124 .acces phaseCState run124
    ++ run125.checks
    ++ errorStateChecks "access mut-group mask2 owner precedence" 125 .acces phaseCState
        run125
    ++ run126.checks
    ++ okEmptyStateChecks "access mut-group mask2 group" 126 phaseCState run126
    ++ run127.checks
    ++ errorStateChecks "access mut-group mask2 other" 127 .acces phaseCState run127
    ++ run128.checks
    ++ okEmptyStateChecks "access mut-allow mask2 other" 128 phaseCState run128
    ++ run129.checks
    ++ errorStateChecks "access mut-deny mask2 owner" 129 .perm phaseCState run129
    ++ run130.checks
    ++ errorStateChecks "access ro-dir mask2 root" 130 .rofs phaseCState run130
    ++ run131.checks
    ++ okEmptyStateChecks "access owner-w mask2 owner" 131 phaseCState run131
    ++ run132.checks
    ++ errorStateChecks "access owner-w mask2 group" 132 .acces phaseCState run132
    ++ run133.checks
    ++ errorStateChecks "access group-w mask2 owner" 133 .acces phaseCState run133
    ++ run134.checks
    ++ okEmptyStateChecks "access group-w mask2 group" 134 phaseCState run134
    ++ run135.checks
    ++ errorStateChecks "access group-w mask2 other" 135 .acces phaseCState run135
    ++ run136.checks
    ++ okEmptyStateChecks "access other-w mask2 other" 136 phaseCState run136
    ++ run137.checks
    ++ errorStateChecks "access other-w mask2 group" 137 .acces phaseCState run137
    ++ run138.checks
    ++ errorStateChecks "access ro-file mask2 owner" 138 .rofs phaseCState run138
    ++ run139.checks
    ++ errorStateChecks "access backing mask2 owner" 139 .rofs phaseCState run139
    ++ run140.checks
    ++ errorStateChecks "access policy-deny mask2 owner" 140 .perm phaseCState run140
    ++ run141.checks
    ++ okEmptyStateChecks "access mut mask4 owner" 141 phaseCState run141
    ++ run142.checks
    ++ errorStateChecks "access owner-w mask4 group" 142 .acces phaseCState run142
    ++ run143.checks
    ++ errorStateChecks "access owner-w mask1 owner" 143 .acces phaseCState run143
    ++ run144.checks
    ++ okEmptyStateChecks "access owner-w mask6 owner" 144 phaseCState run144
    ++ run145.checks
    ++ errorStateChecks "access owner-w mask3 owner" 145 .acces phaseCState run145
    ++ run146.checks
    ++ okEmptyStateChecks "access ro-dir mask4 root" 146 phaseCState run146
    -- Phase D
    ++ run147.checks
    ++ errorStateChecks "write deny-perm after policy deny perm" 147 .perm stateA run147
    ++ run148.checks
    ++ errorStateChecks "zero-length write deny-perm after policy deny perm" 148 .perm
        stateA run148
    ++ run149.checks
    ++ errorStateChecks "write allow-zero under mode 0" 149 .acces stateB run149
    ++ run150.checks
    ++ okWriteChecks "write allow-zero under allow" 150 1 run150
    ++ entryChecks "write allow-zero under allow" entryAllowZeroV2 run150.mem
    ++ [ checkEq "write allow-zero clock binds 1" (1 : UInt64) run150.mem.clock
       , checkEq "write allow-zero handles unchanged" run149.mem.handles
           run150.mem.handles
       ]
    ++ run151.checks
    ++ okWriteChecks "write owner-w owner" 151 1 run151
    ++ entryChecks "write owner-w owner" entryOwnerWV2 run151.mem
    ++ [ checkEq "write owner-w clock binds 2" (2 : UInt64) run151.mem.clock
       , checkEq "write owner-w handles unchanged" run150.mem.handles
           run151.mem.handles
       ]
    ++ run152.checks
    ++ errorStateChecks "write owner-w group refuses acces" 152 .acces run151.mem run152
    ++ run153.checks
    ++ errorStateChecks "write owner-w other refuses acces" 153 .acces run151.mem run153
    ++ run154.checks
    ++ okWriteChecks "write group-w group" 154 1 run154
    ++ entryChecks "write group-w group" entryGroupWV2 run154.mem
    ++ [ checkEq "write group-w clock binds 3" (3 : UInt64) run154.mem.clock
       , checkEq "write group-w handles unchanged" run153.mem.handles
           run154.mem.handles
       ]
    ++ run155.checks
    ++ errorStateChecks "write group-w owner refuses acces" 155 .acces run154.mem run155
    ++ run156.checks
    ++ errorStateChecks "write group-w other refuses acces" 156 .acces run154.mem run156
    ++ run157.checks
    ++ okWriteChecks "write other-w other" 157 1 run157
    ++ entryChecks "write other-w other" entryOtherWV2 run157.mem
    ++ [ checkEq "write other-w clock binds 4" (4 : UInt64) run157.mem.clock
       , checkEq "write other-w handles unchanged" run156.mem.handles
           run157.mem.handles
       ]
    ++ run158.checks
    ++ errorStateChecks "write other-w group refuses acces" 158 .acces run157.mem run158
    ++ run159.checks
    ++ dataStateChecks "read fh 7 pre-write snapshot" 159 (bytesOf [1, 2, 3, 4])
        run158.mem run159
    ++ [ checkEq "read fh 7 snapshot payload preserved"
           (some { fh := 7, nodeId := ownerNode, payload := .virtual ownerContent1 })
           (handleOf run159.mem 7)
       ]
    ++ run160.checks
    ++ dataStateChecks "read fh 1 live owner-w content" 160 (bytesOf [77, 2, 3, 4])
        run159.mem run160
    ++ [ checkEq "phase D clock binds 4" (4 : UInt64) run160.mem.clock
       , checkEq "phase D handle count binds 8" (8 : Nat)
           run160.mem.handles.handles.length
       , checkEq "phase D nextFh binds 9" (9 : UInt64) run160.mem.handles.nextFh
       ]
    -- Phase E
    ++ run161.checks
    ++ errorStateChecks "write owner-w turned non-writable refuses rofs" 161 .rofs
        stateD run161
    ++ run162.checks
    ++ errorStateChecks "access owner-w turned non-writable refuses rofs" 162 .rofs
        stateD run162
    ++ run163.checks
    ++ errorStateChecks "write group-w changed to backing refuses rofs" 163 .rofs
        stateE run163
  { name := "WM3b", cases := cases }

-- WM4a -----------------------------------------------------------------------------------------

def setattrRequest (unique nodeid : UInt64) (uid gid : UInt32) (sa : SetattrIn) : Request :=
  { header := memHeader unique nodeid uid gid, body := .setattr sa }

def wm4aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let nonOwnerUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let rootUid : UInt32 := 0
  let rootGid : UInt32 := 0
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0, mtime := 0,
      ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0,
      uid := 0, gid := 0, unused5 := 0 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0x1ed, nlink := 2, uid := 0, gid := 0,
      mtime := 1, mtimeNsec := 0 }
  let timesAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 50, mtimeNsec := 0 }
  let allowDirAttr : NodeAttr :=
    { ino := 12, size := 0, mode := 0, nlink := 2, uid := 0, gid := 0,
      mtime := 60, mtimeNsec := 0 }
  let denyDirAttr : NodeAttr :=
    { ino := 13, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 70, mtimeNsec := 0 }
  let rootDirAttr : NodeAttr :=
    { ino := 14, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 80, mtimeNsec := 0 }
  let roContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let roAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let otherAttr : NodeAttr :=
    { ino := 21, size := 4, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let backingFileAttr : NodeAttr :=
    { ino := 22, size := 9000, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, openPolicy := .mode, attr := dataAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "times"], kind := .directory, openPolicy := .mode,
        attr := timesAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "allow-dir"], kind := .directory, openPolicy := .allow,
        attr := allowDirAttr }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "deny-dir"], kind := .directory, openPolicy := .deny .perm,
        attr := denyDirAttr }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "root-dir"], kind := .directory, openPolicy := .mode,
        attr := rootDirAttr }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "ro.txt"], kind := .virtual roContent, openPolicy := .mode,
        attr := roAttr }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "other.txt"],
        kind := .virtual { version := 1, data := bytesOf [4, 5, 6, 7] },
        openPolicy := .mode, attr := otherAttr }
    Fuse.Mem.putBaseEntry s7
      { path := ["data", "backing.bin"], kind := .backing 42, openPolicy := .allow,
        attr := backingFileAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "times"
  let run3 := driveRequest run2.session run2.mem req3
  let timesNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "allow-dir"
  let run4 := driveRequest run3.session run3.mem req4
  let allowDirNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "deny-dir"
  let run5 := driveRequest run4.session run4.mem req5
  let denyDirNode := entryNodeIdOf run5.result
  let req6 := lookupRequest 6 dataNode uid gid "root-dir"
  let run6 := driveRequest run5.session run5.mem req6
  let rootDirNode := entryNodeIdOf run6.result
  let req7 := lookupRequest 7 dataNode uid gid "ro.txt"
  let run7 := driveRequest run6.session run6.mem req7
  let roNode := entryNodeIdOf run7.result
  let req8 := lookupRequest 8 dataNode uid gid "other.txt"
  let run8 := driveRequest run7.session run7.mem req8
  let otherNode := entryNodeIdOf run8.result
  let req9 := lookupRequest 9 dataNode uid gid "backing.bin"
  let run9 := driveRequest run8.session run8.mem req9
  let backingNode := entryNodeIdOf run9.result
  let req10 := openFlagsRequest 10 roNode 0x0 uid gid
  let run10 := driveRequest run9.session run9.mem req10
  let fh1 := openFhOf run10.result
  let req11 := opendirRequest 11 dataNode uid gid
  let run11 := driveRequest run10.session run10.mem req11
  let dirFh1 := openFhOf run11.result
  let req12 := opendirRequest 12 timesNode uid gid
  let run12 := driveRequest run11.session run11.mem req12
  let dirFh2 := openFhOf run12.result
  let req13 := setattrRequest 13 dataNode uid gid
    { sa0 with valid := fattrSize, size := 5 }
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := setattrRequest 14 backingNode uid gid
    { sa0 with valid := fattrSize, size := 100 }
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := setattrRequest 15 roNode uid gid
    { sa0 with valid := fattrSize, size := 1 }
  let run15 := driveRequest run14.session run14.mem req15
  let req16 := setattrRequest 16 timesNode uid gid
    { sa0 with valid := fattrMode }
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := setattrRequest 17 timesNode uid gid
    { sa0 with valid := fattrUid }
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := setattrRequest 18 timesNode uid gid
    { sa0 with valid := fattrGid }
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := setattrRequest 19 timesNode uid gid
    { sa0 with valid := fattrLockowner }
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := setattrRequest 20 timesNode uid gid
    { sa0 with valid := fattrKillSuidgid }
  let run20 := driveRequest run19.session run19.mem req20
  let req21 := setattrRequest 21 timesNode uid gid
    { sa0 with valid := 0x1000 }
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := setattrRequest 22 timesNode uid gid
    { sa0 with valid := fattrSize ||| fattrMode, size := 5 }
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := setattrRequest 23 timesNode uid gid
    { sa0 with valid := fattrAtime ||| fattrAtimeNow, atime := 5 }
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := setattrRequest 24 timesNode uid gid
    { sa0 with valid := fattrMtime ||| fattrMtimeNow, mtime := 6 }
  let run24 := driveRequest run23.session run23.mem req24
  let req25 := setattrRequest 25 otherNode uid gid
    { sa0 with valid := fattrFh ||| fattrAtime, fh := fh1, atime := 5 }
  let run25 := driveRequest run24.session run24.mem req25
  let req26 := setattrRequest 26 timesNode uid gid
    { sa0 with valid := fattrFh ||| fattrAtime, fh := dirFh2, atime := 5 }
  let run26 := driveRequest run25.session run25.mem req26
  let req27 := setattrRequest 27 timesNode uid gid
    { sa0 with valid := fattrFh ||| fattrAtime, fh := 99, atime := 5 }
  let run27 := driveRequest run26.session run26.mem req27
  let req28 := setattrRequest 28 roNode uid gid
    { sa0 with valid := fattrFh ||| fattrAtime, fh := fh1, atime := 111, atimensec := 9 }
  let run28 := driveRequest run27.session run27.mem req28
  let req29 := setattrRequest 29 timesNode uid gid
    { sa0 with valid := fattrFh, fh := 0 }
  let run29 := driveRequest run28.session run28.mem req29
  let req30 := setattrRequest 30 timesNode uid gid
    { sa0 with valid := 0 }
  let run30 := driveRequest run29.session run29.mem req30
  let req31 := releaseRequest 31 fh1 uid gid
  let run31 := driveRequest run30.session run30.mem req31
  let req32 := setattrRequest 32 timesNode uid gid
    { sa0 with valid := fattrFh ||| fattrAtime, fh := fh1, atime := 5 }
  let run32 := driveRequest run31.session run31.mem req32
  let req33 := setattrRequest 33 timesNode uid gid
    { sa0 with valid := fattrAtime ||| fattrMtime, atime := 100, atimensec := 5, mtime := 200, mtimensec := 7 }
  let run33 := driveRequest run32.session run32.mem req33
  let req34 := getattrRequest 34 timesNode uid gid
  let run34 := driveRequest run33.session run33.mem req34
  let req35 := setattrRequest 35 timesNode uid gid
    { sa0 with valid := fattrAtimeNow ||| fattrMtimeNow }
  let run35 := driveRequest run34.session run34.mem req35
  let req36 := getattrRequest 36 timesNode uid gid
  let run36 := driveRequest run35.session run35.mem req36
  let req37 := setattrRequest 37 timesNode uid gid
    { sa0 with valid := fattrCtime, ctime := 300, ctimensec := 9 }
  let run37 := driveRequest run36.session run36.mem req37
  let req38 := getattrRequest 38 timesNode uid gid
  let run38 := driveRequest run37.session run37.mem req38
  let req39 := setattrRequest 39 timesNode nonOwnerUid gid
    { sa0 with valid := fattrAtimeNow }
  let run39 := driveRequest run38.session run38.mem req39
  let req40 := setattrRequest 40 timesNode nonOwnerUid gid
    { sa0 with valid := fattrMtime, mtime := 999 }
  let run40 := driveRequest run39.session run39.mem req40
  let req41 := setattrRequest 41 denyDirNode uid gid
    { sa0 with valid := fattrAtime, atime := 50 }
  let run41 := driveRequest run40.session run40.mem req41
  let req42 := setattrRequest 42 denyDirNode rootUid rootGid
    { sa0 with valid := fattrAtimeNow }
  let run42 := driveRequest run41.session run41.mem req42
  let req43 := setattrRequest 43 rootDirNode rootUid rootGid
    { sa0 with valid := fattrAtime, atime := 400 }
  let run43 := driveRequest run42.session run42.mem req43
  let req44 := setattrRequest 44 allowDirNode nonOwnerUid otherGid
    { sa0 with valid := fattrMtimeNow }
  let run44 := driveRequest run43.session run43.mem req44
  let req45 := getattrRequest 45 allowDirNode uid gid
  let run45 := driveRequest run44.session run44.mem req45
  let req46 := setattrRequest 46 timesNode uid gid
    { sa0 with valid := fattrAtime ||| fattrMtime, atime := 3, atimensec := 0, mtime := 3, mtimensec := 0 }
  let run46 := driveRequest run45.session run45.mem req46
  let req47 := setattrRequest 47 timesNode uid gid
    { sa0 with valid := fattrAtimeNow }
  let run47 := driveRequest run46.session run46.mem req47
  let req48 := getattrRequest 48 timesNode uid gid
  let run48 := driveRequest run47.session run47.mem req48
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let mkAttr (ino size atime mtime ctime : UInt64)
      (atimensec mtimensec ctimensec : UInt32) (mode nlink uid gid : UInt32) : Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := atime, mtime := mtime,
      ctime := ctime, atimensec := atimensec, mtimensec := mtimensec,
      ctimensec := ctimensec, mode := mode, nlink := nlink, uid := uid, gid := gid,
      rdev := 0, blksize := 4096, flags := 0 }
  let timesInitialAttr := mkAttr 3 0 0 50 0 0 0 0 0x41ed 2 1000 2000
  let timesStep21Attr := mkAttr 3 0 100 200 0 5 7 0 0x41ed 2 1000 2000
  let timesStep23Attr := mkAttr 3 0 3 3 0 0 0 0 0x41ed 2 1000 2000
  let timesStep25Attr := mkAttr 3 0 3 3 300 0 0 9 0x41ed 2 1000 2000
  let timesStep34Attr := mkAttr 3 0 3 3 300 0 0 9 0x41ed 2 1000 2000
  let timesStep35Attr := mkAttr 3 0 7 3 300 0 0 9 0x41ed 2 1000 2000
  let roStep16Attr := mkAttr 7 3 111 10 0 9 0 0 0x8124 1 1000 2000
  let rootStep31Attr := mkAttr 6 0 400 80 0 0 0 0 0x41ed 2 1000 2000
  let allowStep32Attr := mkAttr 4 0 0 6 0 0 0 0 0x4000 2 0 0
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let okAttrReplyChecks (label : String) (unique : UInt64) (run : KernelRun)
      (expectedAttr : Fuse.Attr) : List CheckCase :=
    okAttrChecks label run.result (fun out =>
      [ checkEq s!"{label} attrValid zero" (0 : UInt64) out.attrValid
      , checkEq s!"{label} attrValidNsec zero" (0 : UInt32) out.attrValidNsec
      , checkEq s!"{label} dummy zero" (0 : UInt32) out.dummy
      , checkEq s!"{label} attr binds expected" expectedAttr out.attr
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.attrOutSize) run.result
  let errorChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} state unchanged" expected run.mem ]
  let stateS0 := run12.mem
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    ++ run17.checks ++ run18.checks ++ run19.checks ++ run20.checks ++ run21.checks
    ++ run22.checks ++ run23.checks ++ run24.checks ++ run25.checks ++ run26.checks
    ++ run27.checks ++ run28.checks ++ run29.checks ++ run30.checks ++ run31.checks
    ++ run32.checks ++ run33.checks ++ run34.checks ++ run35.checks ++ run36.checks
    ++ run37.checks ++ run38.checks ++ run39.checks ++ run40.checks ++ run41.checks
    ++ run42.checks ++ run43.checks ++ run44.checks ++ run45.checks ++ run46.checks
    ++ run47.checks ++ run48.checks
  let cases : List CheckCase := runChecks ++
    lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup times" 3 3 run3
    ++ lookupChecks "lookup allow-dir" 4 4 run4
    ++ lookupChecks "lookup deny-dir" 5 5 run5
    ++ lookupChecks "lookup root-dir" 6 6 run6
    ++ lookupChecks "lookup ro.txt" 7 7 run7
    ++ lookupChecks "lookup other.txt" 8 8 run8
    ++ lookupChecks "lookup backing.bin" 9 9 run9
    ++ [ checkEq "lookup binds dataNode 2" (2 : UInt64) dataNode
       , checkEq "lookup binds timesNode 3" (3 : UInt64) timesNode
       , checkEq "lookup binds allowDirNode 4" (4 : UInt64) allowDirNode
       , checkEq "lookup binds denyDirNode 5" (5 : UInt64) denyDirNode
       , checkEq "lookup binds rootDirNode 6" (6 : UInt64) rootDirNode
       , checkEq "lookup binds roNode 7" (7 : UInt64) roNode
       , checkEq "lookup binds otherNode 8" (8 : UInt64) otherNode
       , checkEq "lookup binds backingNode 9" (9 : UInt64) backingNode
       ]
    ++ okOpenChecks "open ro.txt read" run10.result (fun openOut =>
      [ checkEq "open ro.txt fh binds 1" (1 : UInt64) openOut.fh
      , checkEq "open ro.txt openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "open ro.txt backingId zero" (0 : Int32) openOut.backingId ])
    ++ outHeaderChecks "open ro.txt read" 10 (Fuse.outHeaderSize + Fuse.openOutSize) run10.result
    ++ [ checkEq "open ro.txt fh variable binds reply" (1 : UInt64) fh1
       , checkEq "open ro.txt stored handle pins snapshot"
           (some { fh := 1, nodeId := roNode, payload := .virtual roContent })
           (handleOf run10.mem 1)
       , checkEq "open ro.txt nextFh binds 2" (2 : UInt64) run10.mem.handles.nextFh ]
    ++ okOpenChecks "opendir data" run11.result (fun openOut =>
      [ checkEq "opendir data fh binds 1" (1 : UInt64) openOut.fh
      , checkEq "opendir data openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "opendir data backingId zero" (0 : Int32) openOut.backingId ])
    ++ outHeaderChecks "opendir data" 11 (Fuse.outHeaderSize + Fuse.openOutSize) run11.result
    ++ [ checkEq "opendir data fh variable binds reply" (1 : UInt64) dirFh1
       , checkEq "opendir data nextDirFh binds 2" (2 : UInt64) run11.mem.nextDirFh ]
    ++ okOpenChecks "opendir times" run12.result (fun openOut =>
      [ checkEq "opendir times fh binds 2" (2 : UInt64) openOut.fh
      , checkEq "opendir times openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "opendir times backingId zero" (0 : Int32) openOut.backingId ])
    ++ outHeaderChecks "opendir times" 12 (Fuse.outHeaderSize + Fuse.openOutSize) run12.result
    ++ [ checkEq "opendir times fh variable binds reply" (2 : UInt64) dirFh2
       , checkEq "opendir times nextDirFh binds 3" (3 : UInt64) run12.mem.nextDirFh ]
    ++ errorChecks "step 1 directory truncate refuses isdir" 13 .isdir stateS0 run13
    ++ errorChecks "step 2 backing truncate refuses rofs" 14 .rofs stateS0 run14
    ++ errorChecks "step 3 non-writable virtual truncate refuses rofs" 15 .rofs stateS0 run15
    ++ errorChecks "step 4 fattrMode unsupported notsupp" 16 .notsupp stateS0 run16
    ++ errorChecks "step 5 fattrUid unsupported notsupp" 17 .notsupp stateS0 run17
    ++ errorChecks "step 6 fattrGid unsupported notsupp" 18 .notsupp stateS0 run18
    ++ errorChecks "step 7 fattrLockowner unsupported notsupp" 19 .notsupp stateS0 run19
    ++ errorChecks "step 8 fattrKillSuidgid unsupported notsupp" 20 .notsupp stateS0 run20
    ++ errorChecks "step 9 unknown valid bit notsupp" 21 .notsupp stateS0 run21
    ++ errorChecks "step 10 size plus fattrMode notsupp precedes isdir" 22 .notsupp stateS0 run22
    ++ errorChecks "step 11 atime and atimeNow conflict inval" 23 .inval stateS0 run23
    ++ errorChecks "step 12 mtime and mtimeNow conflict inval" 24 .inval stateS0 run24
    ++ errorChecks "step 13 fattrFh mismatched node inval" 25 .inval stateS0 run25
    ++ errorChecks "step 14 fattrFh directory handle badf" 26 .badf stateS0 run26
    ++ errorChecks "step 15 fattrFh unknown handle badf" 27 .badf stateS0 run27
    ++ okAttrReplyChecks "step 16 matching fattrFh atime update" 28 run28 roStep16Attr
    ++ okAttrReplyChecks "step 17 fattrFh zero skips check" 29 run29 timesInitialAttr
    ++ [ checkEq "step 17 state unchanged" run28.mem run29.mem ]
    ++ okAttrReplyChecks "step 18 valid zero no-op" 30 run30 timesInitialAttr
    ++ [ checkEq "step 18 state unchanged" run29.mem run30.mem ]
    ++ okEmptyChecks "step 19 release fh 1" run31.result
    ++ outHeaderChecks "step 19 release fh 1" 31 Fuse.outHeaderSize run31.result
    ++ [ checkEq "step 19 release removes handle 1" (none : Option Handle)
           (handleOf run31.mem 1) ]
    ++ errorChecks "step 20 closed fattrFh badf" 32 .badf run31.mem run32
    ++ okAttrReplyChecks "step 21 explicit atime mtime" 33 run33 timesStep21Attr
    ++ okAttrReplyChecks "step 22 getattr reflects explicit timestamps" 34 run34 timesStep21Attr
    ++ [ checkEq "step 22 state unchanged" run33.mem run34.mem ]
    ++ okAttrReplyChecks "step 23 atimeNow mtimeNow shared clock" 35 run35 timesStep23Attr
    ++ okAttrReplyChecks "step 24 getattr reflects now timestamps" 36 run36 timesStep23Attr
    ++ [ checkEq "step 24 state unchanged" run35.mem run36.mem ]
    ++ okAttrReplyChecks "step 25 explicit ctime with nsec" 37 run37 timesStep25Attr
    ++ okAttrReplyChecks "step 26 getattr reflects ctime" 38 run38 timesStep25Attr
    ++ [ checkEq "step 26 state unchanged" run37.mem run38.mem ]
    ++ errorChecks "step 27 non-owner atimeNow refuses perm" 39 .perm run38.mem run39
    ++ errorChecks "step 28 non-owner mtime refuses perm" 40 .perm run39.mem run40
    ++ errorChecks "step 29 deny perm precedes owner" 41 .perm run40.mem run41
    ++ errorChecks "step 30 deny perm precedes root" 42 .perm run41.mem run42
    ++ okAttrReplyChecks "step 31 root atime on mode directory" 43 run43 rootStep31Attr
    ++ okAttrReplyChecks "step 32 allow non-owner mtimeNow mode zero" 44 run44 allowStep32Attr
    ++ okAttrReplyChecks "step 33 getattr reflects allow mtimeNow" 45 run45 allowStep32Attr
    ++ [ checkEq "step 33 state unchanged" run44.mem run45.mem ]
    ++ okAttrReplyChecks "step 34 identical explicit timestamps no-op" 46 run46 timesStep34Attr
    ++ [ checkEq "step 34 state unchanged and clock not advanced" run45.mem run46.mem ]
    ++ okAttrReplyChecks "step 35 atimeNow advances clock after no-op" 47 run47 timesStep35Attr
    ++ okAttrReplyChecks "step 36 getattr reflects final atime" 48 run48 timesStep35Attr
    ++ [ checkEq "step 36 state unchanged" run47.mem run48.mem ]
  { name := "WM4a", cases := cases }

-- WM4b -----------------------------------------------------------------------------------------

def wm4bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let nonOwnerUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0, mtime := 0,
      ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0,
      uid := 0, gid := 0, unused5 := 0 }
  let wfileAttr : NodeAttr :=
    { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let groupAttr : NodeAttr :=
    { ino := 12, size := 4, mode := 0x30, nlink := 1, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 13, size := 4, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 30, mtimeNsec := 0 }
  let allowAttr : NodeAttr :=
    { ino := 14, size := 2, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 40, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dirAttr 10 1 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "wfile"],
        kind := .virtual { version := 1, data := bytesOf [10, 20, 30, 40, 50] },
        writable := true, openPolicy := .mode, attr := wfileAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "group-w"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3, 4] },
        writable := true, openPolicy := .mode, attr := groupAttr }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "deny-w"],
        kind := .virtual { version := 1, data := bytesOf [5, 6, 7, 8] },
        writable := true, openPolicy := .deny .perm, attr := denyAttr }
    Fuse.Mem.putBaseEntry s4
      { path := ["data", "allow-w"], kind := .virtual { version := 1, data := bytesOf [9, 9] },
        writable := true, openPolicy := .allow, attr := allowAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "wfile"
  let run3 := driveRequest run2.session run2.mem req3
  let wfileNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "group-w"
  let run4 := driveRequest run3.session run3.mem req4
  let groupNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "deny-w"
  let run5 := driveRequest run4.session run4.mem req5
  let denyNode := entryNodeIdOf run5.result
  let req6 := lookupRequest 6 dataNode uid gid "allow-w"
  let run6 := driveRequest run5.session run5.mem req6
  let allowNode := entryNodeIdOf run6.result
  let req7 := openFlagsRequest 7 wfileNode 0x1 uid gid
  let run7 := driveRequest run6.session run6.mem req7
  let fh1 := openFhOf run7.result
  let req8 := setattrRequest 8 wfileNode uid gid
    { sa0 with valid := fattrSize, size := 3 }
  let run8 := driveRequest run7.session run7.mem req8
  let req9 := getattrRequest 9 wfileNode uid gid
  let run9 := driveRequest run8.session run8.mem req9
  let req10 := readRequest 10 fh1 0 16 uid gid
  let run10 := driveRequest run9.session run9.mem req10
  let req11 := setattrRequest 11 wfileNode uid gid
    { sa0 with valid := fattrSize, size := 5 }
  let run11 := driveRequest run10.session run10.mem req11
  let req12 := readRequest 12 fh1 0 16 uid gid
  let run12 := driveRequest run11.session run11.mem req12
  let req13 := getattrRequest 13 wfileNode uid gid
  let run13 := driveRequest run12.session run12.mem req13
  let req14 := setattrRequest 14 wfileNode uid gid
    { sa0 with valid := fattrSize, size := 5 }
  let run14 := driveRequest run13.session run13.mem req14
  let req15 := setattrRequest 15 wfileNode nonOwnerUid otherGid
    { sa0 with valid := fattrSize ||| fattrMtime, size := 5, mtime := 999 }
  let run15 := driveRequest run14.session run14.mem req15
  let req16 := setattrRequest 16 wfileNode uid gid
    { sa0 with valid := fattrSize ||| fattrMtime, size := 5, mtime := 777, mtimensec := 8 }
  let run16 := driveRequest run15.session run15.mem req16
  let req17 := getattrRequest 17 wfileNode uid gid
  let run17 := driveRequest run16.session run16.mem req17
  let req18 := setattrRequest 18 wfileNode nonOwnerUid otherGid
    { sa0 with valid := fattrSize ||| fattrAtime ||| fattrMtime, size := 2, atime := 500, atimensec := 5, mtime := 600, mtimensec := 6 }
  let run18 := driveRequest run17.session run17.mem req18
  let req19 := readRequest 19 fh1 0 16 uid gid
  let run19 := driveRequest run18.session run18.mem req19
  let req20 := getattrRequest 20 wfileNode uid gid
  let run20 := driveRequest run19.session run19.mem req20
  let req21 := setattrRequest 21 wfileNode uid gid
    { sa0 with valid := fattrAtimeNow ||| fattrMtimeNow }
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := getattrRequest 22 wfileNode uid gid
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := setattrRequest 23 wfileNode nonOwnerUid gid
    { sa0 with valid := fattrAtimeNow }
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := setattrRequest 24 denyNode uid gid
    { sa0 with valid := fattrAtime, atime := 700 }
  let run24 := driveRequest run23.session run23.mem req24
  let req25 := setattrRequest 25 wfileNode uid gid
    { sa0 with valid := fattrCtime, ctime := 700, ctimensec := 3 }
  let run25 := driveRequest run24.session run24.mem req25
  let req26 := getattrRequest 26 wfileNode uid gid
  let run26 := driveRequest run25.session run25.mem req26
  let req27 := setattrRequest 27 wfileNode uid gid
    { sa0 with valid := fattrSize, size := 0 }
  let run27 := driveRequest run26.session run26.mem req27
  let req28 := readRequest 28 fh1 0 16 uid gid
  let run28 := driveRequest run27.session run27.mem req28
  let req29 := setattrRequest 29 wfileNode uid gid
    { sa0 with valid := fattrSize, size := 3 }
  let run29 := driveRequest run28.session run28.mem req29
  let req30 := readRequest 30 fh1 0 16 uid gid
  let run30 := driveRequest run29.session run29.mem req30
  let req31 := getattrRequest 31 wfileNode uid gid
  let run31 := driveRequest run30.session run30.mem req31
  let req32 := setattrRequest 32 groupNode uid gid
    { sa0 with valid := fattrSize, size := 1 }
  let run32 := driveRequest run31.session run31.mem req32
  let req33 := setattrRequest 33 denyNode uid gid
    { sa0 with valid := fattrSize, size := 1 }
  let run33 := driveRequest run32.session run32.mem req33
  let req34 := setattrRequest 34 allowNode nonOwnerUid otherGid
    { sa0 with valid := fattrSize, size := 1 }
  let run34 := driveRequest run33.session run33.mem req34
  let req35 := getattrRequest 35 allowNode uid gid
  let run35 := driveRequest run34.session run34.mem req35
  let req36 := setattrRequest 36 groupNode nonOwnerUid gid
    { sa0 with valid := fattrSize, size := 2 }
  let run36 := driveRequest run35.session run35.mem req36
  let req37 := setattrRequest 37 denyNode uid gid
    { sa0 with valid := fattrSize, size := 4 }
  let run37 := driveRequest run36.session run36.mem req37
  let req38 := getattrRequest 38 wfileNode uid gid
  let run38 := driveRequest run37.session run37.mem req38
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider path
  let mkAttr (ino size atime mtime ctime : UInt64)
      (atimensec mtimensec ctimensec : UInt32) (mode nlink uid gid : UInt32) : Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := atime, mtime := mtime,
      ctime := ctime, atimensec := atimensec, mtimensec := mtimensec,
      ctimensec := ctimensec, mode := mode, nlink := nlink, uid := uid, gid := gid,
      rdev := 0, blksize := 4096, flags := 0 }
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh
    ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let dataStateChecks (label : String) (unique : UInt64) (expectedBytes : ByteArray)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expectedBytes bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expectedBytes.size) run.result
    ++ stateChecks label expected run
  let okAttrReplyChecks (label : String) (unique : UInt64) (run : KernelRun)
      (expectedAttr : Fuse.Attr) : List CheckCase :=
    okAttrChecks label run.result (fun out =>
      [ checkEq s!"{label} attrValid zero" (0 : UInt64) out.attrValid
      , checkEq s!"{label} attrValidNsec zero" (0 : UInt32) out.attrValidNsec
      , checkEq s!"{label} dummy zero" (0 : UInt32) out.dummy
      , checkEq s!"{label} attr binds expected" expectedAttr out.attr
      ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.attrOutSize) run.result
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      [ checkEq s!"{label} provider entry binds expected" expected entry
      , checkEq s!"{label} entry kind binds expected kind" expected.kind entry.kind
      , checkEq s!"{label} entry attr binds expected attr" expected.attr entry.attr ]
      ++ (match entry.kind with
          | .virtual content =>
            [ checkEq s!"{label} content size binds attr size" content.size entry.attr.size
            , checkEq s!"{label} content size binds data length"
                (UInt64.ofNat content.data.size) content.size ]
          | _ => [ failCase s!"{label} entry kind" "expected virtual entry" ])
    | none =>
      [ failCase s!"{label} provider entry" s!"expected some {repr expected}, observed none" ]
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let attrStep8 := mkAttr 3 3 0 1 1 0 0 0 0x81b6 1 1000 2000
  let attrStep11 := mkAttr 3 5 0 2 2 0 0 0 0x81b6 1 1000 2000
  let attrStep16 := mkAttr 3 5 0 777 2 0 8 0 0x81b6 1 1000 2000
  let attrStep18 := mkAttr 3 2 500 600 4 5 6 0 0x81b6 1 1000 2000
  let attrStep21 := mkAttr 3 2 5 5 4 0 0 0 0x81b6 1 1000 2000
  let attrStep25 := mkAttr 3 2 5 5 700 0 0 3 0x81b6 1 1000 2000
  let attrStep27 := mkAttr 3 0 5 7 7 0 0 0 0x81b6 1 1000 2000
  let attrStep29 := mkAttr 3 3 5 8 8 0 0 0 0x81b6 1 1000 2000
  let attrStep34 := mkAttr 6 1 0 9 9 0 0 0 0x8000 1 1000 2000
  let attrStep36 := mkAttr 4 2 0 10 10 0 0 0 0x8030 1 1000 2000
  let entryWfileV2 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 2, data := bytesOf [10, 20, 30] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 3, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 } }
  let entryWfileV3 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 3, data := bytesOf [10, 20, 30, 0, 0] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 } }
  let entryWfileV3Mtime : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 3, data := bytesOf [10, 20, 30, 0, 0] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 5, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 777, mtimeNsec := 8, atime := 0, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 } }
  let entryWfileV4Step11 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 4, data := bytesOf [10, 20] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 2, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 600, mtimeNsec := 6, atime := 500, atimeNsec := 5, ctime := 4,
          ctimeNsec := 0 } }
  let entryWfileV4Step14 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 4, data := bytesOf [10, 20] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 2, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 5, mtimeNsec := 0, atime := 5, atimeNsec := 0, ctime := 4,
          ctimeNsec := 0 } }
  let entryWfileV4Step18 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 4, data := bytesOf [10, 20] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 2, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 5, mtimeNsec := 0, atime := 5, atimeNsec := 0, ctime := 700,
          ctimeNsec := 3 } }
  let entryWfileV5 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 5, data := emptyBytes }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 0, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 7, mtimeNsec := 0, atime := 5, atimeNsec := 0, ctime := 7,
          ctimeNsec := 0 } }
  let entryWfileV6 : Provider.Entry :=
    { path := ["data", "wfile"],
      kind := .virtual { version := 6, data := bytesOf [0, 0, 0] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 11, size := 3, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
          mtime := 8, mtimeNsec := 0, atime := 5, atimeNsec := 0, ctime := 8,
          ctimeNsec := 0 } }
  let entryAllowV2 : Provider.Entry :=
    { path := ["data", "allow-w"],
      kind := .virtual { version := 2, data := bytesOf [9] }, writable := true,
      openPolicy := .allow,
      attr :=
        { ino := 14, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
          mtime := 9, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 9,
          ctimeNsec := 0 } }
  let entryGroupV2 : Provider.Entry :=
    { path := ["data", "group-w"],
      kind := .virtual { version := 2, data := bytesOf [1, 2] }, writable := true,
      openPolicy := .mode,
      attr :=
        { ino := 12, size := 2, mode := 0x30, nlink := 1, uid := 1000, gid := 2000,
          mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 10,
          ctimeNsec := 0 } }
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    ++ run17.checks ++ run18.checks ++ run19.checks ++ run20.checks ++ run21.checks
    ++ run22.checks ++ run23.checks ++ run24.checks ++ run25.checks ++ run26.checks
    ++ run27.checks ++ run28.checks ++ run29.checks ++ run30.checks ++ run31.checks
    ++ run32.checks ++ run33.checks ++ run34.checks ++ run35.checks ++ run36.checks
    ++ run37.checks ++ run38.checks
  let cases : List CheckCase := runChecks ++
    lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup wfile" 3 3 run3
    ++ lookupChecks "lookup group-w" 4 4 run4
    ++ lookupChecks "lookup deny-w" 5 5 run5
    ++ lookupChecks "lookup allow-w" 6 6 run6
    ++ [ checkEq "lookup binds dataNode 2" (2 : UInt64) dataNode
       , checkEq "lookup binds wfileNode 3" (3 : UInt64) wfileNode
       , checkEq "lookup binds groupNode 4" (4 : UInt64) groupNode
       , checkEq "lookup binds denyNode 5" (5 : UInt64) denyNode
       , checkEq "lookup binds allowNode 6" (6 : UInt64) allowNode
       , checkEq "after lookups nextNodeId binds 7" (7 : UInt64) run6.mem.nextNodeId
       , checkEq "after lookups nextFh binds 1" (1 : UInt64) run6.mem.handles.nextFh
       , checkEq "after lookups clock binds 0" (0 : UInt64) run6.mem.clock ]
    ++ okOpenChecks "setup write open wfile" run7.result (fun openOut =>
      [ checkEq "setup open fh binds 1" (1 : UInt64) openOut.fh
      , checkEq "setup open openFlags zero" (0 : UInt32) openOut.openFlags
      , checkEq "setup open backingId zero" (0 : Int32) openOut.backingId ])
    ++ outHeaderChecks "setup write open wfile" 7 (Fuse.outHeaderSize + Fuse.openOutSize)
        run7.result
    ++ [ checkEq "setup open fh variable binds reply" (1 : UInt64) fh1
       , checkEq "setup open stored handle writableVirtual false"
           (some { fh := 1, nodeId := wfileNode, payload := .writableVirtual false })
           (handleOf run7.mem 1)
       , checkEq "setup open nextFh binds 2" (2 : UInt64) run7.mem.handles.nextFh
       , checkEq "setup open provider unchanged" run6.mem.provider run7.mem.provider
       , checkEq "setup open clock binds 0" (0 : UInt64) run7.mem.clock ]
    ++ okAttrReplyChecks "step 1 truncate to 3" 8 run8 attrStep8
    ++ entryChecks "step 1 wfile entry" entryWfileV2 run8.mem
    ++ [ checkEq "step 1 clock binds 1" (1 : UInt64) run8.mem.clock
       , checkEq "step 1 handles unchanged" run7.mem.handles run8.mem.handles ]
    ++ okAttrReplyChecks "step 2 getattr after truncate" 9 run9 attrStep8
    ++ stateChecks "step 2 getattr unchanged" run8.mem run9
    ++ dataStateChecks "step 3 read live truncated content" 10 (bytesOf [10, 20, 30])
        run9.mem run10
    ++ okAttrReplyChecks "step 4 zero-extend to 5" 11 run11 attrStep11
    ++ entryChecks "step 4 wfile entry" entryWfileV3 run11.mem
    ++ [ checkEq "step 4 clock binds 2" (2 : UInt64) run11.mem.clock
       , checkEq "step 4 handles unchanged" run10.mem.handles run11.mem.handles ]
    ++ dataStateChecks "step 5 read zero-extended content" 12
        (bytesOf [10, 20, 30, 0, 0]) run11.mem run12
    ++ okAttrReplyChecks "step 6 getattr after extend" 13 run13 attrStep11
    ++ stateChecks "step 6 getattr unchanged" run12.mem run13
    ++ okAttrReplyChecks "step 7 equal-size no-op" 14 run14 attrStep11
    ++ stateChecks "step 7 equal-size state unchanged" run13.mem run14
    ++ errorStateChecks "step 8 equal-size non-owner timestamp refuses perm" 15 .perm
        run14.mem run15
    ++ okAttrReplyChecks "step 9 equal-size owner mtime update" 16 run16 attrStep16
    ++ entryChecks "step 9 wfile entry stays version 3" entryWfileV3Mtime run16.mem
    ++ [ checkEq "step 9 clock binds 3" (3 : UInt64) run16.mem.clock
       , checkEq "step 9 handles unchanged" run15.mem.handles run16.mem.handles ]
    ++ okAttrReplyChecks "step 10 getattr reflects mtime" 17 run17 attrStep16
    ++ stateChecks "step 10 getattr unchanged" run16.mem run17
    ++ okAttrReplyChecks "step 11 combined size change non-owner timestamps" 18 run18
        attrStep18
    ++ entryChecks "step 11 wfile entry version 4" entryWfileV4Step11 run18.mem
    ++ [ checkEq "step 11 clock binds 4" (4 : UInt64) run18.mem.clock
       , checkEq "step 11 handles unchanged" run17.mem.handles run18.mem.handles ]
    ++ dataStateChecks "step 12 read truncated to 2" 19 (bytesOf [10, 20]) run18.mem run19
    ++ okAttrReplyChecks "step 13 getattr reflects combined update" 20 run20 attrStep18
    ++ stateChecks "step 13 getattr unchanged" run19.mem run20
    ++ okAttrReplyChecks "step 14 atimeNow mtimeNow" 21 run21 attrStep21
    ++ entryChecks "step 14 wfile entry version 4 unchanged" entryWfileV4Step14 run21.mem
    ++ [ checkEq "step 14 clock binds 5" (5 : UInt64) run21.mem.clock
       , checkEq "step 14 handles unchanged" run20.mem.handles run21.mem.handles ]
    ++ okAttrReplyChecks "step 15 getattr reflects now timestamps" 22 run22 attrStep21
    ++ stateChecks "step 15 getattr unchanged" run21.mem run22
    ++ errorStateChecks "step 16 non-owner timestamp-only refuses perm" 23 .perm
        run22.mem run23
    ++ errorStateChecks "step 17 deny perm timestamp-only refuses perm" 24 .perm
        run23.mem run24
    ++ okAttrReplyChecks "step 18 explicit ctime" 25 run25 attrStep25
    ++ entryChecks "step 18 wfile entry version 4 ctime" entryWfileV4Step18 run25.mem
    ++ [ checkEq "step 18 clock binds 6" (6 : UInt64) run25.mem.clock
       , checkEq "step 18 handles unchanged" run24.mem.handles run25.mem.handles ]
    ++ okAttrReplyChecks "step 19 getattr reflects ctime" 26 run26 attrStep25
    ++ stateChecks "step 19 getattr unchanged" run25.mem run26
    ++ okAttrReplyChecks "step 20 truncate to zero" 27 run27 attrStep27
    ++ entryChecks "step 20 wfile entry version 5 empty" entryWfileV5 run27.mem
    ++ [ checkEq "step 20 clock binds 7" (7 : UInt64) run27.mem.clock
       , checkEq "step 20 handles unchanged" run26.mem.handles run27.mem.handles ]
    ++ dataStateChecks "step 21 read empty content" 28 emptyBytes run27.mem run28
    ++ okAttrReplyChecks "step 22 zero-extend to 3" 29 run29 attrStep29
    ++ entryChecks "step 22 wfile entry version 6 zeros" entryWfileV6 run29.mem
    ++ [ checkEq "step 22 clock binds 8" (8 : UInt64) run29.mem.clock
       , checkEq "step 22 handles unchanged" run28.mem.handles run29.mem.handles ]
    ++ dataStateChecks "step 23 read zero-filled content" 30 (bytesOf [0, 0, 0])
        run29.mem run30
    ++ okAttrReplyChecks "step 24 getattr after zero-extend" 31 run31 attrStep29
    ++ stateChecks "step 24 getattr unchanged" run30.mem run31
    ++ errorStateChecks "step 25 owner write bit absent acces" 32 .acces run31.mem run32
    ++ errorStateChecks "step 26 deny perm truncate refuses perm" 33 .perm run32.mem run33
    ++ okAttrReplyChecks "step 27 allow non-owner truncate" 34 run34 attrStep34
    ++ entryChecks "step 27 allow-w entry version 2" entryAllowV2 run34.mem
    ++ [ checkEq "step 27 clock binds 9" (9 : UInt64) run34.mem.clock
       , checkEq "step 27 handles unchanged" run33.mem.handles run34.mem.handles ]
    ++ okAttrReplyChecks "step 28 getattr allow-w" 35 run35 attrStep34
    ++ stateChecks "step 28 getattr unchanged" run34.mem run35
    ++ okAttrReplyChecks "step 29 group write bit grants truncate" 36 run36 attrStep36
    ++ entryChecks "step 29 group-w entry version 2" entryGroupV2 run36.mem
    ++ [ checkEq "step 29 clock binds 10" (10 : UInt64) run36.mem.clock
       , checkEq "step 29 handles unchanged" run35.mem.handles run36.mem.handles ]
    ++ errorStateChecks "step 30 equal-size deny-w still validates policy" 37 .perm
        run36.mem run37
    ++ okAttrReplyChecks "step 31 getattr wfile unchanged" 38 run38 attrStep29
    ++ stateChecks "step 31 getattr unchanged" run37.mem run38
  { name := "WM4b", cases := cases }

-- WM5–WM6 request helpers ------------------------------------------------------------------------

def createRequest (unique nodeid : UInt64) (uid gid flags mode umask : UInt32)
    (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .create { flags := flags, mode := mode, umask := umask, openFlags := 0 } name }

def mkdirRequest (unique nodeid : UInt64) (uid gid mode umask : UInt32)
    (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .mkdir { mode := mode, umask := umask } name }

def unlinkRequest (unique nodeid : UInt64) (uid gid : UInt32) (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid, body := .unlink name }

def rmdirRequest (unique nodeid : UInt64) (uid gid : UInt32) (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid, body := .rmdir name }

def renameRequest (unique nodeid newdir : UInt64) (uid gid : UInt32)
    (oldname newname : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .rename { newdir := newdir } oldname newname }

def rename2Request (unique nodeid newdir : UInt64) (uid gid flags : UInt32)
    (oldname newname : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := .rename2 { newdir := newdir, flags := flags, padding := 0 } oldname newname }

-- WM5a ------------------------------------------------------------------------------------------

def wm5aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let createRequest (unique nodeid : UInt64) (uid gid flags mode umask : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := .create { flags := flags, mode := mode, umask := umask, openFlags := 0 } name }
  let mkdirRequest (unique nodeid : UInt64) (uid gid mode umask : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := .mkdir { mode := mode, umask := umask } name }
  let unlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid, body := .unlink name }
  let rmdirRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid, body := .rmdir name }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let allowAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 12, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 3, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 13, size := 3, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 4, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, openPolicy := .mode, attr := dataAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "allow-dir"], kind := .directory, openPolicy := .allow,
        attr := allowAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "deny-dir"], kind := .directory, openPolicy := .deny .perm,
        attr := denyAttr }
    Fuse.Mem.putBaseEntry s3
      { path := ["data", "file.txt"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3] },
        openPolicy := .mode, attr := fileAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "allow-dir"
  let run3 := driveRequest run2.session run2.mem req3
  let allowNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "deny-dir"
  let run4 := driveRequest run3.session run3.mem req4
  let denyNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "file.txt"
  let run5 := driveRequest run4.session run4.mem req5
  let fileNode := entryNodeIdOf run5.result
  let s5 := run5.mem
  let req1 := createRequest 10 999 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step1 := driveRequest run5.session s5 req1
  let req2s := mkdirRequest 11 999 uid gid 0x1ed 0 "d".toUTF8
  let step2 := driveRequest step1.session step1.mem req2s
  let req3s := unlinkRequest 12 999 uid gid "x".toUTF8
  let step3 := driveRequest step2.session step2.mem req3s
  let req4s := rmdirRequest 13 999 uid gid "d".toUTF8
  let step4 := driveRequest step3.session step3.mem req4s
  let req5s := createRequest 14 5 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step5 := driveRequest step4.session step4.mem req5s
  let req6s := mkdirRequest 15 5 uid gid 0x1ed 0 "d".toUTF8
  let step6 := driveRequest step5.session step5.mem req6s
  let req7s := unlinkRequest 16 5 uid gid "file.txt".toUTF8
  let step7 := driveRequest step6.session step6.mem req7s
  let req8s := rmdirRequest 17 5 uid gid "d".toUTF8
  let step8 := driveRequest step7.session step7.mem req8s
  let req9s := createRequest 18 2 uid gid 0x41 0x81b6 0x12 "new.txt".toUTF8
  let step9 := driveRequest step8.session step8.mem req9s
  let req10s := mkdirRequest 19 2 uid gid 0x1ff 0x12 "sub".toUTF8
  let step10 := driveRequest step9.session step9.mem req10s
  let req11s := unlinkRequest 20 2 uid gid "file.txt".toUTF8
  let step11 := driveRequest step10.session step10.mem req11s
  let req12s := rmdirRequest 21 2 uid gid "allow-dir".toUTF8
  let step12 := driveRequest step11.session step11.mem req12s
  let req13s := createRequest 22 3 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step13 := driveRequest step12.session step12.mem req13s
  let req14s := mkdirRequest 23 3 uid gid 0x1ed 0 "d".toUTF8
  let step14 := driveRequest step13.session step13.mem req14s
  let req15s := createRequest 24 4 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step15 := driveRequest step14.session step14.mem req15s
  let req16s := unlinkRequest 25 4 uid gid "x".toUTF8
  let step16 := driveRequest step15.session step15.mem req16s
  let req17s := createRequest 26 2 uid gid 0x41 0x1b6 0 "a/b".toUTF8
  let step17 := driveRequest step16.session step16.mem req17s
  let req18s := mkdirRequest 27 2 uid gid 0x1ed 0 "a/b".toUTF8
  let step18 := driveRequest step17.session step17.mem req18s
  let req19s := createRequest 28 2 uid gid 0x41 0x1b6 0 ".".toUTF8
  let step19 := driveRequest step18.session step18.mem req19s
  let req20s := createRequest 29 2 uid gid 0x41 0x1b6 0 ".metadata.json".toUTF8
  let step20 := driveRequest step19.session step19.mem req20s
  let req21s := mkdirRequest 30 2 uid gid 0x1ed 0 ".metadata.json".toUTF8
  let step21 := driveRequest step20.session step20.mem req21s
  let req22s := unlinkRequest 31 2 uid gid ".metadata.json".toUTF8
  let step22 := driveRequest step21.session step21.mem req22s
  let req23s := rmdirRequest 32 2 uid gid ".metadata.json".toUTF8
  let step23 := driveRequest step22.session step22.mem req23s
  let req24s := createRequest 33 1 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step24 := driveRequest step23.session step23.mem req24s
  let req25s := mkdirRequest 34 1 uid gid 0x1ed 0 "d".toUTF8
  let step25 := driveRequest step24.session step24.mem req25s
  let req26s := unlinkRequest 35 1 uid gid "data".toUTF8
  let step26 := driveRequest step25.session step25.mem req26s
  let req27s := rmdirRequest 36 1 uid gid "data".toUTF8
  let step27 := driveRequest step26.session step26.mem req27s
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state equals setup" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let listEqCase (label : String) (expected : List Provider.DirEntry)
      (result : Except Errno (List Provider.DirEntry)) : CheckCase :=
    match result with
    | .ok entries => checkEq label expected entries
    | .error errno =>
      failCase label s!"expected ok {repr expected}, observed error {repr errno}"
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks ++ step12.checks ++ step13.checks ++ step14.checks ++ step15.checks
    ++ step16.checks ++ step17.checks ++ step18.checks ++ step19.checks ++ step20.checks
    ++ step21.checks ++ step22.checks ++ step23.checks ++ step24.checks ++ step25.checks
    ++ step26.checks ++ step27.checks
  let scope : Provider.UserScope := { uid := 1000, gid := 2000 }
  let resolution : Provider.Resolution :=
    .found { kind := .directory, attr := dataAttr, openPolicy := .mode } .none
  let listing : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "allow-dir", kind := .directory }
    , { name := "deny-dir", kind := .directory }
    , { name := "file.txt", kind := .virtual }
    ]
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup allow-dir" 3 3 run3
    ++ lookupChecks "lookup deny-dir" 4 4 run4
    ++ lookupChecks "lookup file.txt" 5 5 run5
    ++ [ checkEq "lookup binds dataNode 2" (2 : UInt64) dataNode
       , checkEq "lookup binds allowNode 3" (3 : UInt64) allowNode
       , checkEq "lookup binds denyNode 4" (4 : UInt64) denyNode
       , checkEq "lookup binds fileNode 5" (5 : UInt64) fileNode
       , checkEq "setup nextNodeId binds 6" (6 : NodeId) s5.nextNodeId
       , checkEq "setup nextFh binds 1" (1 : UInt64) s5.handles.nextFh
       , checkEq "setup nextDirFh binds 1" (1 : UInt64) s5.nextDirFh ]
    ++ errorStateChecks "step 1 create missing parent noent" 10 .noent s5 step1
    ++ errorStateChecks "step 2 mkdir missing parent noent" 11 .noent s5 step2
    ++ errorStateChecks "step 3 unlink missing parent noent" 12 .noent s5 step3
    ++ errorStateChecks "step 4 rmdir missing parent noent" 13 .noent s5 step4
    ++ errorStateChecks "step 5 create non-directory parent notdir" 14 .notdir s5 step5
    ++ errorStateChecks "step 6 mkdir non-directory parent notdir" 15 .notdir s5 step6
    ++ errorStateChecks "step 7 unlink non-directory parent notdir" 16 .notdir s5 step7
    ++ errorStateChecks "step 8 rmdir non-directory parent notdir" 17 .notdir s5 step8
    ++ errorStateChecks "step 9 create non-writable parent rofs" 18 .rofs s5 step9
    ++ errorStateChecks "step 10 mkdir non-writable parent rofs" 19 .rofs s5 step10
    ++ errorStateChecks "step 11 unlink non-writable parent rofs" 20 .rofs s5 step11
    ++ errorStateChecks "step 12 rmdir non-writable parent rofs" 21 .rofs s5 step12
    ++ errorStateChecks "step 13 create allow non-writable rofs" 22 .rofs s5 step13
    ++ errorStateChecks "step 14 mkdir allow non-writable rofs" 23 .rofs s5 step14
    ++ errorStateChecks "step 15 create deny non-writable rofs" 24 .rofs s5 step15
    ++ errorStateChecks "step 16 unlink deny non-writable rofs" 25 .rofs s5 step16
    ++ errorStateChecks "step 17 create slash name rofs" 26 .rofs s5 step17
    ++ errorStateChecks "step 18 mkdir slash name rofs" 27 .rofs s5 step18
    ++ errorStateChecks "step 19 create dot name rofs" 28 .rofs s5 step19
    ++ errorStateChecks "step 20 create reserved name rofs" 29 .rofs s5 step20
    ++ errorStateChecks "step 21 mkdir reserved name rofs" 30 .rofs s5 step21
    ++ errorStateChecks "step 22 unlink reserved name rofs" 31 .rofs s5 step22
    ++ errorStateChecks "step 23 rmdir reserved name rofs" 32 .rofs s5 step23
    ++ errorStateChecks "step 24 create root parent rofs" 33 .rofs s5 step24
    ++ errorStateChecks "step 25 mkdir root parent rofs" 34 .rofs s5 step25
    ++ errorStateChecks "step 26 unlink root parent rofs" 35 .rofs s5 step26
    ++ errorStateChecks "step 27 rmdir root parent rofs" 36 .rofs s5 step27
    ++ [ checkEq "setup resolve data binds directory target" resolution
           (Fuse.Provider.resolve s5.provider scope ["data"])
       , listEqCase "setup list data sorted unchanged listing" listing
           (Fuse.Provider.list s5.provider ["data"])
       , checkEq "setup nodeId binds file.txt node 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? s5 ["data", "file.txt"]) ]
  { name := "WM5a", cases := cases }

-- WM6a ------------------------------------------------------------------------------------------

def wm6aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let renameRequest (unique nodeid newdir : UInt64) (uid gid : UInt32)
      (oldname newname : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := .rename { newdir := newdir } oldname newname }
  let rename2Request (unique nodeid newdir : UInt64) (uid gid flags : UInt32)
      (oldname newname : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := .rename2 { newdir := newdir, flags := flags, padding := 0 } oldname newname }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let allowAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 12, size := 1, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 3, mtimeNsec := 0 }
  let otherAttr : NodeAttr :=
    { ino := 13, size := 1, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := 4, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, openPolicy := .mode, attr := dataAttr }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "allow"], kind := .directory, openPolicy := .allow,
        attr := allowAttr }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "file.txt"],
        kind := .virtual { version := 1, data := bytesOf [1] },
        openPolicy := .mode, attr := fileAttr }
    Fuse.Mem.putBaseEntry s3
      { path := ["data", "other.txt"],
        kind := .virtual { version := 1, data := bytesOf [2] },
        openPolicy := .mode, attr := otherAttr }
  let initRun := driveInit (initRequest 1)
  let req2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state req2
  let dataNode := entryNodeIdOf run2.result
  let req3 := lookupRequest 3 dataNode uid gid "allow"
  let run3 := driveRequest run2.session run2.mem req3
  let allowNode := entryNodeIdOf run3.result
  let req4 := lookupRequest 4 dataNode uid gid "file.txt"
  let run4 := driveRequest run3.session run3.mem req4
  let fileNode := entryNodeIdOf run4.result
  let req5 := lookupRequest 5 dataNode uid gid "other.txt"
  let run5 := driveRequest run4.session run4.mem req5
  let otherNode := entryNodeIdOf run5.result
  let s5 := run5.mem
  let req10 := renameRequest 10 999 2 uid gid "file.txt".toUTF8 "moved.txt".toUTF8
  let step1 := driveRequest run5.session s5 req10
  let req11 := renameRequest 11 2 999 uid gid "file.txt".toUTF8 "moved.txt".toUTF8
  let step2 := driveRequest step1.session step1.mem req11
  let req12 := rename2Request 12 999 2 uid gid 0 "file.txt".toUTF8 "moved.txt".toUTF8
  let step3 := driveRequest step2.session step2.mem req12
  let req13 := rename2Request 13 2 999 uid gid 1 "file.txt".toUTF8 "moved.txt".toUTF8
  let step4 := driveRequest step3.session step3.mem req13
  let req14 := renameRequest 14 4 2 uid gid "x".toUTF8 "y".toUTF8
  let step5 := driveRequest step4.session step4.mem req14
  let req15 := renameRequest 15 2 4 uid gid "file.txt".toUTF8 "y".toUTF8
  let step6 := driveRequest step5.session step5.mem req15
  let req16 := rename2Request 16 4 2 uid gid 0 "x".toUTF8 "y".toUTF8
  let step7 := driveRequest step6.session step6.mem req16
  let req17 := rename2Request 17 2 4 uid gid 0 "file.txt".toUTF8 "y".toUTF8
  let step8 := driveRequest step7.session step7.mem req17
  let req18 := renameRequest 18 2 2 uid gid "file.txt".toUTF8 "moved.txt".toUTF8
  let step9 := driveRequest step8.session step8.mem req18
  let req19 := renameRequest 19 2 3 uid gid "file.txt".toUTF8 "moved.txt".toUTF8
  let step10 := driveRequest step9.session step9.mem req19
  let req20 := rename2Request 20 2 2 uid gid 1 "file.txt".toUTF8 "moved.txt".toUTF8
  let step11 := driveRequest step10.session step10.mem req20
  let req21 := rename2Request 21 2 2 uid gid 2 "file.txt".toUTF8 "moved.txt".toUTF8
  let step12 := driveRequest step11.session step11.mem req21
  let req22 := renameRequest 22 3 2 uid gid "file.txt".toUTF8 "moved.txt".toUTF8
  let step13 := driveRequest step12.session step12.mem req22
  let req23 := renameRequest 23 2 2 uid gid ".metadata.json".toUTF8 "moved.txt".toUTF8
  let step14 := driveRequest step13.session step13.mem req23
  let req24 := renameRequest 24 2 2 uid gid "file.txt".toUTF8 ".metadata.json".toUTF8
  let step15 := driveRequest step14.session step14.mem req24
  let req25 := renameRequest 25 2 2 uid gid "missing.txt".toUTF8 "moved.txt".toUTF8
  let step16 := driveRequest step15.session step15.mem req25
  let req26 := renameRequest 26 2 2 uid gid "a/b".toUTF8 "moved.txt".toUTF8
  let step17 := driveRequest step16.session step16.mem req26
  let req27 := renameRequest 27 2 2 uid gid "file.txt".toUTF8 "a/b".toUTF8
  let step18 := driveRequest step17.session step17.mem req27
  let req28 := rename2Request 28 2 3 uid gid 0 "file.txt".toUTF8 "moved.txt".toUTF8
  let step19 := driveRequest step18.session step18.mem req28
  let req29 := rename2Request 29 3 2 uid gid 0 "file.txt".toUTF8 "moved.txt".toUTF8
  let step20 := driveRequest step19.session step19.mem req29
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state equals setup" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let listEqCase (label : String) (expected : List Provider.DirEntry)
      (result : Except Errno (List Provider.DirEntry)) : CheckCase :=
    match result with
    | .ok entries => checkEq label expected entries
    | .error errno =>
      failCase label s!"expected ok {repr expected}, observed error {repr errno}"
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks ++ step12.checks ++ step13.checks ++ step14.checks ++ step15.checks
    ++ step16.checks ++ step17.checks ++ step18.checks ++ step19.checks ++ step20.checks
  let scope : Provider.UserScope := { uid := 1000, gid := 2000 }
  let resolution : Provider.Resolution :=
    .found
      { kind := .virtual { version := 1, data := bytesOf [1] },
        attr := fileAttr, openPolicy := .mode }
      .none
  let listing : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "allow", kind := .directory }
    , { name := "file.txt", kind := .virtual }
    , { name := "other.txt", kind := .virtual }
    ]
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup allow" 3 3 run3
    ++ lookupChecks "lookup file.txt" 4 4 run4
    ++ lookupChecks "lookup other.txt" 5 5 run5
    ++ [ checkEq "lookup binds dataNode 2" (2 : UInt64) dataNode
       , checkEq "lookup binds allowNode 3" (3 : UInt64) allowNode
       , checkEq "lookup binds fileNode 4" (4 : UInt64) fileNode
       , checkEq "lookup binds otherNode 5" (5 : UInt64) otherNode
       , checkEq "setup nextNodeId binds 6" (6 : NodeId) s5.nextNodeId
       , checkEq "setup nextFh binds 1" (1 : UInt64) s5.handles.nextFh ]
    ++ errorStateChecks "step 1 rename missing old parent noent" 10 .noent s5 step1
    ++ errorStateChecks "step 2 rename missing new parent noent" 11 .noent s5 step2
    ++ errorStateChecks "step 3 rename2 missing old parent noent" 12 .noent s5 step3
    ++ errorStateChecks "step 4 rename2 missing new parent noent" 13 .noent s5 step4
    ++ errorStateChecks "step 5 rename non-directory old parent notdir" 14 .notdir s5 step5
    ++ errorStateChecks "step 6 rename non-directory new parent notdir" 15 .notdir s5 step6
    ++ errorStateChecks "step 7 rename2 non-directory old parent notdir" 16 .notdir s5 step7
    ++ errorStateChecks "step 8 rename2 non-directory new parent notdir" 17 .notdir s5 step8
    ++ errorStateChecks "step 9 rename non-writable parent rofs" 18 .rofs s5 step9
    ++ errorStateChecks "step 10 rename allow non-writable parent rofs" 19 .rofs s5 step10
    ++ errorStateChecks "step 11 rename2 flags 1 non-writable rofs" 20 .rofs s5 step11
    ++ errorStateChecks "step 12 rename2 flags 2 non-writable rofs" 21 .rofs s5 step12
    ++ errorStateChecks "step 13 rename allow old parent rofs" 22 .rofs s5 step13
    ++ errorStateChecks "step 14 rename reserved old name rofs" 23 .rofs s5 step14
    ++ errorStateChecks "step 15 rename reserved new name rofs" 24 .rofs s5 step15
    ++ errorStateChecks "step 16 rename missing source on ro parent rofs" 25 .rofs s5 step16
    ++ errorStateChecks "step 17 rename invalid old name rofs" 26 .rofs s5 step17
    ++ errorStateChecks "step 18 rename invalid new name rofs" 27 .rofs s5 step18
    ++ errorStateChecks "step 19 rename2 non-writable old parent rofs" 28 .rofs s5 step19
    ++ errorStateChecks "step 20 rename2 allow old parent rofs" 29 .rofs s5 step20
    ++ [ checkEq "setup resolve file.txt binds virtual target" resolution
           (Fuse.Provider.resolve s5.provider scope ["data", "file.txt"])
       , listEqCase "setup list data sorted unchanged listing" listing
           (Fuse.Provider.list s5.provider ["data"])
       , checkEq "setup nodeId binds file.txt node 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? s5 ["data", "file.txt"]) ]
  { name := "WM6a", cases := cases }

-- WM5b ------------------------------------------------------------------------------------------

def wm5bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let owner : Provider.UserScope := { uid := 1000, gid := 2000 }
  let other : Provider.UserScope := { uid := 1500, gid := 3000 }
  let dirAttrW (ino mtime : UInt64) : NodeAttr :=
    { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let fileAttrW (ino size mtime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let createdDirAttr (ino clock : UInt64) : NodeAttr :=
    { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := clock, mtimeNsec := 0, atime := clock, atimeNsec := 0, ctime := clock,
      ctimeNsec := 0 }
  let createdFileAttr (ino : UInt64) (mode : UInt32) (clock : UInt64) : NodeAttr :=
    { ino := ino, size := 0, mode := mode, nlink := 1, uid := 1000, gid := 2000,
      mtime := clock, mtimeNsec := 0, atime := clock, atimeNsec := 0, ctime := clock,
      ctimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := [], kind := .directory, writable := true, openPolicy := .mode,
        attr := dirAttrW 1 0 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data"], kind := .directory, writable := true, openPolicy := .mode,
        attr := dirAttrW 10 1 }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "sub"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrW 11 2 }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "meta-dir"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrW 12 3 }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "filled"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrW 13 4 }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "filled", "child.txt"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3] }, writable := true,
        openPolicy := .mode, attr := fileAttrW 14 3 5 }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "other"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrW 15 6 }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "other", "deep.txt"],
        kind := .virtual { version := 1, data := bytesOf [9] }, writable := true,
        openPolicy := .mode, attr := fileAttrW 16 1 7 }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "deny-dir"], kind := .directory, writable := true,
        openPolicy := .deny .perm, attr := dirAttrW 17 8 }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "noexec-dir"], kind := .directory, writable := true,
        openPolicy := .mode, attr := { dirAttrW 18 9 with mode := 0x180 } }
    let s11 := Fuse.Mem.putRemap s10 { source := ["root-alias"], target := [] }
    let s12 := Fuse.Mem.putMetadata s11 owner ["data", "sub"]
      { version := 1, entries := [("a", "b")] }
    let s13 := Fuse.Mem.putMetadata s12 owner ["data", "meta-dir"]
      { version := 2, entries := [("c", "d")] }
    let s14 := Fuse.Mem.putMetadata s13 owner ["data", "meta-dir", "nested"]
      { version := 3, entries := [("e", "f")] }
    let s15 := Fuse.Mem.putMetadata s14 owner ["data", "other"]
      { version := 4, entries := [("g", "h")] }
    let s16 := Fuse.Mem.markCached s15 owner ["data", "new.txt"] 0
    let s17 := Fuse.Mem.markCached s16 other ["data", "new.txt"] 0
    let s18 := Fuse.Mem.markCached s17 owner ["data", "keep"] 0
    let s19 := Fuse.Mem.markCached s18 owner ["data", "sub"] 0
    let s20 := Fuse.Mem.markCached s19 other ["data", "sub"] 0
    let s21 := Fuse.Mem.markCached s20 owner ["data", "sub", "deep"] 0
    let s22 := Fuse.Mem.markCached s21 owner ["data", "sub", "nested", "deep"] 0
    let s23 := Fuse.Mem.markCached s22 owner ["data", "meta-dir"] 0
    let s24 := Fuse.Mem.markCached s23 owner ["data", "meta-dir", "nested"] 0
    let s25 := Fuse.Mem.markCached s24 owner ["data", "sub-keep"] 0
    Fuse.Mem.markCached s25 owner ["data", "meta-keep"] 0
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 2 uid gid "sub"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let lk4 := lookupRequest 4 2 uid gid "meta-dir"
  let run4 := driveRequest run3.session run3.mem lk4
  let node4 := entryNodeIdOf run4.result
  let lk5 := lookupRequest 5 2 uid gid "filled"
  let run5 := driveRequest run4.session run4.mem lk5
  let node5 := entryNodeIdOf run5.result
  let lk6 := lookupRequest 6 5 uid gid "child.txt"
  let run6 := driveRequest run5.session run5.mem lk6
  let node6 := entryNodeIdOf run6.result
  let lk7 := lookupRequest 7 2 uid gid "other"
  let run7 := driveRequest run6.session run6.mem lk7
  let node7 := entryNodeIdOf run7.result
  let lk8 := lookupRequest 8 7 uid gid "deep.txt"
  let run8 := driveRequest run7.session run7.mem lk8
  let node8 := entryNodeIdOf run8.result
  let lk9 := lookupRequest 9 2 uid gid "deny-dir"
  let run9 := driveRequest run8.session run8.mem lk9
  let node9 := entryNodeIdOf run9.result
  let lk10 := lookupRequest 10 2 uid gid "noexec-dir"
  let run10 := driveRequest run9.session run9.mem lk10
  let node10 := entryNodeIdOf run10.result
  let name256a : ByteArray := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 0x61))
  let name256b : ByteArray := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 0x62))
  let req1 := createRequest 20 2 uid gid 0x1 0x81b6 0x12 "new.txt".toUTF8
  let step1 := driveRequest run10.session run10.mem req1
  let req2 := createRequest 21 2 uid gid 0x40 0x1b6 0 "short.txt".toUTF8
  let step2 := driveRequest step1.session step1.mem req2
  let req3 := createRequest 22 2 uid gid 0x401 0x1b6 0 "app.txt".toUTF8
  let step3 := driveRequest step2.session step2.mem req3
  let req4 := createRequest 23 2 uid gid 0x41 0x1b6 0 "new.txt".toUTF8
  let step4 := driveRequest step3.session step3.mem req4
  let req5 := createRequest 24 2 uid gid 0x41 0x1b6 0 ".metadata.json".toUTF8
  let step5 := driveRequest step4.session step4.mem req5
  let req6 := mkdirRequest 25 2 uid gid 0x1ed 0 ".metadata.json".toUTF8
  let step6 := driveRequest step5.session step5.mem req6
  let req7 := createRequest 26 2 uid gid 0x41 0x1b6 0 "a/b".toUTF8
  let step7 := driveRequest step6.session step6.mem req7
  let req8 := createRequest 27 2 uid gid 0x41 0x1b6 0 ".".toUTF8
  let step8 := driveRequest step7.session step7.mem req8
  let req9 := createRequest 28 2 uid gid 0x41 0x1b6 0 "..".toUTF8
  let step9 := driveRequest step8.session step8.mem req9
  let req10 := createRequest 29 2 uid gid 0x41 0x1b6 0 (bytesOf [0xff])
  let step10 := driveRequest step9.session step9.mem req10
  let req11 := mkdirRequest 30 2 uid gid 0x1ed 0 "a/b".toUTF8
  let step11 := driveRequest step10.session step10.mem req11
  let req12 := createRequest 31 2 uid gid 0x41 0x1b6 0 name256a
  let step12 := driveRequest step11.session step11.mem req12
  let req13 := mkdirRequest 32 2 uid gid 0x1ed 0 name256b
  let step13 := driveRequest step12.session step12.mem req13
  let req14 := createRequest 33 9 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step14 := driveRequest step13.session step13.mem req14
  let req15 := mkdirRequest 34 10 uid gid 0x1ed 0 "d".toUTF8
  let step15 := driveRequest step14.session step14.mem req15
  let req16 := unlinkRequest 35 9 uid gid "x".toUTF8
  let step16 := driveRequest step15.session step15.mem req16
  let req17 := rmdirRequest 36 10 uid gid "d".toUTF8
  let step17 := driveRequest step16.session step16.mem req17
  let req18 := createRequest 37 10 uid gid 0x41 0x1b6 0 "x".toUTF8
  let step18 := driveRequest step17.session step17.mem req18
  let req19 := mkdirRequest 38 2 uid gid 0x1ff 0x12 "empty".toUTF8
  let step19 := driveRequest step18.session step18.mem req19
  let req20 := mkdirRequest 39 2 uid gid 0x1ed 0 "empty".toUTF8
  let step20 := driveRequest step19.session step19.mem req20
  let req21 := mkdirRequest 40 3 uid gid 0x1ed 0 "nested".toUTF8
  let step21 := driveRequest step20.session step20.mem req21
  let req22 := rmdirRequest 41 2 uid gid "sub".toUTF8
  let step22 := driveRequest step21.session step21.mem req22
  let req23 := rmdirRequest 42 3 uid gid "nested".toUTF8
  let step23 := driveRequest step22.session step22.mem req23
  let req24 := rmdirRequest 43 2 uid gid "sub".toUTF8
  let step24 := driveRequest step23.session step23.mem req24
  let req25 := rmdirRequest 44 2 uid gid "meta-dir".toUTF8
  let step25 := driveRequest step24.session step24.mem req25
  let before26 :=
    let s := Fuse.Mem.markCached step25.mem owner ["data", "new.txt"] 0
    let s := Fuse.Mem.markCached s other ["data", "new.txt"] 0
    Fuse.Mem.markCached s owner ["data", "keep"] 0
  let fh1 := openFhOf step1.result
  let req26 := unlinkRequest 45 2 uid gid "new.txt".toUTF8
  let step26 := driveRequest step25.session before26 req26
  let req27 := writeRequest 46 fh1 0 1 (bytesOf [9]) uid gid
  let step27 := driveRequest step26.session step26.mem req27
  let req28 := readRequest 47 fh1 0 16 uid gid
  let step28 := driveRequest step27.session step27.mem req28
  let req29 := unlinkRequest 48 2 uid gid "new.txt".toUTF8
  let step29 := driveRequest step28.session step28.mem req29
  let req30 := unlinkRequest 49 2 uid gid "filled".toUTF8
  let step30 := driveRequest step29.session step29.mem req30
  let req31 := unlinkRequest 50 2 uid gid ".metadata.json".toUTF8
  let step31 := driveRequest step30.session step30.mem req31
  let req32 := unlinkRequest 51 2 uid gid "missing".toUTF8
  let step32 := driveRequest step31.session step31.mem req32
  let req33 := rmdirRequest 52 2 uid gid "app.txt".toUTF8
  let step33 := driveRequest step32.session step32.mem req33
  let req34 := rmdirRequest 53 2 uid gid "missing".toUTF8
  let step34 := driveRequest step33.session step33.mem req34
  let req35 := rmdirRequest 54 2 uid gid ".metadata.json".toUTF8
  let step35 := driveRequest step34.session step34.mem req35
  let req36 := rmdirRequest 55 2 uid gid "sub".toUTF8
  let step36 := driveRequest step35.session step35.mem req36
  let req37 := rmdirRequest 56 1 uid gid "root-alias".toUTF8
  let step37 := driveRequest step36.session step36.mem req37
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider path
  let cacheHas (m : Fuse.Mem.State) (scope : Provider.UserScope) (path : Path) : Bool :=
    m.provider.cache.any (fun cached => cached.scope == scope && cached.path == path)
  let metaOf (m : Fuse.Mem.State) (scope : Provider.UserScope)
      (dir : Path) : Option Provider.Metadata :=
    (m.provider.metadata.find?
      (fun record => record.scope == scope && record.path == dir)).map
      (fun record => record.metadata)
  let listOf (m : Fuse.Mem.State) (dir : Path) :
      Except Errno (List Provider.DirEntry) :=
    Fuse.Provider.list m.provider dir
  let mkAttr (ino size atime mtime ctime : UInt64)
      (atimensec mtimensec ctimensec : UInt32) (mode nlink uid gid : UInt32) : Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := atime, mtime := mtime,
      ctime := ctime, atimensec := atimensec, mtimensec := mtimensec,
      ctimensec := ctimensec, mode := mode, nlink := nlink, uid := uid, gid := gid,
      rdev := 0, blksize := 4096, flags := 0 }
  let mkEntryOut (nodeid : UInt64) (attr : Fuse.Attr) : EntryOut :=
    { nodeid := nodeid, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr }
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyChecksW (label : String) (unique : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
  let okEntryStateChecks (label : String) (unique : UInt64)
      (expected : EntryOut) (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} entryOut binds expected" expected entry ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let okCreateChecks (label : String) (unique : UInt64) (expectedEntry : EntryOut)
      (expectedOpen : OpenOut) (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.create entry openOut) =>
      [ checkEq s!"{label} entryOut binds expected" expectedEntry entry
      , checkEq s!"{label} openOut binds expected" expectedOpen openOut ]
      ++ outHeaderChecks label unique
          (Fuse.outHeaderSize + Fuse.entryOutSize + Fuse.openOutSize) run.result
    | other =>
      [ failCase s!"{label} create reply"
          s!"expected ok create reply, observed {repr other}" ]
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      [ checkEq s!"{label} entry binds expected" expected entry ]
    | none =>
      [ failCase s!"{label} entry" s!"expected some {repr expected}, observed none" ]
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let listEqCase (label : String) (expected : List Provider.DirEntry)
      (result : Except Errno (List Provider.DirEntry)) : CheckCase :=
    match result with
    | .ok entries => checkEq label expected entries
    | .error errno =>
      failCase label s!"expected ok {repr expected}, observed error {repr errno}"
  let entryNewTxt : Provider.Entry :=
    { path := ["data", "new.txt"],
      kind := .virtual { version := 1, data := emptyBytes }, writable := true,
      openPolicy := .mode, attr := createdFileAttr 11 0x1a4 1 }
  let entryShortTxt : Provider.Entry :=
    { path := ["data", "short.txt"],
      kind := .virtual { version := 1, data := emptyBytes }, writable := true,
      openPolicy := .mode, attr := createdFileAttr 12 0x1b6 2 }
  let entryAppTxt : Provider.Entry :=
    { path := ["data", "app.txt"],
      kind := .virtual { version := 1, data := emptyBytes }, writable := true,
      openPolicy := .mode, attr := createdFileAttr 13 0x1b6 3 }
  let entryEmpty : Provider.Entry :=
    { path := ["data", "empty"], kind := .directory, writable := true,
      openPolicy := .mode, attr := createdDirAttr 14 4 }
  let entryNested : Provider.Entry :=
    { path := ["data", "sub", "nested"], kind := .directory, writable := true,
      openPolicy := .mode, attr := createdDirAttr 15 5 }
  let entryOut1 := mkEntryOut 11 (mkAttr 11 0 1 1 1 0 0 0 0x81a4 1 1000 2000)
  let entryOut2 := mkEntryOut 12 (mkAttr 12 0 2 2 2 0 0 0 0x81b6 1 1000 2000)
  let entryOut3 := mkEntryOut 13 (mkAttr 13 0 3 3 3 0 0 0 0x81b6 1 1000 2000)
  let entryOut19 := mkEntryOut 14 (mkAttr 14 0 4 4 4 0 0 0 0x41ed 2 1000 2000)
  let entryOut21 := mkEntryOut 15 (mkAttr 15 0 5 5 5 0 0 0 0x41ed 2 1000 2000)
  let openOut1 : OpenOut := { fh := 1, openFlags := 0, backingId := 0 }
  let openOut2 : OpenOut := { fh := 2, openFlags := 0, backingId := 0 }
  let openOut3 : OpenOut := { fh := 3, openFlags := 0, backingId := 0 }
  let list1 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "deny-dir", kind := .directory }
    , { name := "filled", kind := .directory }
    , { name := "meta-dir", kind := .directory }
    , { name := "new.txt", kind := .virtual }
    , { name := "noexec-dir", kind := .directory }
    , { name := "other", kind := .directory }
    , { name := "sub", kind := .directory }
    ]
  let list19 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "app.txt", kind := .virtual }
    , { name := "deny-dir", kind := .directory }
    , { name := "empty", kind := .directory }
    , { name := "filled", kind := .directory }
    , { name := "meta-dir", kind := .directory }
    , { name := "new.txt", kind := .virtual }
    , { name := "noexec-dir", kind := .directory }
    , { name := "other", kind := .directory }
    , { name := "short.txt", kind := .virtual }
    , { name := "sub", kind := .directory }
    ]
  let list24 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "app.txt", kind := .virtual }
    , { name := "deny-dir", kind := .directory }
    , { name := "empty", kind := .directory }
    , { name := "filled", kind := .directory }
    , { name := "meta-dir", kind := .directory }
    , { name := "new.txt", kind := .virtual }
    , { name := "noexec-dir", kind := .directory }
    , { name := "other", kind := .directory }
    , { name := "short.txt", kind := .virtual }
    ]
  let list25 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "app.txt", kind := .virtual }
    , { name := "deny-dir", kind := .directory }
    , { name := "empty", kind := .directory }
    , { name := "filled", kind := .directory }
    , { name := "new.txt", kind := .virtual }
    , { name := "noexec-dir", kind := .directory }
    , { name := "other", kind := .directory }
    , { name := "short.txt", kind := .virtual }
    ]
  let list26 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "app.txt", kind := .virtual }
    , { name := "deny-dir", kind := .directory }
    , { name := "empty", kind := .directory }
    , { name := "filled", kind := .directory }
    , { name := "noexec-dir", kind := .directory }
    , { name := "other", kind := .directory }
    , { name := "short.txt", kind := .virtual }
    ]
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks ++ step12.checks ++ step13.checks ++ step14.checks ++ step15.checks
    ++ step16.checks ++ step17.checks ++ step18.checks ++ step19.checks ++ step20.checks
    ++ step21.checks ++ step22.checks ++ step23.checks ++ step24.checks ++ step25.checks
    ++ step26.checks ++ step27.checks ++ step28.checks ++ step29.checks ++ step30.checks
    ++ step31.checks ++ step32.checks ++ step33.checks ++ step34.checks ++ step35.checks
    ++ step36.checks ++ step37.checks
  let resolvedNew : Provider.Resolution :=
    .found
      { kind := .virtual { version := 1, data := emptyBytes },
        attr := entryNewTxt.attr, openPolicy := .mode, writable := true }
      .none
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup sub" 3 3 run3
    ++ lookupChecks "lookup meta-dir" 4 4 run4
    ++ lookupChecks "lookup filled" 5 5 run5
    ++ lookupChecks "lookup child.txt" 6 6 run6
    ++ lookupChecks "lookup other" 7 7 run7
    ++ lookupChecks "lookup deep.txt" 8 8 run8
    ++ lookupChecks "lookup deny-dir" 9 9 run9
    ++ lookupChecks "lookup noexec-dir" 10 10 run10
    ++ [ checkEq "lookup binds node2" (2 : UInt64) node2
       , checkEq "lookup binds node3" (3 : UInt64) node3
       , checkEq "lookup binds node4" (4 : UInt64) node4
       , checkEq "lookup binds node5" (5 : UInt64) node5
       , checkEq "lookup binds node6" (6 : UInt64) node6
       , checkEq "lookup binds node7" (7 : UInt64) node7
       , checkEq "lookup binds node8" (8 : UInt64) node8
       , checkEq "lookup binds node9" (9 : UInt64) node9
       , checkEq "lookup binds node10" (10 : UInt64) node10
       , checkEq "setup nextNodeId binds 11" (11 : NodeId) run10.mem.nextNodeId
       , checkEq "setup nextFh binds 1" (1 : UInt64) run10.mem.handles.nextFh
       , checkEq "setup clock binds 0" (0 : UInt64) run10.mem.clock ]
    ++ okCreateChecks "step 1 create new.txt" 20 entryOut1 openOut1 step1
    ++ entryChecks "step 1 new.txt entry" entryNewTxt step1.mem
    ++ [ checkEq "step 1 nodeId binds new.txt 11" (some (11 : NodeId))
           (Fuse.Mem.nodeId? step1.mem ["data", "new.txt"])
       , checkEq "step 1 nodePath binds 11" (some ["data", "new.txt"])
           (Fuse.Mem.nodePath? step1.mem 11)
       , checkEq "step 1 handle binds writable handle"
           (some { fh := 1, nodeId := 11, payload := .writableVirtual false })
           (handleOf step1.mem 1)
       , checkEq "step 1 nextFh binds 2" (2 : UInt64) step1.mem.handles.nextFh
       , checkEq "step 1 nextNodeId binds 12" (12 : NodeId) step1.mem.nextNodeId
       , checkEq "step 1 clock binds 1" (1 : UInt64) step1.mem.clock
       , checkEq "step 1 resolve binds writable virtual target" resolvedNew
           (Fuse.Provider.resolve step1.mem.provider owner ["data", "new.txt"])
       , listEqCase "step 1 list data binds sorted listing" list1
           (listOf step1.mem ["data"])
       , checkBool "step 1 cache lacks owner new.txt"
           (!cacheHas step1.mem owner ["data", "new.txt"])
       , checkBool "step 1 cache lacks other new.txt"
           (!cacheHas step1.mem other ["data", "new.txt"])
       , checkBool "step 1 cache retains owner keep"
           (cacheHas step1.mem owner ["data", "keep"]) ]
    ++ okCreateChecks "step 2 create short.txt" 21 entryOut2 openOut2 step2
    ++ entryChecks "step 2 short.txt entry" entryShortTxt step2.mem
    ++ [ checkEq "step 2 handle binds snapshot handle"
           (some { fh := 2, nodeId := 12,
                   payload := .virtual { version := 1, data := emptyBytes } })
           (handleOf step2.mem 2)
       , checkEq "step 2 nextFh binds 3" (3 : UInt64) step2.mem.handles.nextFh
       , checkEq "step 2 nextNodeId binds 13" (13 : NodeId) step2.mem.nextNodeId
       , checkEq "step 2 clock binds 2" (2 : UInt64) step2.mem.clock ]
    ++ okCreateChecks "step 3 create app.txt" 22 entryOut3 openOut3 step3
    ++ entryChecks "step 3 app.txt entry" entryAppTxt step3.mem
    ++ [ checkEq "step 3 handle binds append handle"
           (some { fh := 3, nodeId := 13, payload := .writableVirtual true })
           (handleOf step3.mem 3)
       , checkEq "step 3 nextFh binds 4" (4 : UInt64) step3.mem.handles.nextFh
       , checkEq "step 3 nextNodeId binds 14" (14 : NodeId) step3.mem.nextNodeId
       , checkEq "step 3 clock binds 3" (3 : UInt64) step3.mem.clock ]
    ++ errorStateChecks "step 4 create existing new.txt exist" 23 .exist
        step3.mem step4
    ++ errorStateChecks "step 5 create reserved metadata exist" 24 .exist
        step4.mem step5
    ++ errorStateChecks "step 6 mkdir reserved metadata exist" 25 .exist
        step5.mem step6
    ++ errorStateChecks "step 7 create slash name inval" 26 .inval step6.mem step7
    ++ errorStateChecks "step 8 create dot name inval" 27 .inval step7.mem step8
    ++ errorStateChecks "step 9 create dotdot name inval" 28 .inval step8.mem step9
    ++ errorStateChecks "step 10 create non-utf8 name inval" 29 .inval step9.mem step10
    ++ errorStateChecks "step 11 mkdir slash name inval" 30 .inval step10.mem step11
    ++ errorStateChecks "step 12 create long name nametoolong" 31 .nametoolong
        step11.mem step12
    ++ errorStateChecks "step 13 mkdir long name nametoolong" 32 .nametoolong
        step12.mem step13
    ++ errorStateChecks "step 14 create deny-dir perm" 33 .perm step13.mem step14
    ++ errorStateChecks "step 15 mkdir noexec-dir acces" 34 .acces step14.mem step15
    ++ errorStateChecks "step 16 unlink deny-dir perm" 35 .perm step15.mem step16
    ++ errorStateChecks "step 17 rmdir noexec-dir acces" 36 .acces step16.mem step17
    ++ errorStateChecks "step 18 create noexec-dir acces" 37 .acces step17.mem step18
    ++ okEntryStateChecks "step 19 mkdir empty" 38 entryOut19 step19
    ++ entryChecks "step 19 empty entry" entryEmpty step19.mem
    ++ [ checkEq "step 19 nodeId binds empty 14" (some (14 : NodeId))
           (Fuse.Mem.nodeId? step19.mem ["data", "empty"])
       , checkEq "step 19 nodePath binds 14" (some ["data", "empty"])
           (Fuse.Mem.nodePath? step19.mem 14)
       , checkEq "step 19 nextNodeId binds 15" (15 : NodeId) step19.mem.nextNodeId
       , checkEq "step 19 nextFh unchanged 4" (4 : UInt64) step19.mem.handles.nextFh
       , checkEq "step 19 clock binds 4" (4 : UInt64) step19.mem.clock
       , listEqCase "step 19 list data includes created empty" list19
           (listOf step19.mem ["data"]) ]
    ++ errorStateChecks "step 20 mkdir existing empty exist" 39 .exist
        step19.mem step20
    ++ okEntryStateChecks "step 21 mkdir nested" 40 entryOut21 step21
    ++ entryChecks "step 21 nested entry" entryNested step21.mem
    ++ [ checkEq "step 21 nextNodeId binds 16" (16 : NodeId) step21.mem.nextNodeId
       , checkEq "step 21 nextFh unchanged 4" (4 : UInt64) step21.mem.handles.nextFh
       , checkEq "step 21 clock binds 5" (5 : UInt64) step21.mem.clock
       , listEqCase "step 21 list sub includes nested"
           [ { name := ".metadata.json", kind := .virtual }
           , { name := "nested", kind := .directory } ]
           (listOf step21.mem ["data", "sub"]) ]
    ++ errorStateChecks "step 22 rmdir nonempty sub notempty" 41 .notempty
        step21.mem step22
    ++ okEmptyChecksW "step 23 rmdir nested" 42 step23
    ++ [ checkEq "step 23 nested entry absent" (none : Option Provider.Entry)
           (entryOf ["data", "sub", "nested"] step23.mem)
       , checkEq "step 23 nested resolve notFound" (.notFound : Resolution)
           (Fuse.Provider.resolve step23.mem.provider owner ["data", "sub", "nested"])
       , listEqCase "step 23 list sub only metadata"
           [ { name := ".metadata.json", kind := .virtual } ]
           (listOf step23.mem ["data", "sub"])
       , checkEq "step 23 nodeId nested retained 15" (some (15 : NodeId))
           (Fuse.Mem.nodeId? step23.mem ["data", "sub", "nested"])
       , checkEq "step 23 nodePath nested retained"
           (some ["data", "sub", "nested"]) (Fuse.Mem.nodePath? step23.mem 15)
       , checkEq "step 23 metadata sub retained"
           (some { version := 1, entries := [("a", "b")] })
           (metaOf step23.mem owner ["data", "sub"])
       , checkBool "step 23 cache lacks nested deep"
           (!cacheHas step23.mem owner ["data", "sub", "nested", "deep"])
       , checkBool "step 23 cache retains owner sub"
           (cacheHas step23.mem owner ["data", "sub"])
       , checkBool "step 23 cache retains other sub"
           (cacheHas step23.mem other ["data", "sub"])
       , checkBool "step 23 cache retains owner sub deep"
           (cacheHas step23.mem owner ["data", "sub", "deep"])
       , checkEq "step 23 clock binds 5" (5 : UInt64) step23.mem.clock
       , checkEq "step 23 nextNodeId binds 16" (16 : NodeId) step23.mem.nextNodeId
       , checkEq "step 23 handles unchanged" step22.mem.handles step23.mem.handles
       , checkEq "step 23 nextFh unchanged" (4 : UInt64) step23.mem.handles.nextFh ]
    ++ okEmptyChecksW "step 24 rmdir sub with metadata only" 43 step24
    ++ [ checkEq "step 24 sub entry absent" (none : Option Provider.Entry)
           (entryOf ["data", "sub"] step24.mem)
       , checkEq "step 24 sub resolve notFound" (.notFound : Resolution)
           (Fuse.Provider.resolve step24.mem.provider owner ["data", "sub"])
       , checkEq "step 24 metadata sub absent" (none : Option Provider.Metadata)
           (metaOf step24.mem owner ["data", "sub"])
       , checkEq "step 24 metadata other retained"
           (some { version := 4, entries := [("g", "h")] })
           (metaOf step24.mem owner ["data", "other"])
       , checkBool "step 24 cache lacks owner sub"
           (!cacheHas step24.mem owner ["data", "sub"])
       , checkBool "step 24 cache lacks other sub"
           (!cacheHas step24.mem other ["data", "sub"])
       , checkBool "step 24 cache lacks owner sub deep"
           (!cacheHas step24.mem owner ["data", "sub", "deep"])
       , checkBool "step 24 cache retains sub-keep"
           (cacheHas step24.mem owner ["data", "sub-keep"])
       , checkEq "step 24 nodeId sub retained 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? step24.mem ["data", "sub"])
       , checkEq "step 24 nodeId nested retained 15" (some (15 : NodeId))
           (Fuse.Mem.nodeId? step24.mem ["data", "sub", "nested"])
       , checkEq "step 24 nodePath sub retained 3" (some ["data", "sub"])
           (Fuse.Mem.nodePath? step24.mem 3)
       , listEqCase "step 24 list data excludes sub" list24
           (listOf step24.mem ["data"])
       , checkEq "step 24 clock binds 5" (5 : UInt64) step24.mem.clock
       , checkEq "step 24 nextNodeId binds 16" (16 : NodeId) step24.mem.nextNodeId
       , checkEq "step 24 nextFh binds 4" (4 : UInt64) step24.mem.handles.nextFh ]
    ++ okEmptyChecksW "step 25 rmdir meta-dir" 44 step25
    ++ [ checkEq "step 25 meta-dir entry absent" (none : Option Provider.Entry)
           (entryOf ["data", "meta-dir"] step25.mem)
       , checkEq "step 25 meta-dir resolve notFound" (.notFound : Resolution)
           (Fuse.Provider.resolve step25.mem.provider owner ["data", "meta-dir"])
       , checkEq "step 25 metadata meta-dir absent" (none : Option Provider.Metadata)
           (metaOf step25.mem owner ["data", "meta-dir"])
       , checkEq "step 25 metadata meta-dir nested absent"
           (none : Option Provider.Metadata)
           (metaOf step25.mem owner ["data", "meta-dir", "nested"])
       , checkEq "step 25 metadata other retained"
           (some { version := 4, entries := [("g", "h")] })
           (metaOf step25.mem owner ["data", "other"])
       , checkBool "step 25 cache lacks meta-dir"
           (!cacheHas step25.mem owner ["data", "meta-dir"])
       , checkBool "step 25 cache lacks meta-dir nested"
           (!cacheHas step25.mem owner ["data", "meta-dir", "nested"])
       , checkBool "step 25 cache retains meta-keep"
           (cacheHas step25.mem owner ["data", "meta-keep"])
       , checkEq "step 25 nodeId meta-dir retained 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? step25.mem ["data", "meta-dir"])
       , listEqCase "step 25 list data excludes meta-dir" list25
           (listOf step25.mem ["data"])
       , checkEq "step 25 clock binds 5" (5 : UInt64) step25.mem.clock
       , checkEq "step 25 nextNodeId binds 16" (16 : NodeId) step25.mem.nextNodeId
       , checkEq "step 25 nextFh binds 4" (4 : UInt64) step25.mem.handles.nextFh ]
    ++ okEmptyChecksW "step 26 unlink new.txt" 45 step26
    ++ [ checkEq "step 26 new.txt entry absent" (none : Option Provider.Entry)
           (entryOf ["data", "new.txt"] step26.mem)
       , checkEq "step 26 new.txt resolve notFound" (.notFound : Resolution)
           (Fuse.Provider.resolve step26.mem.provider owner ["data", "new.txt"])
       , listEqCase "step 26 list data excludes new.txt" list26
           (listOf step26.mem ["data"])
       , checkEq "step 26 nodeId new.txt retained 11" (some (11 : NodeId))
           (Fuse.Mem.nodeId? step26.mem ["data", "new.txt"])
       , checkEq "step 26 nodePath 11 retained" (some ["data", "new.txt"])
           (Fuse.Mem.nodePath? step26.mem 11)
       , checkBool "step 26 cache lacks owner new.txt"
           (!cacheHas step26.mem owner ["data", "new.txt"])
       , checkBool "step 26 cache lacks other new.txt"
           (!cacheHas step26.mem other ["data", "new.txt"])
       , checkBool "step 26 cache retains owner keep"
           (cacheHas step26.mem owner ["data", "keep"])
       , checkEq "step 26 handle fh1 retained"
           (some { fh := 1, nodeId := 11, payload := .writableVirtual false })
           (handleOf step26.mem 1)
       , checkEq "step 26 handles unchanged" step25.mem.handles step26.mem.handles
       , checkEq "step 26 nextFh binds 4" (4 : UInt64) step26.mem.handles.nextFh
       , checkEq "step 26 clock binds 5" (5 : UInt64) step26.mem.clock
       , checkEq "step 26 nextNodeId binds 16" (16 : NodeId) step26.mem.nextNodeId ]
    ++ errorStateChecks "step 27 write dangling fh1 badf" 46 .badf step26.mem step27
    ++ errorStateChecks "step 28 read dangling fh1 badf" 47 .badf step27.mem step28
    ++ errorStateChecks "step 29 unlink removed new.txt noent" 48 .noent
        step28.mem step29
    ++ errorStateChecks "step 30 unlink directory filled isdir" 49 .isdir
        step29.mem step30
    ++ errorStateChecks "step 31 unlink reserved metadata rofs" 50 .rofs
        step30.mem step31
    ++ errorStateChecks "step 32 unlink missing noent" 51 .noent step31.mem step32
    ++ errorStateChecks "step 33 rmdir file app.txt notdir" 52 .notdir
        step32.mem step33
    ++ errorStateChecks "step 34 rmdir missing noent" 53 .noent step33.mem step34
    ++ errorStateChecks "step 35 rmdir reserved metadata rofs" 54 .rofs
        step34.mem step35
    ++ errorStateChecks "step 36 rmdir removed sub noent" 55 .noent step35.mem step36
    ++ errorStateChecks "step 37 rmdir root alias busy" 56 .busy step36.mem step37
    ++ [ checkEq "final clock stays 5" (5 : UInt64) step37.mem.clock
       , checkEq "final nextNodeId stays 16" (16 : NodeId) step37.mem.nextNodeId
       , checkEq "final nextFh stays 4" (4 : UInt64) step37.mem.handles.nextFh ]
  { name := "WM5b", cases := cases }

-- WM6b ------------------------------------------------------------------------------------------

def wm6bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let owner : Provider.UserScope := { uid := 1000, gid := 2000 }
  let other : Provider.UserScope := { uid := 1500, gid := 3000 }
  let na (ino size : UInt64) (mode : UInt32) (nlink : UInt32)
      (mtime atime ctime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := mode, nlink := nlink, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0, atime := atime, atimeNsec := 0, ctime := ctime,
      ctimeNsec := 0 }
  let dirAttrM (ino mtime : UInt64) : NodeAttr :=
    { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let fileAttrM (ino size mtime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := [], kind := .directory, writable := true, openPolicy := .mode,
        attr := dirAttrM 1 0 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data"], kind := .directory, writable := true, openPolicy := .mode,
        attr := dirAttrM 10 1 }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "dest"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 11 2 }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "src.txt"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 20 3 10 }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "target.txt"],
        kind := .virtual { version := 1, data := bytesOf [4, 5] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 21 2 11 }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "other.txt"],
        kind := .virtual { version := 1, data := bytesOf [6] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 22 1 12 }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "dir-src"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 23 13 }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "dir-src", "child.txt"],
        kind := .virtual { version := 1, data := bytesOf [7, 8] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 24 2 14 }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "dir-src", "sub"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 25 15 }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "dir-src", "sub", "grand.txt"],
        kind := .virtual { version := 1, data := bytesOf [9] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 26 1 16 }
    let s11 := Fuse.Mem.putBaseEntry s10
      { path := ["data", "dest", "nonempty"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 27 17 }
    let s12 := Fuse.Mem.putBaseEntry s11
      { path := ["data", "dest", "nonempty", "leaf.txt"],
        kind := .virtual { version := 1, data := bytesOf [10] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 28 1 18 }
    let s13 := Fuse.Mem.putBaseEntry s12
      { path := ["data", "dest", "empty-dir"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 29 19 }
    let s14 := Fuse.Mem.putBaseEntry s13
      { path := ["data", "dest", "meta-only"], kind := .directory, writable := true,
        openPolicy := .mode, attr := dirAttrM 30 20 }
    let s15 := Fuse.Mem.putBaseEntry s14
      { path := ["data", "deny-parent"], kind := .directory, writable := true,
        openPolicy := .deny .perm, attr := dirAttrM 31 21 }
    let s16 := Fuse.Mem.putBaseEntry s15
      { path := ["data", "noexec-parent"], kind := .directory, writable := true,
        openPolicy := .mode, attr := { dirAttrM 32 22 with mode := 0x180 } }
    let s17 := Fuse.Mem.putBaseEntry s16
      { path := ["data", "ro-parent"], kind := .directory, writable := false,
        openPolicy := .allow, attr := dirAttrM 33 23 }
    let s18 := Fuse.Mem.putBaseEntry s17
      { path := ["data", "keep.txt"],
        kind := .virtual { version := 1, data := bytesOf [11] }, writable := true,
        openPolicy := .mode, attr := fileAttrM 34 1 24 }
    let s19 := Fuse.Mem.putRemap s18 { source := ["root-src"], target := [] }
    let s20 := Fuse.Mem.putRemap s19 { source := ["root-dst"], target := [] }
    let s21 := Fuse.Mem.putMetadata s20 owner ["data", "dir-src"]
      { version := 1, entries := [("k", "v")] }
    let s22 := Fuse.Mem.putMetadata s21 owner ["data", "dir-src", "sub"]
      { version := 2, entries := [("m", "n")] }
    let s23 := Fuse.Mem.putMetadata s22 owner ["data", "dest"]
      { version := 3, entries := [("p", "q")] }
    let s24 := Fuse.Mem.putMetadata s23 owner ["data", "dest", "meta-only"]
      { version := 5, entries := [("q", "r")] }
    let s25 := Fuse.Mem.markCached s24 owner ["data", "src.txt"] 0
    let s26 := Fuse.Mem.markCached s25 owner ["data", "dest", "moved.txt"] 0
    let s27 := Fuse.Mem.markCached s26 other ["data", "dest", "moved.txt"] 0
    let s28 := Fuse.Mem.markCached s27 owner ["data", "keep.txt"] 0
    let s29 := Fuse.Mem.markCached s28 owner ["data", "dir-src"] 0
    let s30 := Fuse.Mem.markCached s29 owner ["data", "dir-src", "child.txt"] 0
    let s31 := Fuse.Mem.markCached s30 owner ["data", "dest", "meta-only"] 0
    let s32 := Fuse.Mem.markCached s31 owner ["data", "dest", "meta-only", "child.txt"] 0
    let s33 := Fuse.Mem.markCached s32 owner ["data", "dir-src-keep"] 0
    let s34 := Fuse.Mem.markCached s33 owner ["data", "other.txt"] 0
    let s35 := Fuse.Mem.markCached s34 owner ["data", "target.txt"] 0
    Fuse.Mem.markCached s35 owner ["data", "dest", "empty-dir"] 0
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 2 uid gid "dest"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let lk4 := lookupRequest 4 2 uid gid "src.txt"
  let run4 := driveRequest run3.session run3.mem lk4
  let node4 := entryNodeIdOf run4.result
  let lk5 := lookupRequest 5 2 uid gid "target.txt"
  let run5 := driveRequest run4.session run4.mem lk5
  let node5 := entryNodeIdOf run5.result
  let lk6 := lookupRequest 6 2 uid gid "other.txt"
  let run6 := driveRequest run5.session run5.mem lk6
  let node6 := entryNodeIdOf run6.result
  let lk7 := lookupRequest 7 2 uid gid "dir-src"
  let run7 := driveRequest run6.session run6.mem lk7
  let node7 := entryNodeIdOf run7.result
  let lk8 := lookupRequest 8 7 uid gid "child.txt"
  let run8 := driveRequest run7.session run7.mem lk8
  let node8 := entryNodeIdOf run8.result
  let lk9 := lookupRequest 9 7 uid gid "sub"
  let run9 := driveRequest run8.session run8.mem lk9
  let node9 := entryNodeIdOf run9.result
  let lk10 := lookupRequest 10 9 uid gid "grand.txt"
  let run10 := driveRequest run9.session run9.mem lk10
  let node10 := entryNodeIdOf run10.result
  let lk11 := lookupRequest 11 3 uid gid "nonempty"
  let run11 := driveRequest run10.session run10.mem lk11
  let node11 := entryNodeIdOf run11.result
  let lk12 := lookupRequest 12 3 uid gid "empty-dir"
  let run12 := driveRequest run11.session run11.mem lk12
  let node12 := entryNodeIdOf run12.result
  let lk13 := lookupRequest 13 3 uid gid "meta-only"
  let run13 := driveRequest run12.session run12.mem lk13
  let node13 := entryNodeIdOf run13.result
  let lk14 := lookupRequest 14 2 uid gid "deny-parent"
  let run14 := driveRequest run13.session run13.mem lk14
  let node14 := entryNodeIdOf run14.result
  let lk15 := lookupRequest 15 2 uid gid "noexec-parent"
  let run15 := driveRequest run14.session run14.mem lk15
  let node15 := entryNodeIdOf run15.result
  let lk16 := lookupRequest 16 2 uid gid "ro-parent"
  let run16 := driveRequest run15.session run15.mem lk16
  let node16 := entryNodeIdOf run16.result
  let lk17 := lookupRequest 17 2 uid gid "keep.txt"
  let run17 := driveRequest run16.session run16.mem lk17
  let node17 := entryNodeIdOf run17.result
  let op20 := openFlagsRequest 20 4 0x2 uid gid
  let run20 := driveRequest run17.session run17.mem op20
  let fh1 := openFhOf run20.result
  let op21 := openFlagsRequest 21 4 0x0 uid gid
  let run21 := driveRequest run20.session run20.mem op21
  let fh2 := openFhOf run21.result
  let op22 := openFlagsRequest 22 5 0x1 uid gid
  let run22 := driveRequest run21.session run21.mem op22
  let fh3 := openFhOf run22.result
  let op23 := openFlagsRequest 23 8 0x1 uid gid
  let run23 := driveRequest run22.session run22.mem op23
  let fh4 := openFhOf run23.result
  let name256 := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 0x61))
  let req24 := writeRequest 24 fh1 0 1 (bytesOf [99]) uid gid
  let step1 := driveRequest run23.session run23.mem req24
  let req25 := readRequest 25 fh2 0 16 uid gid
  let step2 := driveRequest step1.session step1.mem req25
  let req26 := readRequest 26 fh1 0 16 uid gid
  let step3 := driveRequest step2.session step2.mem req26
  let before4 :=
    let s := Fuse.Mem.markCached step3.mem owner ["data", "src.txt"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dest", "moved.txt"] 0
    let s := Fuse.Mem.markCached s other ["data", "dest", "moved.txt"] 0
    Fuse.Mem.markCached s owner ["data", "keep.txt"] 0
  let req27 := renameRequest 27 2 3 uid gid "src.txt".toUTF8 "moved.txt".toUTF8
  let step4 := driveRequest step3.session before4 req27
  let req28 := writeRequest 28 fh1 0 1 (bytesOf [88]) uid gid
  let step5 := driveRequest step4.session step4.mem req28
  let req29 := readRequest 29 fh1 0 16 uid gid
  let step6 := driveRequest step5.session step5.mem req29
  let req30 := readRequest 30 fh2 0 16 uid gid
  let step7 := driveRequest step6.session step6.mem req30
  let req31 := renameRequest 31 2 2 uid gid "src.txt".toUTF8 "any.txt".toUTF8
  let step8 := driveRequest step7.session step7.mem req31
  let req32 := renameRequest 32 2 2 uid gid "a/b".toUTF8 "any.txt".toUTF8
  let step9 := driveRequest step8.session step8.mem req32
  let req33 := renameRequest 33 2 2 uid gid "other.txt".toUTF8 "a/b".toUTF8
  let step10 := driveRequest step9.session step9.mem req33
  let req34 := renameRequest 34 2 2 uid gid "other.txt".toUTF8 name256
  let step11 := driveRequest step10.session step10.mem req34
  let req35 := rename2Request 35 2 2 uid gid 2 "other.txt".toUTF8 "x.txt".toUTF8
  let step12 := driveRequest step11.session step11.mem req35
  let req36 := rename2Request 36 2 2 uid gid 4 "other.txt".toUTF8 "x.txt".toUTF8
  let step13 := driveRequest step12.session step12.mem req36
  let req37 := rename2Request 37 2 2 uid gid 8 "other.txt".toUTF8 "x.txt".toUTF8
  let step14 := driveRequest step13.session step13.mem req37
  let req38 := rename2Request 38 2 2 uid gid 3 "other.txt".toUTF8 "x.txt".toUTF8
  let step15 := driveRequest step14.session step14.mem req38
  let req39 := renameRequest 39 2 2 uid gid ".metadata.json".toUTF8 "x.txt".toUTF8
  let step16 := driveRequest step15.session step15.mem req39
  let req40 := renameRequest 40 2 2 uid gid "other.txt".toUTF8 ".metadata.json".toUTF8
  let step17 := driveRequest step16.session step16.mem req40
  let req41 := renameRequest 41 2 14 uid gid "other.txt".toUTF8 "x.txt".toUTF8
  let step18 := driveRequest step17.session step17.mem req41
  let req42 := renameRequest 42 2 15 uid gid "other.txt".toUTF8 "x.txt".toUTF8
  let step19 := driveRequest step18.session step18.mem req42
  let req43 := renameRequest 43 2 16 uid gid "other.txt".toUTF8 "x.txt".toUTF8
  let step20 := driveRequest step19.session step19.mem req43
  let req44 := rename2Request 44 2 2 uid gid 1 "other.txt".toUTF8 "target.txt".toUTF8
  let step21 := driveRequest step20.session step20.mem req44
  let req45 := renameRequest 45 2 2 uid gid "other.txt".toUTF8 "other.txt".toUTF8
  let step22 := driveRequest step21.session step21.mem req45
  let req46 := rename2Request 46 2 2 uid gid 0 "other.txt".toUTF8 "other.txt".toUTF8
  let step23 := driveRequest step22.session step22.mem req46
  let req47 := renameRequest 47 2 3 uid gid "other.txt".toUTF8 "nonempty".toUTF8
  let step24 := driveRequest step23.session step23.mem req47
  let req48 := renameRequest 48 2 2 uid gid "dir-src".toUTF8 "target.txt".toUTF8
  let step25 := driveRequest step24.session step24.mem req48
  let req49 := renameRequest 49 2 3 uid gid "dir-src".toUTF8 "nonempty".toUTF8
  let step26 := driveRequest step25.session step25.mem req49
  let req50 := renameRequest 50 2 3 uid gid "dir-src".toUTF8 "meta-only".toUTF8
  let step27 := driveRequest step26.session step26.mem req50
  let before28 :=
    let s := Fuse.Mem.markCached step27.mem owner ["data", "dir-src"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dir-src", "child.txt"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dest", "meta-only"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dest", "meta-only", "child.txt"] 0
    Fuse.Mem.markCached s owner ["data", "dir-src-keep"] 0
  let req51 := writeRequest 51 fh4 0 1 (bytesOf [77]) uid gid
  let step28 := driveRequest step27.session before28 req51
  let req52 := readRequest 52 fh4 0 16 uid gid
  let step29 := driveRequest step28.session step28.mem req52
  let before30 :=
    let s := Fuse.Mem.markCached step29.mem owner ["data", "other.txt"] 0
    let s := Fuse.Mem.markCached s owner ["data", "target.txt"] 0
    Fuse.Mem.markCached s owner ["data", "keep.txt"] 0
  let req53 := renameRequest 53 2 2 uid gid "other.txt".toUTF8 "target.txt".toUTF8
  let step30 := driveRequest step29.session before30 req53
  let req54 := writeRequest 54 fh3 0 1 (bytesOf [1]) uid gid
  let step31 := driveRequest step30.session step30.mem req54
  let req55 := readRequest 55 fh3 0 16 uid gid
  let step32 := driveRequest step31.session step31.mem req55
  let req56 := mkdirRequest 56 2 uid gid 0x1ed 0 "spare-dir".toUTF8
  let step33 := driveRequest step32.session step32.mem req56
  let before34 :=
    let s := Fuse.Mem.markCached step33.mem owner ["data", "spare-dir"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dest", "empty-dir"] 0
    Fuse.Mem.markCached s owner ["data", "keep.txt"] 0
  let req57 := renameRequest 57 2 3 uid gid "spare-dir".toUTF8 "empty-dir".toUTF8
  let step34 := driveRequest step33.session before34 req57
  let req58 := renameRequest 58 3 9 uid gid "meta-only".toUTF8 "moved".toUTF8
  let step35 := driveRequest step34.session step34.mem req58
  let req59 := renameRequest 59 1 2 uid gid "root-src".toUTF8 "rooted.txt".toUTF8
  let step36 := driveRequest step35.session step35.mem req59
  let req60 := renameRequest 60 2 1 uid gid "keep.txt".toUTF8 "root-dst".toUTF8
  let step37 := driveRequest step36.session step36.mem req60
  let before38 :=
    let s := Fuse.Mem.markCached step37.mem owner ["data", "keep.txt"] 0
    let s := Fuse.Mem.markCached s owner ["data", "dest", "moved-keep.txt"] 0
    Fuse.Mem.markCached s owner ["data", "dir-src-keep"] 0
  let req61 := rename2Request 61 2 3 uid gid 1 "keep.txt".toUTF8 "moved-keep.txt".toUTF8
  let step38 := driveRequest step37.session before38 req61
  let before39 :=
    let s := Fuse.Mem.markCached step38.mem owner ["data", "dest", "moved-keep.txt"] 0
    let s := Fuse.Mem.markCached s owner ["data", "final-keep.txt"] 0
    Fuse.Mem.markCached s owner ["data", "dir-src-keep"] 0
  let req62 := rename2Request 62 3 2 uid gid 0 "moved-keep.txt".toUTF8 "final-keep.txt".toUTF8
  let step39 := driveRequest step38.session before39 req62
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider path
  let cacheHas (m : Fuse.Mem.State) (scope : Provider.UserScope) (path : Path) : Bool :=
    m.provider.cache.any (fun cached => cached.scope == scope && cached.path == path)
  let metaOf (m : Fuse.Mem.State) (scope : Provider.UserScope)
      (dir : Path) : Option Provider.Metadata :=
    (m.provider.metadata.find?
      (fun record => record.scope == scope && record.path == dir)).map
      (fun record => record.metadata)
  let listOf (m : Fuse.Mem.State) (dir : Path) :
      Except Errno (List Provider.DirEntry) :=
    Fuse.Provider.list m.provider dir
  let mkAttr (ino size atime mtime ctime : UInt64)
      (atimensec mtimensec ctimensec : UInt32) (mode nlink uid gid : UInt32) : Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := atime, mtime := mtime,
      ctime := ctime, atimensec := atimensec, mtimensec := mtimensec,
      ctimensec := ctimensec, mode := mode, nlink := nlink, uid := uid, gid := gid,
      rdev := 0, blksize := 4096, flags := 0 }
  let mkEntryOut (nodeid : UInt64) (attr : Fuse.Attr) : EntryOut :=
    { nodeid := nodeid, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr }
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyChecksW (label : String) (unique : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
  let okWriteChecks (label : String) (unique : UInt64) (expectedSize : UInt32)
      (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.write out) =>
      [ checkEq s!"{label} write size binds expected" expectedSize out.size
      , checkEq s!"{label} write padding zero" (0 : UInt32) out.padding ]
      ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize) run.result
    | other =>
      [ failCase s!"{label} write reply"
          s!"expected ok write reply, observed {repr other}" ]
  let dataChecks (label : String) (unique : UInt64) (expectedBytes : ByteArray)
      (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expectedBytes bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expectedBytes.size) run.result
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let listEqCase (label : String) (expected : List Provider.DirEntry)
      (result : Except Errno (List Provider.DirEntry)) : CheckCase :=
    match result with
    | .ok entries => checkEq label expected entries
    | .error errno =>
      failCase label s!"expected ok {repr expected}, observed error {repr errno}"
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      [ checkEq s!"{label} entry binds expected" expected entry ]
    | none =>
      [ failCase s!"{label} entry" s!"expected some {repr expected}, observed none" ]
  let entryAbsentChecks (label : String) (path : Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} entry absent" (none : Option Provider.Entry)
        (entryOf path m) ]
  let nodeIdChecks (label : String) (path : Path) (expected : Option NodeId)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodeId binds expected" expected (Fuse.Mem.nodeId? m path) ]
  let nodePathChecks (label : String) (nodeId : NodeId) (expected : Option Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodePath binds expected" expected
        (Fuse.Mem.nodePath? m nodeId) ]
  let entrySrcV2 : Provider.Entry :=
    { path := ["data", "src.txt"],
      kind := .virtual { version := 2, data := bytesOf [99, 2, 3] }, writable := true,
      openPolicy := .mode, attr := na 20 3 0x1b6 1 1 0 1 }
  let entryMovedV2 : Provider.Entry :=
    { path := ["data", "dest", "moved.txt"],
      kind := .virtual { version := 2, data := bytesOf [99, 2, 3] }, writable := true,
      openPolicy := .mode, attr := na 20 3 0x1b6 1 1 0 1 }
  let entryMovedV3 : Provider.Entry :=
    { path := ["data", "dest", "moved.txt"],
      kind := .virtual { version := 3, data := bytesOf [88, 2, 3] }, writable := true,
      openPolicy := .mode, attr := na 20 3 0x1b6 1 2 0 2 }
  let entryMetaOnlyDir : Provider.Entry :=
    { path := ["data", "dest", "meta-only"], kind := .directory, writable := true,
      openPolicy := .mode, attr := na 23 0 0x1ed 2 13 0 0 }
  let entryMetaOnlyChild : Provider.Entry :=
    { path := ["data", "dest", "meta-only", "child.txt"],
      kind := .virtual { version := 1, data := bytesOf [7, 8] }, writable := true,
      openPolicy := .mode, attr := na 24 2 0x1b6 1 14 0 0 }
  let entryMetaOnlySub : Provider.Entry :=
    { path := ["data", "dest", "meta-only", "sub"], kind := .directory, writable := true,
      openPolicy := .mode, attr := na 25 0 0x1ed 2 15 0 0 }
  let entryMetaOnlyGrand : Provider.Entry :=
    { path := ["data", "dest", "meta-only", "sub", "grand.txt"],
      kind := .virtual { version := 1, data := bytesOf [9] }, writable := true,
      openPolicy := .mode, attr := na 26 1 0x1b6 1 16 0 0 }
  let entryMetaOnlyChildV2 : Provider.Entry :=
    { path := ["data", "dest", "meta-only", "child.txt"],
      kind := .virtual { version := 2, data := bytesOf [77, 8] }, writable := true,
      openPolicy := .mode, attr := na 24 2 0x1b6 1 3 0 3 }
  let entryTargetStep30 : Provider.Entry :=
    { path := ["data", "target.txt"],
      kind := .virtual { version := 1, data := bytesOf [6] }, writable := true,
      openPolicy := .mode, attr := na 22 1 0x1b6 1 12 0 0 }
  let entrySpareDir : Provider.Entry :=
    { path := ["data", "spare-dir"], kind := .directory, writable := true,
      openPolicy := .mode, attr := na 18 0 0x1ed 2 4 4 4 }
  let entryEmptyDirStep34 : Provider.Entry :=
    { path := ["data", "dest", "empty-dir"], kind := .directory, writable := true,
      openPolicy := .mode, attr := na 18 0 0x1ed 2 4 4 4 }
  let entryMovedKeep : Provider.Entry :=
    { path := ["data", "dest", "moved-keep.txt"],
      kind := .virtual { version := 1, data := bytesOf [11] }, writable := true,
      openPolicy := .mode, attr := na 34 1 0x1b6 1 24 0 0 }
  let entryFinalKeep : Provider.Entry :=
    { path := ["data", "final-keep.txt"],
      kind := .virtual { version := 1, data := bytesOf [11] }, writable := true,
      openPolicy := .mode, attr := na 34 1 0x1b6 1 24 0 0 }
  let listDataStep4 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "deny-parent", kind := .directory }
    , { name := "dest", kind := .directory }
    , { name := "dir-src", kind := .directory }
    , { name := "keep.txt", kind := .virtual }
    , { name := "noexec-parent", kind := .directory }
    , { name := "other.txt", kind := .virtual }
    , { name := "ro-parent", kind := .directory }
    , { name := "target.txt", kind := .virtual }
    ]
  let listDestStep4 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "empty-dir", kind := .directory }
    , { name := "meta-only", kind := .directory }
    , { name := "moved.txt", kind := .virtual }
    , { name := "nonempty", kind := .directory }
    ]
  let listDataStep27 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "deny-parent", kind := .directory }
    , { name := "dest", kind := .directory }
    , { name := "keep.txt", kind := .virtual }
    , { name := "noexec-parent", kind := .directory }
    , { name := "other.txt", kind := .virtual }
    , { name := "ro-parent", kind := .directory }
    , { name := "target.txt", kind := .virtual }
    ]
  let listDestStep27 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "empty-dir", kind := .directory }
    , { name := "meta-only", kind := .directory }
    , { name := "moved.txt", kind := .virtual }
    , { name := "nonempty", kind := .directory }
    ]
  let listDataStep30 : List Provider.DirEntry :=
    [ { name := ".metadata.json", kind := .virtual }
    , { name := "deny-parent", kind := .directory }
    , { name := "dest", kind := .directory }
    , { name := "keep.txt", kind := .virtual }
    , { name := "noexec-parent", kind := .directory }
    , { name := "ro-parent", kind := .directory }
    , { name := "target.txt", kind := .virtual }
    ]
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks ++ run11.checks
    ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks ++ run16.checks
    ++ run17.checks ++ run20.checks ++ run21.checks ++ run22.checks ++ run23.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks ++ step12.checks ++ step13.checks ++ step14.checks ++ step15.checks
    ++ step16.checks ++ step17.checks ++ step18.checks ++ step19.checks ++ step20.checks
    ++ step21.checks ++ step22.checks ++ step23.checks ++ step24.checks ++ step25.checks
    ++ step26.checks ++ step27.checks ++ step28.checks ++ step29.checks ++ step30.checks
    ++ step31.checks ++ step32.checks ++ step33.checks ++ step34.checks ++ step35.checks
    ++ step36.checks ++ step37.checks ++ step38.checks ++ step39.checks
  let entryOut33 := mkEntryOut 18 (mkAttr 18 0 4 4 4 0 0 0 0x41ed 2 1000 2000)
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup dest" 3 3 run3
    ++ lookupChecks "lookup src.txt" 4 4 run4
    ++ lookupChecks "lookup target.txt" 5 5 run5
    ++ lookupChecks "lookup other.txt" 6 6 run6
    ++ lookupChecks "lookup dir-src" 7 7 run7
    ++ lookupChecks "lookup child.txt" 8 8 run8
    ++ lookupChecks "lookup sub" 9 9 run9
    ++ lookupChecks "lookup grand.txt" 10 10 run10
    ++ lookupChecks "lookup nonempty" 11 11 run11
    ++ lookupChecks "lookup empty-dir" 12 12 run12
    ++ lookupChecks "lookup meta-only" 13 13 run13
    ++ lookupChecks "lookup deny-parent" 14 14 run14
    ++ lookupChecks "lookup noexec-parent" 15 15 run15
    ++ lookupChecks "lookup ro-parent" 16 16 run16
    ++ lookupChecks "lookup keep.txt" 17 17 run17
    ++ [ checkEq "lookup binds node2" (2 : UInt64) node2
       , checkEq "lookup binds node3" (3 : UInt64) node3
       , checkEq "lookup binds node4" (4 : UInt64) node4
       , checkEq "lookup binds node5" (5 : UInt64) node5
       , checkEq "lookup binds node6" (6 : UInt64) node6
       , checkEq "lookup binds node7" (7 : UInt64) node7
       , checkEq "lookup binds node8" (8 : UInt64) node8
       , checkEq "lookup binds node9" (9 : UInt64) node9
       , checkEq "lookup binds node10" (10 : UInt64) node10
       , checkEq "lookup binds node11" (11 : UInt64) node11
       , checkEq "lookup binds node12" (12 : UInt64) node12
       , checkEq "lookup binds node13" (13 : UInt64) node13
       , checkEq "lookup binds node14" (14 : UInt64) node14
       , checkEq "lookup binds node15" (15 : UInt64) node15
       , checkEq "lookup binds node16" (16 : UInt64) node16
       , checkEq "lookup binds node17" (17 : UInt64) node17
       , checkEq "setup nextNodeId binds 18" (18 : NodeId) run17.mem.nextNodeId
       , checkEq "setup nextFh binds 1" (1 : UInt64) run17.mem.handles.nextFh
       , checkEq "setup clock binds 0" (0 : UInt64) run17.mem.clock ]
    ++ [ checkEq "setup fh1 binds open1" (1 : UInt64) fh1
       , checkEq "setup fh2 binds open2" (2 : UInt64) fh2
       , checkEq "setup fh3 binds open3" (3 : UInt64) fh3
       , checkEq "setup fh4 binds open4" (4 : UInt64) fh4
       , checkEq "setup handle fh1 binds src writable"
           (some { fh := 1, nodeId := 4, payload := .writableVirtual false })
           (handleOf run23.mem 1)
       , checkEq "setup handle fh2 binds src snapshot"
           (some { fh := 2, nodeId := 4,
                   payload := .virtual { version := 1, data := bytesOf [1, 2, 3] } })
           (handleOf run23.mem 2)
       , checkEq "setup handle fh3 binds target writable"
           (some { fh := 3, nodeId := 5, payload := .writableVirtual false })
           (handleOf run23.mem 3)
       , checkEq "setup handle fh4 binds child writable"
           (some { fh := 4, nodeId := 8, payload := .writableVirtual false })
           (handleOf run23.mem 4)
       , checkEq "setup nextFh binds 5" (5 : UInt64) run23.mem.handles.nextFh
       , checkEq "setup clock binds 0" (0 : UInt64) run23.mem.clock
       , checkEq "setup nextNodeId binds 18" (18 : NodeId) run23.mem.nextNodeId ]
    ++ okWriteChecks "step 1 write src" 24 1 step1
    ++ entryChecks "step 1 src entry version 2" entrySrcV2 step1.mem
    ++ [ checkEq "step 1 clock binds 1" (1 : UInt64) step1.mem.clock
       , checkEq "step 1 handles unchanged" run23.mem.handles step1.mem.handles
       , checkBool "step 1 cache lacks owner src.txt"
           (!cacheHas step1.mem owner ["data", "src.txt"])
       , checkBool "step 1 cache retains owner keep.txt"
           (cacheHas step1.mem owner ["data", "keep.txt"]) ]
    ++ dataChecks "step 2 read pinned fh2" 25 (bytesOf [1, 2, 3]) step2
    ++ stateChecks "step 2 read unchanged" step1.mem step2
    ++ dataChecks "step 3 read live fh1" 26 (bytesOf [99, 2, 3]) step3
    ++ stateChecks "step 3 read unchanged" step2.mem step3
    ++ okEmptyChecksW "step 4 rename src to dest/moved" 27 step4
    ++ entryAbsentChecks "step 4 src absent" ["data", "src.txt"] step4.mem
    ++ entryChecks "step 4 moved entry" entryMovedV2 step4.mem
    ++ nodeIdChecks "step 4 moved nodeId" ["data", "dest", "moved.txt"]
        (some (4 : NodeId)) step4.mem
    ++ nodePathChecks "step 4 moved nodePath" 4 (some ["data", "dest", "moved.txt"])
        step4.mem
    ++ nodeIdChecks "step 4 old nodeId absent" ["data", "src.txt"] none step4.mem
    ++ [ checkBool "step 4 cache lacks owner src.txt"
           (!cacheHas step4.mem owner ["data", "src.txt"])
       , checkBool "step 4 cache lacks owner dest moved"
           (!cacheHas step4.mem owner ["data", "dest", "moved.txt"])
       , checkBool "step 4 cache lacks other dest moved"
           (!cacheHas step4.mem other ["data", "dest", "moved.txt"])
       , checkBool "step 4 cache retains owner keep"
           (cacheHas step4.mem owner ["data", "keep.txt"])
       , checkEq "step 4 handles unchanged" step3.mem.handles step4.mem.handles
       , checkEq "step 4 clock binds 1" (1 : UInt64) step4.mem.clock
       , checkEq "step 4 nextNodeId binds 18" (18 : NodeId) step4.mem.nextNodeId
       , listEqCase "step 4 list data excludes src.txt" listDataStep4
           (listOf step4.mem ["data"])
       , listEqCase "step 4 list dest includes moved.txt" listDestStep4
           (listOf step4.mem ["data", "dest"]) ]
    ++ okWriteChecks "step 5 write moved via fh1" 28 1 step5
    ++ entryChecks "step 5 moved entry version 3" entryMovedV3 step5.mem
    ++ [ checkEq "step 5 clock binds 2" (2 : UInt64) step5.mem.clock
       , checkEq "step 5 handles unchanged" step4.mem.handles step5.mem.handles ]
    ++ dataChecks "step 6 read live moved fh1" 29 (bytesOf [88, 2, 3]) step6
    ++ stateChecks "step 6 read unchanged" step5.mem step6
    ++ dataChecks "step 7 read pinned snapshot fh2" 30 (bytesOf [1, 2, 3]) step7
    ++ stateChecks "step 7 read unchanged" step6.mem step7
    ++ errorStateChecks "step 8 rename missing source noent" 31 .noent step7.mem step8
    ++ errorStateChecks "step 9 rename invalid old name inval" 32 .inval step8.mem step9
    ++ errorStateChecks "step 10 rename invalid new name inval" 33 .inval step9.mem step10
    ++ errorStateChecks "step 11 rename long new name nametoolong" 34 .nametoolong
        step10.mem step11
    ++ errorStateChecks "step 12 rename2 exchange notsupp" 35 .notsupp step11.mem step12
    ++ errorStateChecks "step 13 rename2 whiteout notsupp" 36 .notsupp step12.mem step13
    ++ errorStateChecks "step 14 rename2 unknown flag notsupp" 37 .notsupp step13.mem step14
    ++ errorStateChecks "step 15 rename2 combined unsupported notsupp" 38 .notsupp
        step14.mem step15
    ++ errorStateChecks "step 16 rename reserved source rofs" 39 .rofs step15.mem step16
    ++ errorStateChecks "step 17 rename reserved target rofs" 40 .rofs step16.mem step17
    ++ errorStateChecks "step 18 rename deny-parent perm" 41 .perm step17.mem step18
    ++ errorStateChecks "step 19 rename noexec-parent acces" 42 .acces step18.mem step19
    ++ errorStateChecks "step 20 rename ro-parent rofs" 43 .rofs step19.mem step20
    ++ errorStateChecks "step 21 rename2 noreplace collision exist" 44 .exist
        step20.mem step21
    ++ okEmptyChecksW "step 22 rename same path no-op" 45 step22
    ++ stateChecks "step 22 no-op state unchanged" step21.mem step22
    ++ okEmptyChecksW "step 23 rename2 same path no-op" 46 step23
    ++ stateChecks "step 23 no-op state unchanged" step22.mem step23
    ++ errorStateChecks "step 24 file over directory isdir" 47 .isdir step23.mem step24
    ++ errorStateChecks "step 25 directory over file notdir" 48 .notdir step24.mem step25
    ++ errorStateChecks "step 26 directory over nonempty notempty" 49 .notempty
        step25.mem step26
    ++ okEmptyChecksW "step 27 rename dir over meta-only dir" 50 step27
    ++ entryAbsentChecks "step 27 dir-src absent" ["data", "dir-src"] step27.mem
    ++ entryAbsentChecks "step 27 child absent"
        ["data", "dir-src", "child.txt"] step27.mem
    ++ entryAbsentChecks "step 27 sub absent" ["data", "dir-src", "sub"] step27.mem
    ++ entryAbsentChecks "step 27 grand absent"
        ["data", "dir-src", "sub", "grand.txt"] step27.mem
    ++ entryChecks "step 27 meta-only dir moved" entryMetaOnlyDir step27.mem
    ++ entryChecks "step 27 meta-only child moved" entryMetaOnlyChild step27.mem
    ++ entryChecks "step 27 meta-only sub moved" entryMetaOnlySub step27.mem
    ++ entryChecks "step 27 meta-only grand moved" entryMetaOnlyGrand step27.mem
    ++ nodeIdChecks "step 27 meta-only nodeId" ["data", "dest", "meta-only"]
        (some (7 : NodeId)) step27.mem
    ++ nodeIdChecks "step 27 child nodeId"
        ["data", "dest", "meta-only", "child.txt"] (some (8 : NodeId)) step27.mem
    ++ nodeIdChecks "step 27 sub nodeId"
        ["data", "dest", "meta-only", "sub"] (some (9 : NodeId)) step27.mem
    ++ nodeIdChecks "step 27 grand nodeId"
        ["data", "dest", "meta-only", "sub", "grand.txt"] (some (10 : NodeId))
        step27.mem
    ++ nodeIdChecks "step 27 old dir-src nodeId absent" ["data", "dir-src"] none
        step27.mem
    ++ nodeIdChecks "step 27 old child nodeId absent"
        ["data", "dir-src", "child.txt"] none step27.mem
    ++ nodeIdChecks "step 27 old sub nodeId absent" ["data", "dir-src", "sub"] none
        step27.mem
    ++ nodeIdChecks "step 27 old grand nodeId absent"
        ["data", "dir-src", "sub", "grand.txt"] none step27.mem
    ++ nodePathChecks "step 27 target binding stale" 13 none step27.mem
    ++ [ checkEq "step 27 metadata old dir-src absent"
           (none : Option Provider.Metadata)
           (metaOf step27.mem owner ["data", "dir-src"])
       , checkEq "step 27 metadata old sub absent"
           (none : Option Provider.Metadata)
           (metaOf step27.mem owner ["data", "dir-src", "sub"])
       , checkEq "step 27 metadata moved meta-only binds source record"
           (some { version := 1, entries := [("k", "v")] })
           (metaOf step27.mem owner ["data", "dest", "meta-only"])
       , checkEq "step 27 metadata moved sub binds source record"
           (some { version := 2, entries := [("m", "n")] })
           (metaOf step27.mem owner ["data", "dest", "meta-only", "sub"])
       , checkEq "step 27 metadata dest retained"
           (some { version := 3, entries := [("p", "q")] })
           (metaOf step27.mem owner ["data", "dest"])
       , checkBool "step 27 no version 5 metadata record remains"
           (!step27.mem.provider.metadata.any
             (fun record => record.metadata.version == 5))
       , checkBool "step 27 cache lacks owner dir-src"
           (!cacheHas step27.mem owner ["data", "dir-src"])
       , checkBool "step 27 cache lacks owner dir-src child"
           (!cacheHas step27.mem owner ["data", "dir-src", "child.txt"])
       , checkBool "step 27 cache lacks owner meta-only"
           (!cacheHas step27.mem owner ["data", "dest", "meta-only"])
       , checkBool "step 27 cache lacks owner meta-only child"
           (!cacheHas step27.mem owner ["data", "dest", "meta-only", "child.txt"])
       , checkBool "step 27 cache retains dir-src-keep"
           (cacheHas step27.mem owner ["data", "dir-src-keep"])
       , checkEq "step 27 clock binds 2" (2 : UInt64) step27.mem.clock
       , checkEq "step 27 nextNodeId binds 18" (18 : NodeId) step27.mem.nextNodeId
       , checkEq "step 27 handles unchanged" step26.mem.handles step27.mem.handles
       , listEqCase "step 27 list data excludes dir-src" listDataStep27
           (listOf step27.mem ["data"])
       , listEqCase "step 27 list dest includes meta-only" listDestStep27
           (listOf step27.mem ["data", "dest"]) ]
    ++ okWriteChecks "step 28 write moved descendant fh4" 51 1 step28
    ++ entryChecks "step 28 moved child entry version 2" entryMetaOnlyChildV2
        step28.mem
    ++ [ checkEq "step 28 clock binds 3" (3 : UInt64) step28.mem.clock
       , checkEq "step 28 handles unchanged" step27.mem.handles step28.mem.handles ]
    ++ dataChecks "step 29 read moved child fh4" 52 (bytesOf [77, 8]) step29
    ++ stateChecks "step 29 read unchanged" step28.mem step29
    ++ okEmptyChecksW "step 30 rename other over target" 53 step30
    ++ entryAbsentChecks "step 30 other absent" ["data", "other.txt"] step30.mem
    ++ entryChecks "step 30 target binds source entry" entryTargetStep30 step30.mem
    ++ nodeIdChecks "step 30 target nodeId" ["data", "target.txt"] (some (6 : NodeId))
        step30.mem
    ++ nodePathChecks "step 30 target nodePath" 6 (some ["data", "target.txt"])
        step30.mem
    ++ nodeIdChecks "step 30 other nodeId absent" ["data", "other.txt"] none step30.mem
    ++ nodePathChecks "step 30 replaced target binding stale" 5 none step30.mem
    ++ [ checkBool "step 30 cache lacks owner other.txt"
           (!cacheHas step30.mem owner ["data", "other.txt"])
       , checkBool "step 30 cache lacks owner target.txt"
           (!cacheHas step30.mem owner ["data", "target.txt"])
       , checkBool "step 30 cache retains owner keep.txt"
           (cacheHas step30.mem owner ["data", "keep.txt"])
       , checkEq "step 30 clock binds 3" (3 : UInt64) step30.mem.clock
       , checkEq "step 30 nextNodeId binds 18" (18 : NodeId) step30.mem.nextNodeId
       , checkEq "step 30 handles unchanged" step29.mem.handles step30.mem.handles
       , listEqCase "step 30 list data excludes other includes target" listDataStep30
           (listOf step30.mem ["data"]) ]
    ++ errorStateChecks "step 31 write dangling fh3 badf" 54 .badf step30.mem step31
    ++ errorStateChecks "step 32 read dangling fh3 badf" 55 .badf step31.mem step32
    ++ (match step33.result with
        | .ok (.entry entry) =>
          [ checkEq "step 33 mkdir entryOut binds expected" entryOut33 entry ]
        | other =>
          [ failCase "step 33 mkdir entry reply"
              s!"expected ok entry reply, observed {repr other}" ])
    ++ outHeaderChecks "step 33 mkdir spare-dir" 56
        (Fuse.outHeaderSize + Fuse.entryOutSize) step33.result
    ++ entryChecks "step 33 spare-dir entry" entrySpareDir step33.mem
    ++ nodeIdChecks "step 33 spare-dir nodeId" ["data", "spare-dir"]
        (some (18 : NodeId)) step33.mem
    ++ [ checkEq "step 33 nextNodeId binds 19" (19 : NodeId) step33.mem.nextNodeId
       , checkEq "step 33 clock binds 4" (4 : UInt64) step33.mem.clock
       , checkEq "step 33 handles unchanged" step32.mem.handles step33.mem.handles ]
    ++ okEmptyChecksW "step 34 rename dir over empty dir" 57 step34
    ++ entryAbsentChecks "step 34 spare-dir absent" ["data", "spare-dir"] step34.mem
    ++ entryChecks "step 34 empty-dir binds source entry" entryEmptyDirStep34
        step34.mem
    ++ nodeIdChecks "step 34 empty-dir nodeId" ["data", "dest", "empty-dir"]
        (some (18 : NodeId)) step34.mem
    ++ nodeIdChecks "step 34 spare-dir nodeId absent" ["data", "spare-dir"] none
        step34.mem
    ++ nodePathChecks "step 34 replaced empty-dir binding stale" 12 none step34.mem
    ++ [ checkBool "step 34 cache lacks owner spare-dir"
           (!cacheHas step34.mem owner ["data", "spare-dir"])
       , checkBool "step 34 cache lacks owner dest empty-dir"
           (!cacheHas step34.mem owner ["data", "dest", "empty-dir"])
       , checkBool "step 34 cache retains owner keep.txt"
           (cacheHas step34.mem owner ["data", "keep.txt"])
       , checkEq "step 34 clock binds 4" (4 : UInt64) step34.mem.clock
       , checkEq "step 34 nextNodeId binds 19" (19 : NodeId) step34.mem.nextNodeId
       , checkEq "step 34 handles unchanged" step33.mem.handles step34.mem.handles ]
    ++ errorStateChecks "step 35 rename into own descendant inval" 58 .inval
        step34.mem step35
    ++ errorStateChecks "step 36 old root alias busy" 59 .busy step35.mem step36
    ++ errorStateChecks "step 37 new root alias busy" 60 .busy step36.mem step37
    ++ okEmptyChecksW "step 38 rename2 noreplace absent target" 61 step38
    ++ entryAbsentChecks "step 38 keep.txt absent" ["data", "keep.txt"] step38.mem
    ++ entryChecks "step 38 moved-keep entry" entryMovedKeep step38.mem
    ++ nodeIdChecks "step 38 moved-keep nodeId" ["data", "dest", "moved-keep.txt"]
        (some (17 : NodeId)) step38.mem
    ++ nodePathChecks "step 38 moved-keep nodePath" 17
        (some ["data", "dest", "moved-keep.txt"]) step38.mem
    ++ nodeIdChecks "step 38 old keep nodeId absent" ["data", "keep.txt"] none
        step38.mem
    ++ [ checkBool "step 38 cache lacks owner keep.txt"
           (!cacheHas step38.mem owner ["data", "keep.txt"])
       , checkBool "step 38 cache lacks owner dest moved-keep"
           (!cacheHas step38.mem owner ["data", "dest", "moved-keep.txt"])
       , checkBool "step 38 cache retains dir-src-keep"
           (cacheHas step38.mem owner ["data", "dir-src-keep"])
       , checkEq "step 38 clock binds 4" (4 : UInt64) step38.mem.clock
       , checkEq "step 38 nextNodeId binds 19" (19 : NodeId) step38.mem.nextNodeId
       , checkEq "step 38 handles unchanged" step37.mem.handles step38.mem.handles ]
    ++ okEmptyChecksW "step 39 rename2 moved-keep to final" 62 step39
    ++ entryAbsentChecks "step 39 dest moved-keep absent"
        ["data", "dest", "moved-keep.txt"] step39.mem
    ++ entryChecks "step 39 final-keep entry" entryFinalKeep step39.mem
    ++ nodeIdChecks "step 39 final-keep nodeId" ["data", "final-keep.txt"]
        (some (17 : NodeId)) step39.mem
    ++ nodePathChecks "step 39 final-keep nodePath" 17
        (some ["data", "final-keep.txt"]) step39.mem
    ++ nodeIdChecks "step 39 dest moved-keep nodeId absent"
        ["data", "dest", "moved-keep.txt"] none step39.mem
    ++ [ checkBool "step 39 cache lacks owner dest moved-keep"
           (!cacheHas step39.mem owner ["data", "dest", "moved-keep.txt"])
       , checkBool "step 39 cache lacks owner final-keep"
           (!cacheHas step39.mem owner ["data", "final-keep.txt"])
       , checkBool "step 39 cache retains dir-src-keep"
           (cacheHas step39.mem owner ["data", "dir-src-keep"])
       , checkEq "step 39 metadata dest retained"
           (some { version := 3, entries := [("p", "q")] })
           (metaOf step39.mem owner ["data", "dest"])
       , checkEq "step 39 clock binds 4" (4 : UInt64) step39.mem.clock
       , checkEq "step 39 nextNodeId binds 19" (19 : NodeId) step39.mem.nextNodeId
       , checkEq "step 39 handles unchanged" step38.mem.handles step39.mem.handles
       , checkEq "step 39 nextFh binds 5" (5 : UInt64) step39.mem.handles.nextFh ]
  { name := "WM6b", cases := cases }

-- WM7a -----------------------------------------------------------------------------------------

def wm7aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let scope : Provider.UserScope := { uid := 1000, gid := 2000 }
  let dirAttrA : NodeAttr :=
    { ino := 10, size := 0, mode := 0x1ed, nlink := 2, uid := 0, gid := 0,
      mtime := 1, mtimeNsec := 0 }
  let fileAttrA : NodeAttr :=
    { ino := 20, size := 4, mode := 0x124, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fileContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3, 4] }
  let resolved : Provider.Resolution :=
    .found { kind := .virtual fileContent, attr := fileAttrA, openPolicy := .mode } .none
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, openPolicy := .mode, attr := dirAttrA }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "file.txt"], kind := .virtual fileContent,
        openPolicy := .mode, attr := fileAttrA }
  let flushRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := RequestBody.flush
        { fh := fh, unused := 0, padding := 0, lockOwner := 0 } }
  let fsyncRequest (unique fh : UInt64) (flags uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := RequestBody.fsync
        { fh := fh, fsyncFlags := flags, padding := 0 } }
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 node2 uid gid "file.txt"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let op4 := openFlagsRequest 4 node3 0x0 uid gid
  let run4 := driveRequest run3.session run3.mem op4
  let fh1 := openFhOf run4.result
  let od5 := opendirRequest 5 node2 uid gid
  let run5 := driveRequest run4.session run4.mem od5
  let dirFh1 := openFhOf run5.result
  let od6 := opendirRequest 6 node2 uid gid
  let run6 := driveRequest run5.session run5.mem od6
  let dirFh2 := openFhOf run6.result
  let setupState := run6.mem
  let req10 := flushRequest 10 fh1 uid gid
  let step1 := driveRequest run6.session setupState req10
  let req11 := flushRequest 11 dirFh2 uid gid
  let step2 := driveRequest step1.session step1.mem req11
  let req12 := flushRequest 12 99 uid gid
  let step3 := driveRequest step2.session step2.mem req12
  let req13 := fsyncRequest 13 fh1 0 uid gid
  let step4 := driveRequest step3.session step3.mem req13
  let req14 := fsyncRequest 14 fh1 1 uid gid
  let step5 := driveRequest step4.session step4.mem req14
  let req15 := fsyncRequest 15 dirFh2 0 uid gid
  let step6 := driveRequest step5.session step5.mem req15
  let req16 := fsyncRequest 16 99 0 uid gid
  let step7 := driveRequest step6.session step6.mem req16
  let req17 := fsyncRequest 17 fh1 2 uid gid
  let step8 := driveRequest step7.session step7.mem req17
  let req18 := fsyncRequest 18 fh1 3 uid gid
  let step9 := driveRequest step8.session step8.mem req18
  let req19 := fsyncRequest 19 fh1 0xffffffff uid gid
  let step10 := driveRequest step9.session step9.mem req19
  let req20 := fsyncRequest 20 99 2 uid gid
  let step11 := driveRequest step10.session step10.mem req20
  let req21 := readRequest 21 fh1 0 16 uid gid
  let step12 := driveRequest step11.session step11.mem req21
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let openChecks (label : String) (unique expectedFh : UInt64)
      (run : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun out =>
      [ checkEq s!"{label} fh binds expected" expectedFh out.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) out.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state equals setup" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider ]
  let emptyReplyChecks (label : String) (result : Except Errno Reply) : List CheckCase :=
    match result with
    | .ok reply => [ checkEq s!"{label} reply binds empty" Reply.empty reply ]
    | .error errno =>
      [ failCase s!"{label} reply" s!"expected ok empty reply, observed error {repr errno}" ]
  let okEmptyStepChecks (label : String) (unique : UInt64)
      (run : KernelRun) : List CheckCase :=
    emptyReplyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label setupState run
    ++ [ checkEq s!"{label} resolution unchanged" resolved
           (Fuse.Provider.resolve run.mem.provider scope ["data", "file.txt"]) ]
  let errorStepChecks (label : String) (unique : UInt64) (errno : Errno)
      (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label setupState run
    ++ [ checkEq s!"{label} resolution unchanged" resolved
           (Fuse.Provider.resolve run.mem.provider scope ["data", "file.txt"]) ]
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks ++ step12.checks
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup file.txt" 3 3 run3
    ++ openChecks "setup open file.txt read-intent" 4 1 run4
    ++ openChecks "setup opendir data first" 5 1 run5
    ++ openChecks "setup opendir data second" 6 2 run6
    ++ [ checkEq "lookup binds node2" (2 : UInt64) node2
       , checkEq "lookup binds node3" (3 : UInt64) node3
       , checkEq "setup fh1 binds open1" (1 : UInt64) fh1
       , checkEq "setup dirFh1 binds opendir1" (1 : UInt64) dirFh1
       , checkEq "setup dirFh2 binds opendir2" (2 : UInt64) dirFh2
       , checkEq "setup nextNodeId binds 5" (5 : NodeId) setupState.nextNodeId
       , checkEq "setup nextFh binds 2" (2 : UInt64) setupState.handles.nextFh
       , checkEq "setup nextDirFh binds 3" (3 : UInt64) setupState.nextDirFh
       , checkEq "setup handle fh1 binds virtual snapshot"
           (some ({ fh := 1, nodeId := 3, payload := HandlePayload.virtual fileContent } : Handle))
           (setupState.handles.findHandle? 1)
       , checkEq "setup handle fh2 absent from file handles" (none : Option Handle)
           (setupState.handles.findHandle? 2)
       , checkEq "setup file handle list binds only fh1" [1]
           (setupState.handles.handles.map (fun handle => handle.fh))
       , checkEq "setup directory handles bind fh1 and fh2 nodes"
           [(1, 2), (2, 2)]
           (setupState.dirHandles.map (fun handle => (handle.fh, handle.nodeId)))
       , checkEq "setup nodeId binds data" (some (2 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data"])
       , checkEq "setup nodeId binds file.txt" (some (3 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "file.txt"])
       , checkEq "setup nodePath binds file.txt" (some ["data", "file.txt"])
           (Fuse.Mem.nodePath? setupState 3)
       , checkEq "setup resolution binds virtual target" resolved
           (Fuse.Provider.resolve setupState.provider scope ["data", "file.txt"]) ]
    ++ okEmptyStepChecks "step 1 flush known file handle" 10 step1
    ++ errorStepChecks "step 2 flush directory handle badf" 11 .badf step2
    ++ errorStepChecks "step 3 flush unknown handle badf" 12 .badf step3
    ++ okEmptyStepChecks "step 4 fsync known file handle flags 0" 13 step4
    ++ okEmptyStepChecks "step 5 fsync known file handle flags datasync" 14 step5
    ++ errorStepChecks "step 6 fsync directory handle badf" 15 .badf step6
    ++ errorStepChecks "step 7 fsync unknown handle badf" 16 .badf step7
    ++ errorStepChecks "step 8 fsync unknown flag bit inval" 17 .inval step8
    ++ errorStepChecks "step 9 fsync datasync plus unknown bit inval" 18 .inval step9
    ++ errorStepChecks "step 10 fsync all flag bits inval" 19 .inval step10
    ++ errorStepChecks "step 11 fsync unknown handle invalid flags badf" 20 .badf step11
    ++ okDataChecks "step 12 read known file handle" step12.result (fun bytes =>
         [ checkBytesEq "step 12 read bytes bind content" (bytesOf [1, 2, 3, 4]) bytes ])
    ++ outHeaderChecks "step 12 read" 21 (Fuse.outHeaderSize + 4) step12.result
    ++ stateChecks "step 12 read" setupState step12
    ++ [ checkEq "step 12 resolution unchanged" resolved
           (Fuse.Provider.resolve step12.mem.provider scope ["data", "file.txt"]) ]
  { name := "WM7a", cases := cases }

-- WM7b -----------------------------------------------------------------------------------------

def wm7bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let owner : Provider.UserScope := { uid := 1000, gid := 2000 }
  let other : Provider.UserScope := { uid := 1500, gid := 3000 }
  let dirAttrB (ino mtime : UInt64) : NodeAttr :=
    { ino := ino, size := 0, mode := 0x1ed, nlink := 2, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let fileAttrB (ino size mtime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := 0x1b6, nlink := 1, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0 }
  let na (ino size : UInt64) (mode : UInt32) (nlink : UInt32)
      (mtime atime ctime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := mode, nlink := nlink, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0, atime := atime, atimeNsec := 0, ctime := ctime,
      ctimeNsec := 0 }
  let mkEntry (path : Path) (kind : NodeKind) (attr : NodeAttr) : Provider.Entry :=
    { path := path, kind := kind, attr := attr, openPolicy := .mode, writable := true }
  let entryData := mkEntry ["data"] .directory (dirAttrB 10 1)
  let entryWfileInitial :=
    mkEntry ["data", "wfile"] (.virtual { version := 1, data := bytesOf [1, 2, 3, 4] })
      (fileAttrB 20 4 10)
  let entryWfile2Initial :=
    mkEntry ["data", "wfile2"] (.virtual { version := 1, data := bytesOf [5, 6] })
      (fileAttrB 21 2 11)
  let entryTruncInitial :=
    mkEntry ["data", "trunc"] (.virtual { version := 1, data := bytesOf [7, 8, 9] })
      (fileAttrB 22 3 12)
  let entryUnlinkInitial :=
    mkEntry ["data", "unlink-me.txt"] (.virtual { version := 1, data := bytesOf [13] })
      (fileAttrB 40 1 17)
  let entryRmdirInitial := mkEntry ["data", "rmdir-me"] .directory (dirAttrB 41 18)
  let entryDirInitial := mkEntry ["data", "dir"] .directory (dirAttrB 30 13)
  let entryChildInitial :=
    mkEntry ["data", "dir", "child.txt"] (.virtual { version := 1, data := bytesOf [10, 11] })
      (fileAttrB 31 2 14)
  let entrySubInitial := mkEntry ["data", "dir", "sub"] .directory (dirAttrB 32 15)
  let entryLeafInitial :=
    mkEntry ["data", "dir", "sub", "leaf.txt"] (.virtual { version := 1, data := bytesOf [12] })
      (fileAttrB 33 1 16)
  let entries : List Provider.Entry :=
    [ entryData, entryWfileInitial, entryWfile2Initial, entryTruncInitial,
      entryUnlinkInitial, entryRmdirInitial, entryDirInitial, entryChildInitial,
      entrySubInitial, entryLeafInitial ]
  let cacheSpecs : List (Provider.UserScope × Path) :=
    [ (owner, ["data", "wfile"]), (other, ["data", "wfile"]),
      (owner, ["data", "wfile-keep"]),
      (owner, ["data", "wfile2"]), (other, ["data", "wfile2"]),
      (owner, ["data", "wfile2-keep"]),
      (owner, ["data", "trunc"]), (other, ["data", "trunc"]),
      (owner, ["data", "trunc-keep"]),
      (owner, ["data", "new.txt"]), (other, ["data", "new.txt"]),
      (owner, ["data", "new.txt", "child"]), (owner, ["data", "new-keep"]),
      (owner, ["data", "newdir"]), (other, ["data", "newdir", "sub"]),
      (owner, ["data", "newdir-keep"]),
      (owner, ["data", "unlink-me.txt"]), (other, ["data", "unlink-me.txt"]),
      (owner, ["data", "unlink-keep"]),
      (owner, ["data", "rmdir-me"]), (other, ["data", "rmdir-me"]),
      (owner, ["data", "rmdir-me", "nested"]), (owner, ["data", "rmdir-keep"]),
      (owner, ["data", "dir"]), (other, ["data", "dir"]),
      (owner, ["data", "dir", "sub"]), (other, ["data", "dir", "sub", "leaf.txt"]),
      (owner, ["data", "moved-dir"]), (owner, ["data", "moved-dir", "sub"]),
      (owner, ["data", "dir-keep"]) ]
  let state : Fuse.Mem.State :=
    let sBase := entries.foldl (fun st entry => Fuse.Mem.putBaseEntry st entry) Fuse.Mem.empty
    let sMeta :=
      let s := Fuse.Mem.putMetadata sBase owner ["data", "dir"]
        { version := 1, entries := [("a", "b")] }
      let s := Fuse.Mem.putMetadata s owner ["data", "dir", "sub"]
        { version := 2, entries := [("c", "d")] }
      let s := Fuse.Mem.putMetadata s owner ["data", "rmdir-me"]
        { version := 3, entries := [("e", "f")] }
      let s := Fuse.Mem.putMetadata s owner ["data", "rmdir-me", "nested"]
        { version := 4, entries := [("g", "h")] }
      Fuse.Mem.putMetadata s owner ["data", "other"]
        { version := 5, entries := [("i", "j")] }
    cacheSpecs.foldl (fun st spec => Fuse.Mem.markCached st spec.1 spec.2 0) sMeta
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 node2 uid gid "wfile"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let lk4 := lookupRequest 4 node2 uid gid "wfile2"
  let run4 := driveRequest run3.session run3.mem lk4
  let node4 := entryNodeIdOf run4.result
  let lk5 := lookupRequest 5 node2 uid gid "trunc"
  let run5 := driveRequest run4.session run4.mem lk5
  let node5 := entryNodeIdOf run5.result
  let lk6 := lookupRequest 6 node2 uid gid "unlink-me.txt"
  let run6 := driveRequest run5.session run5.mem lk6
  let node6 := entryNodeIdOf run6.result
  let lk7 := lookupRequest 7 node2 uid gid "dir"
  let run7 := driveRequest run6.session run6.mem lk7
  let node7 := entryNodeIdOf run7.result
  let setupState := run7.mem
  let req20 := openFlagsRequest 20 node3 0x1 uid gid
  let step1 := driveRequest run7.session setupState req20
  let fh1 := openFhOf step1.result
  let req21 := writeRequest 21 fh1 1 2 (bytesOf [9, 9]) uid gid
  let step2 := driveRequest step1.session step1.mem req21
  let req22 := writeRequest 22 fh1 0 0 emptyBytes uid gid
  let step3 := driveRequest step2.session step2.mem req22
  let req23 := openFlagsRequest 23 node4 0x201 uid gid
  let step4 := driveRequest step3.session step3.mem req23
  let fh2 := openFhOf step4.result
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0, mtime := 0,
      ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0,
      uid := 0, gid := 0, unused5 := 0 }
  let req24 := setattrRequest 24 node5 uid gid
    { sa0 with valid := fattrSize, size := 2 }
  let step5 := driveRequest step4.session step4.mem req24
  let req25 := setattrRequest 25 node5 uid gid
    { sa0 with valid := fattrSize, size := 2 }
  let step6 := driveRequest step5.session step5.mem req25
  let req26 := createRequest 26 node2 uid gid 0x41 0x1b6 0 "new.txt".toUTF8
  let step7 := driveRequest step6.session step6.mem req26
  let req27 := mkdirRequest 27 node2 uid gid 0x1ed 0 "newdir".toUTF8
  let step8 := driveRequest step7.session step7.mem req27
  let req28 := unlinkRequest 28 node2 uid gid "unlink-me.txt".toUTF8
  let step9 := driveRequest step8.session step8.mem req28
  let req29 := rmdirRequest 29 node2 uid gid "rmdir-me".toUTF8
  let step10 := driveRequest step9.session step9.mem req29
  let req30 := renameRequest 30 node2 node2 uid gid "dir".toUTF8 "moved-dir".toUTF8
  let step11 := driveRequest step10.session step10.mem req30
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Fuse.Provider.findEntry? m.provider path
  let cacheHas (m : Fuse.Mem.State) (scope : Provider.UserScope) (path : Path) : Bool :=
    m.provider.cache.any (fun cached => cached.scope == scope && cached.path == path)
  let metaOf (m : Fuse.Mem.State) (scope : Provider.UserScope)
      (dir : Path) : Option Provider.Metadata :=
    (m.provider.metadata.find?
      (fun record => record.scope == scope && record.path == dir)).map
      (fun record => record.metadata)
  let mkAttr (ino size atime mtime ctime : UInt64)
      (atimensec mtimensec ctimensec : UInt32) (mode nlink uid gid : UInt32) : Fuse.Attr :=
    { ino := ino, size := size, blocks := 0, atime := atime, mtime := mtime,
      ctime := ctime, atimensec := atimensec, mtimensec := mtimensec,
      ctimensec := ctimensec, mode := mode, nlink := nlink, uid := uid, gid := gid,
      rdev := 0, blksize := 4096, flags := 0 }
  let mkEntryOut (nodeid : UInt64) (attr : Fuse.Attr) : EntryOut :=
    { nodeid := nodeid, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr }
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let okOpenChecksW (label : String) (unique expectedFh : UInt64)
      (run : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun out =>
      [ checkEq s!"{label} fh binds expected" expectedFh out.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) out.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
  let okWriteChecks (label : String) (unique : UInt64) (expectedSize : UInt32)
      (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.write out) =>
      [ checkEq s!"{label} write size binds expected" expectedSize out.size
      , checkEq s!"{label} write padding zero" (0 : UInt32) out.padding ]
      ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize) run.result
    | other =>
      [ failCase s!"{label} write reply"
          s!"expected ok write reply, observed {repr other}" ]
  let okAttrOutChecks (label : String) (unique : UInt64) (expected : AttrOut)
      (run : KernelRun) : List CheckCase :=
    okAttrChecks label run.result (fun out =>
      [ checkEq s!"{label} attrOut binds expected" expected out ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.attrOutSize) run.result
  let okEntryOutChecks (label : String) (unique : UInt64) (expected : EntryOut)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} entryOut binds expected" expected entry ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let okCreateChecks (label : String) (unique : UInt64) (expectedEntry : EntryOut)
      (expectedOpen : OpenOut) (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.create entry openOut) =>
      [ checkEq s!"{label} entryOut binds expected" expectedEntry entry
      , checkEq s!"{label} openOut binds expected" expectedOpen openOut ]
      ++ outHeaderChecks label unique
          (Fuse.outHeaderSize + Fuse.entryOutSize + Fuse.openOutSize) run.result
    | other =>
      [ failCase s!"{label} create reply"
          s!"expected ok create reply, observed {repr other}" ]
  let okEmptyChecksW (label : String) (unique : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      [ checkEq s!"{label} entry binds expected" expected entry ]
    | none =>
      [ failCase s!"{label} entry" s!"expected some {repr expected}, observed none" ]
  let entryAbsentChecks (label : String) (path : Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} entry absent" (none : Option Provider.Entry)
        (entryOf path m) ]
  let notFoundChecks (label : String) (path : Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} resolve notFound" Resolution.notFound
        (Fuse.Provider.resolve m.provider owner path) ]
  let nodeIdChecks (label : String) (path : Path) (expected : Option NodeId)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodeId binds expected" expected (Fuse.Mem.nodeId? m path) ]
  let nodePathChecks (label : String) (nodeId : NodeId) (expected : Option Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodePath binds expected" expected
        (Fuse.Mem.nodePath? m nodeId) ]
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let entryWfileStep2 :=
    mkEntry ["data", "wfile"] (.virtual { version := 2, data := bytesOf [1, 9, 9, 4] })
      (na 20 4 0x1b6 1 1 0 1)
  let entryWfile2Step4 :=
    mkEntry ["data", "wfile2"] (.virtual { version := 2, data := emptyBytes })
      (na 21 0 0x1b6 1 2 0 2)
  let entryTruncStep5 :=
    mkEntry ["data", "trunc"] (.virtual { version := 2, data := bytesOf [7, 8] })
      (na 22 2 0x1b6 1 3 0 3)
  let entryNewTxtStep7 :=
    mkEntry ["data", "new.txt"] (.virtual { version := 1, data := emptyBytes })
      (na 8 0 0x1b6 1 4 4 4)
  let entryNewDirStep8 := mkEntry ["data", "newdir"] .directory (na 9 0 0x1ed 2 5 5 5)
  let entryMovedDir :=
    mkEntry ["data", "moved-dir"] .directory (na 30 0 0x1ed 2 13 0 0)
  let entryMovedChild :=
    mkEntry ["data", "moved-dir", "child.txt"]
      (.virtual { version := 1, data := bytesOf [10, 11] })
      (na 31 2 0x1b6 1 14 0 0)
  let entryMovedSub :=
    mkEntry ["data", "moved-dir", "sub"] .directory (na 32 0 0x1ed 2 15 0 0)
  let entryMovedLeaf :=
    mkEntry ["data", "moved-dir", "sub", "leaf.txt"]
      (.virtual { version := 1, data := bytesOf [12] })
      (na 33 1 0x1b6 1 16 0 0)
  let attrOut5 : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0,
      attr := mkAttr 5 2 0 3 3 0 0 0 0x81b6 1 1000 2000 }
  let entryOut7 := mkEntryOut 8 (mkAttr 8 0 4 4 4 0 0 0 0x81b6 1 1000 2000)
  let openOut7 : OpenOut := { fh := 3, openFlags := 0, backingId := 0 }
  let entryOut8 := mkEntryOut 9 (mkAttr 9 0 5 5 5 0 0 0 0x41ed 2 1000 2000)
  let runChecks := initRun.checks
    ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks ++ run6.checks
    ++ run7.checks
    ++ step1.checks ++ step2.checks ++ step3.checks ++ step4.checks ++ step5.checks
    ++ step6.checks ++ step7.checks ++ step8.checks ++ step9.checks ++ step10.checks
    ++ step11.checks
  let setupCacheChecks : List CheckCase :=
    cacheSpecs.map (fun spec =>
      checkBool s!"setup cache present {repr spec.2}" (cacheHas setupState spec.1 spec.2))
  let setupResolveChecks : List CheckCase :=
    entries.map (fun entry =>
      checkEq s!"setup resolve {repr entry.path} binds target"
        (Resolution.found
          { kind := entry.kind, attr := entry.attr, openPolicy := entry.openPolicy,
            writable := entry.writable }
          .none)
        (Fuse.Provider.resolve setupState.provider owner entry.path))
  let setupMetaChecks : List CheckCase :=
    [ checkEq "setup metadata dir"
        (some ({ version := 1, entries := [("a", "b")] } : Provider.Metadata))
        (metaOf setupState owner ["data", "dir"])
    , checkEq "setup metadata dir sub"
        (some ({ version := 2, entries := [("c", "d")] } : Provider.Metadata))
        (metaOf setupState owner ["data", "dir", "sub"])
    , checkEq "setup metadata rmdir-me"
        (some ({ version := 3, entries := [("e", "f")] } : Provider.Metadata))
        (metaOf setupState owner ["data", "rmdir-me"])
    , checkEq "setup metadata rmdir-me nested"
        (some ({ version := 4, entries := [("g", "h")] } : Provider.Metadata))
        (metaOf setupState owner ["data", "rmdir-me", "nested"])
    , checkEq "setup metadata other"
        (some ({ version := 5, entries := [("i", "j")] } : Provider.Metadata))
        (metaOf setupState owner ["data", "other"]) ]
  let cases : List CheckCase := runChecks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup wfile" 3 3 run3
    ++ lookupChecks "lookup wfile2" 4 4 run4
    ++ lookupChecks "lookup trunc" 5 5 run5
    ++ lookupChecks "lookup unlink-me.txt" 6 6 run6
    ++ lookupChecks "lookup dir" 7 7 run7
    ++ [ checkEq "lookup binds node2" (2 : UInt64) node2
       , checkEq "lookup binds node3" (3 : UInt64) node3
       , checkEq "lookup binds node4" (4 : UInt64) node4
       , checkEq "lookup binds node5" (5 : UInt64) node5
       , checkEq "lookup binds node6" (6 : UInt64) node6
       , checkEq "lookup binds node7" (7 : UInt64) node7
       , checkEq "setup nextNodeId binds 8" (8 : NodeId) setupState.nextNodeId
       , checkEq "setup nextFh binds 1" (1 : UInt64) setupState.handles.nextFh
       , checkEq "setup nextDirFh binds 1" (1 : UInt64) setupState.nextDirFh
       , checkEq "setup clock binds 0" (0 : UInt64) setupState.clock
       , checkEq "setup handles empty" ([] : List Handle) setupState.handles.handles
       , checkEq "setup dirHandles empty" ([] : List Fuse.Mem.DirHandle) setupState.dirHandles ]
    ++ entries.flatMap (fun entry => entryChecks s!"setup {repr entry.path}" entry setupState)
    ++ setupResolveChecks
    ++ setupCacheChecks
    ++ setupMetaChecks
    ++ okOpenChecksW "step 1 open wfile write-intent" 20 1 step1
    ++ [ checkEq "step 1 fh binds 1" (1 : UInt64) fh1
       , checkEq "step 1 handle fh1 binds writable non-append"
           (some ({ fh := 1, nodeId := 3,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step1.mem 1)
       , checkEq "step 1 nextFh binds 2" (2 : UInt64) step1.mem.handles.nextFh
       , checkEq "step 1 provider equals setup" setupState.provider step1.mem.provider
       , checkEq "step 1 clock binds 0" (0 : UInt64) step1.mem.clock
       , checkEq "step 1 nodes unchanged" setupState.nodes step1.mem.nodes
       , checkEq "step 1 nextNodeId unchanged" setupState.nextNodeId step1.mem.nextNodeId
       , checkBool "step 1 cache keeps owner wfile" (cacheHas step1.mem owner ["data", "wfile"])
       , checkBool "step 1 cache keeps other wfile" (cacheHas step1.mem other ["data", "wfile"])
       , checkBool "step 1 cache keeps owner wfile-keep"
           (cacheHas step1.mem owner ["data", "wfile-keep"]) ]
    ++ entryChecks "step 1 wfile entry unchanged" entryWfileInitial step1.mem
    ++ okWriteChecks "step 2 write overwrite" 21 2 step2
    ++ [ checkEq "step 2 handles unchanged" step1.mem.handles step2.mem.handles
       , checkEq "step 2 clock binds 1" (1 : UInt64) step2.mem.clock
       , checkBool "step 2 cache lacks owner wfile" (!cacheHas step2.mem owner ["data", "wfile"])
       , checkBool "step 2 cache lacks other wfile" (!cacheHas step2.mem other ["data", "wfile"])
       , checkBool "step 2 cache retains owner wfile-keep"
           (cacheHas step2.mem owner ["data", "wfile-keep"]) ]
    ++ entryChecks "step 2 wfile entry" entryWfileStep2 step2.mem
    ++ okWriteChecks "step 3 zero-length write" 22 0 step3
    ++ stateChecks "step 3 zero-length write" step2.mem step3
    ++ [ checkEq "step 3 clock remains 1" (1 : UInt64) step3.mem.clock ]
    ++ okOpenChecksW "step 4 open wfile2 trunc" 23 2 step4
    ++ [ checkEq "step 4 fh binds 2" (2 : UInt64) fh2
       , checkEq "step 4 handle fh2 binds writable non-append"
           (some ({ fh := 2, nodeId := 4,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step4.mem 2)
       , checkEq "step 4 nextFh binds 3" (3 : UInt64) step4.mem.handles.nextFh
       , checkEq "step 4 clock binds 2" (2 : UInt64) step4.mem.clock
       , checkEq "step 4 handle fh1 retained"
           (some ({ fh := 1, nodeId := 3,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step4.mem 1)
       , checkBool "step 4 cache lacks owner wfile2"
           (!cacheHas step4.mem owner ["data", "wfile2"])
       , checkBool "step 4 cache lacks other wfile2"
           (!cacheHas step4.mem other ["data", "wfile2"])
       , checkBool "step 4 cache retains owner wfile2-keep"
           (cacheHas step4.mem owner ["data", "wfile2-keep"]) ]
    ++ entryChecks "step 4 wfile2 entry" entryWfile2Step4 step4.mem
    ++ okAttrOutChecks "step 5 setattr truncate" 24 attrOut5 step5
    ++ [ checkEq "step 5 clock binds 3" (3 : UInt64) step5.mem.clock
       , checkEq "step 5 handles unchanged" step4.mem.handles step5.mem.handles
       , checkBool "step 5 cache lacks owner trunc"
           (!cacheHas step5.mem owner ["data", "trunc"])
       , checkBool "step 5 cache lacks other trunc"
           (!cacheHas step5.mem other ["data", "trunc"])
       , checkBool "step 5 cache retains owner trunc-keep"
           (cacheHas step5.mem owner ["data", "trunc-keep"]) ]
    ++ entryChecks "step 5 trunc entry" entryTruncStep5 step5.mem
    ++ okAttrOutChecks "step 6 equal-size setattr no-op" 25 attrOut5 step6
    ++ stateChecks "step 6 equal-size setattr no-op" step5.mem step6
    ++ okCreateChecks "step 7 create new.txt" 26 entryOut7 openOut7 step7
    ++ [ checkEq "step 7 handle fh3 binds writable non-append"
           (some ({ fh := 3, nodeId := 8,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step7.mem 3)
       , checkEq "step 7 nextFh binds 4" (4 : UInt64) step7.mem.handles.nextFh
       , checkEq "step 7 nextNodeId binds 9" (9 : NodeId) step7.mem.nextNodeId
       , checkEq "step 7 clock binds 4" (4 : UInt64) step7.mem.clock
       , checkEq "step 7 nodeId new.txt" (some (8 : NodeId))
           (Fuse.Mem.nodeId? step7.mem ["data", "new.txt"])
       , checkEq "step 7 nodePath 8" (some ["data", "new.txt"])
           (Fuse.Mem.nodePath? step7.mem 8)
       , checkEq "step 7 handle fh1 retained"
           (some ({ fh := 1, nodeId := 3,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step7.mem 1)
       , checkEq "step 7 handle fh2 retained"
           (some ({ fh := 2, nodeId := 4,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf step7.mem 2)
       , checkBool "step 7 cache lacks owner new.txt"
           (!cacheHas step7.mem owner ["data", "new.txt"])
       , checkBool "step 7 cache lacks other new.txt"
           (!cacheHas step7.mem other ["data", "new.txt"])
       , checkBool "step 7 cache lacks owner new.txt child"
           (!cacheHas step7.mem owner ["data", "new.txt", "child"])
       , checkBool "step 7 cache retains owner new-keep"
           (cacheHas step7.mem owner ["data", "new-keep"]) ]
    ++ entryChecks "step 7 new.txt entry" entryNewTxtStep7 step7.mem
    ++ okEntryOutChecks "step 8 mkdir newdir" 27 entryOut8 step8
    ++ [ checkEq "step 8 nextNodeId binds 10" (10 : NodeId) step8.mem.nextNodeId
       , checkEq "step 8 nextFh binds 4 unchanged" (4 : UInt64) step8.mem.handles.nextFh
       , checkEq "step 8 clock binds 5" (5 : UInt64) step8.mem.clock
       , checkEq "step 8 nodeId newdir" (some (9 : NodeId))
           (Fuse.Mem.nodeId? step8.mem ["data", "newdir"])
       , checkEq "step 8 nodePath 9" (some ["data", "newdir"])
           (Fuse.Mem.nodePath? step8.mem 9)
       , checkEq "step 8 handles unchanged" step7.mem.handles step8.mem.handles
       , checkBool "step 8 cache lacks owner newdir"
           (!cacheHas step8.mem owner ["data", "newdir"])
       , checkBool "step 8 cache lacks other newdir sub"
           (!cacheHas step8.mem other ["data", "newdir", "sub"])
       , checkBool "step 8 cache retains owner newdir-keep"
           (cacheHas step8.mem owner ["data", "newdir-keep"]) ]
    ++ entryChecks "step 8 newdir entry" entryNewDirStep8 step8.mem
    ++ okEmptyChecksW "step 9 unlink unlink-me.txt" 28 step9
    ++ entryAbsentChecks "step 9 unlink entry absent" ["data", "unlink-me.txt"] step9.mem
    ++ notFoundChecks "step 9 unlink resolve" ["data", "unlink-me.txt"] step9.mem
    ++ nodeIdChecks "step 9 unlink nodeId retained" ["data", "unlink-me.txt"]
        (some (6 : NodeId)) step9.mem
    ++ nodePathChecks "step 9 unlink nodePath retained" 6
        (some ["data", "unlink-me.txt"]) step9.mem
    ++ [ checkEq "step 9 clock binds 5" (5 : UInt64) step9.mem.clock
       , checkEq "step 9 nextNodeId binds 10" (10 : NodeId) step9.mem.nextNodeId
       , checkEq "step 9 nextFh binds 4" (4 : UInt64) step9.mem.handles.nextFh
       , checkEq "step 9 handles unchanged" step8.mem.handles step9.mem.handles
       , checkBool "step 9 cache lacks owner unlink-me.txt"
           (!cacheHas step9.mem owner ["data", "unlink-me.txt"])
       , checkBool "step 9 cache lacks other unlink-me.txt"
           (!cacheHas step9.mem other ["data", "unlink-me.txt"])
       , checkBool "step 9 cache retains owner unlink-keep"
           (cacheHas step9.mem owner ["data", "unlink-keep"]) ]
    ++ okEmptyChecksW "step 10 rmdir rmdir-me" 29 step10
    ++ entryAbsentChecks "step 10 rmdir entry absent" ["data", "rmdir-me"] step10.mem
    ++ notFoundChecks "step 10 rmdir resolve" ["data", "rmdir-me"] step10.mem
    ++ [ checkEq "step 10 metadata rmdir-me removed"
           (none : Option Provider.Metadata)
           (metaOf step10.mem owner ["data", "rmdir-me"])
       , checkEq "step 10 metadata rmdir-me nested removed"
           (none : Option Provider.Metadata)
           (metaOf step10.mem owner ["data", "rmdir-me", "nested"])
       , checkEq "step 10 metadata other retained"
           (some ({ version := 5, entries := [("i", "j")] } : Provider.Metadata))
           (metaOf step10.mem owner ["data", "other"])
       , checkBool "step 10 cache lacks owner rmdir-me"
           (!cacheHas step10.mem owner ["data", "rmdir-me"])
       , checkBool "step 10 cache lacks other rmdir-me"
           (!cacheHas step10.mem other ["data", "rmdir-me"])
       , checkBool "step 10 cache lacks owner rmdir-me nested"
           (!cacheHas step10.mem owner ["data", "rmdir-me", "nested"])
       , checkBool "step 10 cache retains owner rmdir-keep"
           (cacheHas step10.mem owner ["data", "rmdir-keep"])
       , checkEq "step 10 clock binds 5" (5 : UInt64) step10.mem.clock
       , checkEq "step 10 nextNodeId binds 10" (10 : NodeId) step10.mem.nextNodeId
       , checkEq "step 10 nextFh binds 4" (4 : UInt64) step10.mem.handles.nextFh
       , checkEq "step 10 handles unchanged" step9.mem.handles step10.mem.handles ]
    ++ okEmptyChecksW "step 11 rename dir moved-dir" 30 step11
    ++ entryAbsentChecks "step 11 old dir entry absent" ["data", "dir"] step11.mem
    ++ entryAbsentChecks "step 11 old dir child absent"
        ["data", "dir", "child.txt"] step11.mem
    ++ entryAbsentChecks "step 11 old dir sub absent"
        ["data", "dir", "sub"] step11.mem
    ++ entryAbsentChecks "step 11 old dir leaf absent"
        ["data", "dir", "sub", "leaf.txt"] step11.mem
    ++ entryChecks "step 11 moved-dir entry" entryMovedDir step11.mem
    ++ entryChecks "step 11 moved-dir child entry" entryMovedChild step11.mem
    ++ entryChecks "step 11 moved-dir sub entry" entryMovedSub step11.mem
    ++ entryChecks "step 11 moved-dir leaf entry" entryMovedLeaf step11.mem
    ++ nodeIdChecks "step 11 moved-dir nodeId" ["data", "moved-dir"]
        (some (7 : NodeId)) step11.mem
    ++ nodePathChecks "step 11 moved-dir nodePath" 7
        (some ["data", "moved-dir"]) step11.mem
    ++ nodeIdChecks "step 11 old dir nodeId absent" ["data", "dir"] none step11.mem
    ++ [ checkEq "step 11 metadata old dir removed"
           (none : Option Provider.Metadata)
           (metaOf step11.mem owner ["data", "dir"])
       , checkEq "step 11 metadata old dir sub removed"
           (none : Option Provider.Metadata)
           (metaOf step11.mem owner ["data", "dir", "sub"])
       , checkEq "step 11 metadata moved-dir present"
           (some ({ version := 1, entries := [("a", "b")] } : Provider.Metadata))
           (metaOf step11.mem owner ["data", "moved-dir"])
       , checkEq "step 11 metadata moved-dir sub present"
           (some ({ version := 2, entries := [("c", "d")] } : Provider.Metadata))
           (metaOf step11.mem owner ["data", "moved-dir", "sub"])
       , checkEq "step 11 metadata other retained"
           (some ({ version := 5, entries := [("i", "j")] } : Provider.Metadata))
           (metaOf step11.mem owner ["data", "other"])
       , checkBool "step 11 cache lacks owner dir"
           (!cacheHas step11.mem owner ["data", "dir"])
       , checkBool "step 11 cache lacks other dir"
           (!cacheHas step11.mem other ["data", "dir"])
       , checkBool "step 11 cache lacks owner dir sub"
           (!cacheHas step11.mem owner ["data", "dir", "sub"])
       , checkBool "step 11 cache lacks other dir leaf"
           (!cacheHas step11.mem other ["data", "dir", "sub", "leaf.txt"])
       , checkBool "step 11 cache lacks owner moved-dir"
           (!cacheHas step11.mem owner ["data", "moved-dir"])
       , checkBool "step 11 cache lacks owner moved-dir sub"
           (!cacheHas step11.mem owner ["data", "moved-dir", "sub"])
       , checkBool "step 11 cache retains owner dir-keep"
           (cacheHas step11.mem owner ["data", "dir-keep"])
       , checkEq "step 11 clock binds 5" (5 : UInt64) step11.mem.clock
       , checkEq "step 11 nextNodeId binds 10" (10 : NodeId) step11.mem.nextNodeId
       , checkEq "step 11 nextFh binds 4" (4 : UInt64) step11.mem.handles.nextFh
       , checkEq "step 11 handles unchanged" step10.mem.handles step11.mem.handles ]
  { name := "WM7b", cases := cases }

-- WM8a ------------------------------------------------------------------------------------------

def wm8aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let owner : Provider.UserScope := { uid := 1000, gid := 2000 }
  let renderedMetadata : ByteArray :=
    Provider.Metadata.renderJson { version := 1, entries := [("k", "v")] }
  let baseAttr (ino size : UInt64) (mode : UInt32) (nlink : UInt32)
      (ownerUid ownerGid : UInt32) (mtime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := mode, nlink := nlink, uid := ownerUid,
      gid := ownerGid, mtime := mtime, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, openPolicy := .mode,
        attr := baseAttr 10 0 0x1ed 2 0 0 1 }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "file.txt"],
        kind := .virtual { version := 1, data := bytesOf [1, 2, 3] },
        openPolicy := .mode, attr := baseAttr 20 3 0x1b6 1 1000 2000 10 }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "blob.bin"], kind := .backing 42, openPolicy := .mode,
        attr := baseAttr 21 9000 0x1b6 1 1000 2000 11 }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro-allow"],
        kind := .virtual { version := 1, data := bytesOf [1] },
        openPolicy := .allow, attr := baseAttr 30 1 0x1b6 1 1000 2000 30 }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "back-allow"], kind := .backing 43, openPolicy := .allow,
        attr := baseAttr 31 9000 0x1b6 1 1000 2000 31 }
    Fuse.Mem.putMetadata s5 owner ["data"]
      ({ version := 1, entries := [("k", "v")] } : Provider.Metadata)
  let writeRequest (unique fh offset : UInt64) (size : UInt32) (data : ByteArray)
      (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := RequestBody.write
        { fh := fh, offset := offset, size := size, writeFlags := 0, lockOwner := 0,
          flags := 0, padding := 0 } data }
  let setattrRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (sa : SetattrIn) : Request :=
    { header := memHeader unique nodeid uid gid, body := .setattr sa }
  let flushRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := .flush { fh := fh, unused := 0, padding := 0, lockOwner := 0 } }
  let fsyncRequest (unique fh : UInt64) (flags : UInt32) (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := .fsync { fh := fh, fsyncFlags := flags, padding := 0 } }
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session state lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 node2 uid gid "file.txt"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let lk4 := lookupRequest 4 node2 uid gid "blob.bin"
  let run4 := driveRequest run3.session run3.mem lk4
  let node4 := entryNodeIdOf run4.result
  let lk5 := lookupRequest 5 node2 uid gid ".metadata.json"
  let run5 := driveRequest run4.session run4.mem lk5
  let node5 := entryNodeIdOf run5.result
  let lk6 := lookupRequest 6 node2 uid gid "ro-allow"
  let run6 := driveRequest run5.session run5.mem lk6
  let node6 := entryNodeIdOf run6.result
  let lk7 := lookupRequest 7 node2 uid gid "back-allow"
  let run7 := driveRequest run6.session run6.mem lk7
  let node7 := entryNodeIdOf run7.result
  let req8 := openFlagsRequest 8 node3 0x0 uid gid
  let run8 := driveRequest run7.session run7.mem req8
  let fh1 := openFhOf run8.result
  let req9 := openFlagsRequest 9 node4 0x0 uid gid
  let run9 := driveRequest run8.session run8.mem req9
  let fh2 := openFhOf run9.result
  let req10 := openFlagsRequest 10 node5 0x0 uid gid
  let run10 := driveRequest run9.session run9.mem req10
  let fh3 := openFhOf run10.result
  let od11 := opendirRequest 11 node2 uid gid
  let run11 := driveRequest run10.session run10.mem od11
  let od12 := opendirRequest 12 node2 uid gid
  let run12 := driveRequest run11.session run11.mem od12
  let od13 := opendirRequest 13 node2 uid gid
  let run13 := driveRequest run12.session run12.mem od13
  let od14 := opendirRequest 14 node2 uid gid
  let run14 := driveRequest run13.session run13.mem od14
  let rel15 := releaseRequest 15 fh1 uid gid
  let run15 := driveRequest run14.session run14.mem rel15
  let setupState := run15.mem
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0, mtime := 0,
      ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0,
      uid := 0, gid := 0, unused5 := 0 }
  let req20 := writeRequest 20 1 0 1 (bytesOf [9]) uid gid
  let run20 := driveRequest run15.session setupState req20
  let req21 := flushRequest 21 1 uid gid
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := fsyncRequest 22 1 0 uid gid
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := writeRequest 23 4 0 1 (bytesOf [9]) uid gid
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := readRequest 24 4 0 16 uid gid
  let run24 := driveRequest run23.session run23.mem req24
  let req25 := flushRequest 25 2 uid gid
  let run25 := driveRequest run24.session run24.mem req25
  let req26 := fsyncRequest 26 2 1 uid gid
  let run26 := driveRequest run25.session run25.mem req26
  let req27 := readRequest 27 2 0 16 uid gid
  let run27 := driveRequest run26.session run26.mem req27
  let req28 := openFlagsRequest 28 5 0x1 uid gid
  let run28 := driveRequest run27.session run27.mem req28
  let req29 := setattrRequest 29 5 uid gid { sa0 with valid := fattrSize, size := 5 }
  let run29 := driveRequest run28.session run28.mem req29
  let req30 := setattrRequest 30 5 uid gid { sa0 with valid := fattrAtime, atime := 7 }
  let run30 := driveRequest run29.session run29.mem req30
  let req31 := accessRequest 31 5 uid gid 2
  let run31 := driveRequest run30.session run30.mem req31
  let req32 := accessRequest 32 5 uid gid 4
  let run32 := driveRequest run31.session run31.mem req32
  let req33 := writeRequest 33 3 0 1 (bytesOf [9]) uid gid
  let run33 := driveRequest run32.session run32.mem req33
  let req34 := flushRequest 34 3 uid gid
  let run34 := driveRequest run33.session run33.mem req34
  let req35 := fsyncRequest 35 3 0 uid gid
  let run35 := driveRequest run34.session run34.mem req35
  let req36 := readRequest 36 3 0 64 uid gid
  let run36 := driveRequest run35.session run35.mem req36
  let req37 := openFlagsRequest 37 6 0x1 uid gid
  let run37 := driveRequest run36.session run36.mem req37
  let req38 := openFlagsRequest 38 7 0x201 uid gid
  let run38 := driveRequest run37.session run37.mem req38
  let req39 := setattrRequest 39 6 uid gid { sa0 with valid := fattrSize, size := 2 }
  let run39 := driveRequest run38.session run38.mem req39
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyStateChecks (label : String) (unique : UInt64)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let dataStateChecks (label : String) (unique : UInt64) (expectedBytes : ByteArray)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expectedBytes bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expectedBytes.size) run.result
    ++ stateChecks label expected run
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let openChecks (label : String) (unique expectedFh : UInt64) (nodeId : NodeId)
      (payload : HandlePayload) (expectedBackingId : Int32)
      (run : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun out =>
      [ checkEq s!"{label} fh binds expected handle" expectedFh out.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) out.openFlags
      , checkEq s!"{label} backingId binds expected" expectedBackingId out.backingId ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} stored handle binds fh, nodeId, payload"
           (some { fh := expectedFh, nodeId := nodeId, payload := payload })
           (handleOf run.mem expectedFh)
       , checkEq s!"{label} nextFh binds expected" (expectedFh + 1)
           run.mem.handles.nextFh ]
  let opendirChecks (label : String) (unique expectedFh : UInt64)
      (run : KernelRun) : List CheckCase :=
    okOpenChecks label run.result (fun out =>
      [ checkEq s!"{label} fh binds expected directory handle" expectedFh out.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) out.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
  let metadataTarget : Provider.ResolvedTarget :=
    { kind := .virtual { version := 1, data := renderedMetadata },
      attr :=
        { ino := 0, size := UInt64.ofNat renderedMetadata.size, mode := 0x124, nlink := 1,
          uid := 1000, gid := 2000, mtime := 1, mtimeNsec := 0 },
      openPolicy := .mode }
  let setupDirHandles : List Fuse.Mem.DirHandle :=
    [ { fh := 1, nodeId := 2 }, { fh := 2, nodeId := 2 },
      { fh := 3, nodeId := 2 }, { fh := 4, nodeId := 2 } ]
  let cases : List CheckCase :=
    initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup file.txt" 3 3 run3
    ++ lookupChecks "lookup blob.bin" 4 4 run4
    ++ lookupChecks "lookup metadata" 5 5 run5
    ++ lookupChecks "lookup ro-allow" 6 6 run6
    ++ lookupChecks "lookup back-allow" 7 7 run7
    ++ run8.checks ++ run9.checks ++ run10.checks
    ++ run11.checks ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks
    ++ openChecks "setup open file.txt" 8 1 3
        (.virtual { version := 1, data := bytesOf [1, 2, 3] }) 0 run8
    ++ openChecks "setup open blob.bin" 9 2 4 (.passthrough 42) 42 run9
    ++ openChecks "setup open metadata" 10 3 5
        (.virtual { version := 1, data := renderedMetadata }) 0 run10
    ++ opendirChecks "setup opendir 1" 11 1 run11
    ++ opendirChecks "setup opendir 2" 12 2 run12
    ++ opendirChecks "setup opendir 3" 13 3 run13
    ++ opendirChecks "setup opendir 4" 14 4 run14
    ++ [ checkEq "setup open fh1 binds 1" (1 : UInt64) fh1
       , checkEq "setup open fh2 binds 2" (2 : UInt64) fh2
       , checkEq "setup open fh3 binds 3" (3 : UInt64) fh3
       , checkEq "setup dirHandles bind four node-2 entries" setupDirHandles
           setupState.dirHandles
       , checkEq "setup nextDirFh binds 5" (5 : UInt64) setupState.nextDirFh
       , checkEq "setup nextNodeId binds 8" (8 : NodeId) setupState.nextNodeId
       , checkEq "setup nextFh binds 4" (4 : UInt64) setupState.handles.nextFh
       , checkEq "setup file handle count binds 2" (2 : Nat)
           setupState.handles.handles.length
       , checkEq "setup file handle fh1 released" (none : Option Handle)
           (handleOf setupState 1)
       , checkEq "setup nodeId data binds 2" (some (2 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data"])
       , checkEq "setup nodeId file.txt binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "file.txt"])
       , checkEq "setup nodeId blob.bin binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "blob.bin"])
       , checkEq "setup nodeId metadata binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", ".metadata.json"])
       , checkEq "setup nodeId ro-allow binds 6" (some (6 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "ro-allow"])
       , checkEq "setup nodeId back-allow binds 7" (some (7 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "back-allow"])
       , checkEq "setup metadata resolve binds synthetic target"
           (Resolution.found metadataTarget (.generateMetadata owner ["data"]))
           (Provider.resolve setupState.provider owner ["data", ".metadata.json"]) ]
    ++ run20.checks
    ++ errorStateChecks "step 1 write closed fh 1" 20 .badf setupState run20
    ++ run21.checks
    ++ errorStateChecks "step 2 flush closed fh 1" 21 .badf setupState run21
    ++ run22.checks
    ++ errorStateChecks "step 3 fsync closed fh 1" 22 .badf setupState run22
    ++ run23.checks
    ++ errorStateChecks "step 4 write directory handle value" 23 .badf setupState run23
    ++ run24.checks
    ++ errorStateChecks "step 5 read directory handle value" 24 .badf setupState run24
    ++ run25.checks
    ++ okEmptyStateChecks "step 6 flush passthrough fh 2" 25 setupState run25
    ++ run26.checks
    ++ okEmptyStateChecks "step 7 fsync passthrough fh 2" 26 setupState run26
    ++ run27.checks
    ++ errorStateChecks "step 8 read passthrough fh 2" 27 .nosys setupState run27
    ++ run28.checks
    ++ errorStateChecks "step 9 write open metadata" 28 .rofs setupState run28
    ++ run29.checks
    ++ errorStateChecks "step 10 setattr metadata size" 29 .rofs setupState run29
    ++ run30.checks
    ++ errorStateChecks "step 11 setattr metadata atime" 30 .rofs setupState run30
    ++ run31.checks
    ++ errorStateChecks "step 12 access metadata write" 31 .rofs setupState run31
    ++ run32.checks
    ++ okEmptyStateChecks "step 13 access metadata read" 32 setupState run32
    ++ run33.checks
    ++ errorStateChecks "step 14 write metadata read handle" 33 .badf setupState run33
    ++ run34.checks
    ++ okEmptyStateChecks "step 15 flush metadata handle" 34 setupState run34
    ++ run35.checks
    ++ okEmptyStateChecks "step 16 fsync metadata handle" 35 setupState run35
    ++ run36.checks
    ++ dataStateChecks "step 17 read metadata handle" 36 renderedMetadata setupState run36
    ++ run37.checks
    ++ errorStateChecks "step 18 write open ro-allow virtual" 37 .rofs setupState run37
    ++ run38.checks
    ++ errorStateChecks "step 19 write open back-allow backing" 38 .rofs setupState run38
    ++ run39.checks
    ++ errorStateChecks "step 20 setattr ro-allow size" 39 .rofs setupState run39
    ++ [ checkEq "final state equals setup state" setupState run39.mem
       , checkEq "final metadata resolve unchanged"
           (Resolution.found metadataTarget (.generateMetadata owner ["data"]))
           (Provider.resolve run39.mem.provider owner ["data", ".metadata.json"]) ]
  { name := "WM8a", cases := cases }

-- WM8b ------------------------------------------------------------------------------------------

def wm8bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let owner : Provider.UserScope := { uid := 1000, gid := 2000 }
  let attrOf (ino size : UInt64) (mode : UInt32) (nlink : UInt32)
      (mtime ctime : UInt64) : NodeAttr :=
    { ino := ino, size := size, mode := mode, nlink := nlink, uid := 1000, gid := 2000,
      mtime := mtime, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := ctime,
      ctimeNsec := 0 }
  let mkEntry (writable : Bool) (path : Path) (kind : NodeKind) (policy : OpenPolicy)
      (attr : NodeAttr) : Provider.Entry :=
    { path := path, kind := kind, attr := attr, openPolicy := policy, writable := writable }
  let entryData := mkEntry true ["data"] .directory .mode (attrOf 10 0 0x1ed 2 1 0)
  let entryDeny0 :=
    mkEntry true ["data", "deny0"] .directory (.deny .perm) (attrOf 11 0 0 2 2 0)
  let entryDeny0File :=
    mkEntry true ["data", "deny0-file"] (.virtual { version := 1, data := bytesOf [1, 2, 3] })
      (.deny .perm) (attrOf 20 3 0 1 10 0)
  let entryToggle :=
    mkEntry true ["data", "toggle"] (.virtual { version := 1, data := bytesOf [4, 5] })
      .allow (attrOf 21 2 0 1 11 0)
  let entryTree := mkEntry true ["data", "tree"] .directory .mode (attrOf 30 0 0x1ed 2 20 0)
  let entryOpen :=
    mkEntry true ["data", "tree", "open.txt"] (.virtual { version := 1, data := bytesOf [7] })
      .mode (attrOf 31 1 0x1b6 1 21 0)
  let entries : List Provider.Entry :=
    [ entryData, entryDeny0, entryDeny0File, entryToggle, entryTree, entryOpen ]
  let baseState : Fuse.Mem.State :=
    entries.foldl (fun st entry => Fuse.Mem.putBaseEntry st entry) Fuse.Mem.empty
  let flushRequest (unique fh : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := .flush { fh := fh, unused := 0, padding := 0, lockOwner := 0 } }
  let fsyncRequest (unique fh : UInt64) (flags : UInt32) (uid gid : UInt32) : Request :=
    { header := memHeader unique 0 uid gid,
      body := .fsync { fh := fh, fsyncFlags := flags, padding := 0 } }
  let initRun := driveInit (initRequest 1)
  let lk2 := lookupRequest 2 1 uid gid "data"
  let run2 := driveRequest initRun.session baseState lk2
  let node2 := entryNodeIdOf run2.result
  let lk3 := lookupRequest 3 node2 uid gid "deny0"
  let run3 := driveRequest run2.session run2.mem lk3
  let node3 := entryNodeIdOf run3.result
  let lk4 := lookupRequest 4 node2 uid gid "deny0-file"
  let run4 := driveRequest run3.session run3.mem lk4
  let node4 := entryNodeIdOf run4.result
  let lk5 := lookupRequest 5 node2 uid gid "toggle"
  let run5 := driveRequest run4.session run4.mem lk5
  let node5 := entryNodeIdOf run5.result
  let lk6 := lookupRequest 6 node2 uid gid "tree"
  let run6 := driveRequest run5.session run5.mem lk6
  let node6 := entryNodeIdOf run6.result
  let lk7 := lookupRequest 7 node6 uid gid "open.txt"
  let run7 := driveRequest run6.session run6.mem lk7
  let node7 := entryNodeIdOf run7.result
  let req8 := openFlagsRequest 8 node5 0x1 uid gid
  let run8 := driveRequest run7.session run7.mem req8
  let fh1 := openFhOf run8.result
  let s0 := run8.mem
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0, mtime := 0,
      ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0, unused4 := 0,
      uid := 0, gid := 0, unused5 := 0 }
  let req20 := openFlagsRequest 20 node4 0x1 uid gid
  let run20 := driveRequest run8.session s0 req20
  let req21 := openFlagsRequest 21 node4 0x201 uid gid
  let run21 := driveRequest run20.session run20.mem req21
  let req22 := setattrRequest 22 node4 uid gid { sa0 with valid := fattrSize, size := 1 }
  let run22 := driveRequest run21.session run21.mem req22
  let req23 := setattrRequest 23 node4 uid gid { sa0 with valid := fattrAtime, atime := 9 }
  let run23 := driveRequest run22.session run22.mem req23
  let req24 := accessRequest 24 node4 uid gid 2
  let run24 := driveRequest run23.session run23.mem req24
  let req25 := accessRequest 25 node4 uid gid 6
  let run25 := driveRequest run24.session run24.mem req25
  let req26 := createRequest 26 node3 uid gid 0x41 0x1b6 0 "x".toUTF8
  let run26 := driveRequest run25.session run25.mem req26
  let req27 := mkdirRequest 27 node3 uid gid 0x1ed 0 "d".toUTF8
  let run27 := driveRequest run26.session run26.mem req27
  let req28 := unlinkRequest 28 node3 uid gid "missing".toUTF8
  let run28 := driveRequest run27.session run27.mem req28
  let req29 := rmdirRequest 29 node3 uid gid "missing".toUTF8
  let run29 := driveRequest run28.session run28.mem req29
  let req30 := renameRequest 30 node3 node2 uid gid "missing".toUTF8 "x".toUTF8
  let run30 := driveRequest run29.session run29.mem req30
  let req31 := rename2Request 31 node2 node3 uid gid 0 "deny0-file".toUTF8 "x".toUTF8
  let run31 := driveRequest run30.session run30.mem req31
  let s1 := Fuse.Mem.putPolicy s0 ["data", "toggle"] (.deny .perm)
  let req33 := writeRequest 33 fh1 0 1 (bytesOf [9]) uid gid
  let run33 := driveRequest run31.session s1 req33
  let req34 := writeRequest 34 fh1 0 0 emptyBytes uid gid
  let run34 := driveRequest run33.session run33.mem req34
  let req35 := setattrRequest 35 node5 uid gid { sa0 with valid := fattrSize, size := 1 }
  let run35 := driveRequest run34.session run34.mem req35
  let req36 := setattrRequest 36 node5 uid gid { sa0 with valid := fattrAtime, atime := 9 }
  let run36 := driveRequest run35.session run35.mem req36
  let req37 := accessRequest 37 node5 uid gid 2
  let run37 := driveRequest run36.session run36.mem req37
  let s2 := Fuse.Mem.putPolicy s1 ["data", "toggle"] .mode
  let req38 := writeRequest 38 fh1 0 1 (bytesOf [9]) uid gid
  let run38 := driveRequest run37.session s2 req38
  let req39 := accessRequest 39 node5 uid gid 2
  let run39 := driveRequest run38.session run38.mem req39
  let req40 := setattrRequest 40 node5 uid gid { sa0 with valid := fattrSize, size := 1 }
  let run40 := driveRequest run39.session run39.mem req40
  let req41 := openFlagsRequest 41 node7 0x1 uid gid
  let run41 := driveRequest run40.session run40.mem req41
  let fh2 := openFhOf run41.result
  let req42 := flushRequest 42 2 uid gid
  let run42 := driveRequest run41.session run41.mem req42
  let req43 := fsyncRequest 43 2 0 uid gid
  let run43 := driveRequest run42.session run42.mem req43
  let req44 := writeRequest 44 2 0 1 (bytesOf [8]) uid gid
  let run44 := driveRequest run43.session run43.mem req44
  let req45 := unlinkRequest 45 node6 uid gid "open.txt".toUTF8
  let run45 := driveRequest run44.session run44.mem req45
  let req46 := rmdirRequest 46 node2 uid gid "tree".toUTF8
  let run46 := driveRequest run45.session run45.mem req46
  let req47 := writeRequest 47 2 0 1 (bytesOf [9]) uid gid
  let run47 := driveRequest run46.session run46.mem req47
  let req48 := readRequest 48 2 0 16 uid gid
  let run48 := driveRequest run47.session run47.mem req48
  let req49 := flushRequest 49 2 uid gid
  let run49 := driveRequest run48.session run48.mem req49
  let req50 := fsyncRequest 50 2 1 uid gid
  let run50 := driveRequest run49.session run49.mem req50
  let req51 := rename2Request 51 node2 node2 uid gid 0 ".metadata.json".toUTF8 "x".toUTF8
  let run51 := driveRequest run50.session run50.mem req51
  let req52 := rename2Request 52 node2 node2 uid gid 0 "toggle".toUTF8 ".metadata.json".toUTF8
  let run52 := driveRequest run51.session run51.mem req52
  let handleOf (m : Fuse.Mem.State) (fh : UInt64) : Option Handle :=
    m.handles.findHandle? fh
  let entryOf (path : Path) (m : Fuse.Mem.State) : Option Provider.Entry :=
    Provider.findEntry? m.provider path
  let stateChecks (label : String) (expected : Fuse.Mem.State)
      (run : KernelRun) : List CheckCase :=
    [ checkEq s!"{label} state unchanged" expected run.mem
    , checkEq s!"{label} handles unchanged" expected.handles run.mem.handles
    , checkEq s!"{label} nodes unchanged" expected.nodes run.mem.nodes
    , checkEq s!"{label} nextNodeId unchanged" expected.nextNodeId run.mem.nextNodeId
    , checkEq s!"{label} provider unchanged" expected.provider run.mem.provider
    , checkEq s!"{label} clock unchanged" expected.clock run.mem.clock
    , checkEq s!"{label} dirHandles unchanged" expected.dirHandles run.mem.dirHandles
    , checkEq s!"{label} nextDirFh unchanged" expected.nextDirFh run.mem.nextDirFh ]
  let errorStateChecks (label : String) (unique : UInt64) (errno : Errno)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label errno run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okEmptyStateChecks (label : String) (unique : UInt64)
      (expected : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ stateChecks label expected run
  let okWriteReplyChecks (label : String) (unique : UInt64) (expectedSize : UInt32)
      (run : KernelRun) : List CheckCase :=
    match run.result with
    | .ok (.write out) =>
      [ checkEq s!"{label} write size binds expected" expectedSize out.size
      , checkEq s!"{label} write padding zero" (0 : UInt32) out.padding ]
      ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize) run.result
    | other =>
      [ failCase s!"{label} write reply"
          s!"expected ok write reply, observed {repr other}" ]
  let lookupChecks (label : String) (unique expectedNode : UInt64)
      (run : KernelRun) : List CheckCase :=
    okEntryChecks label run.result (fun entry =>
      [ checkEq s!"{label} nodeid binds expected" expectedNode entry.nodeid ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.entryOutSize) run.result
  let entryChecks (label : String) (expected : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    match entryOf expected.path m with
    | some entry =>
      [ checkEq s!"{label} entry binds expected" expected entry ]
    | none =>
      [ failCase s!"{label} entry" s!"expected some {repr expected}, observed none" ]
  let entryAbsentChecks (label : String) (path : Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} entry absent" (none : Option Provider.Entry)
        (entryOf path m) ]
  let resolveChecks (label : String) (entry : Provider.Entry)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} resolve binds target"
        (Resolution.found
          { kind := entry.kind, attr := entry.attr, openPolicy := entry.openPolicy,
            writable := entry.writable }
          .none)
        (Provider.resolve m.provider owner entry.path) ]
  let notFoundChecks (label : String) (path : Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} resolve notFound" Resolution.notFound
        (Provider.resolve m.provider owner path) ]
  let nodeIdChecks (label : String) (path : Path) (expected : Option NodeId)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodeId binds expected" expected (Fuse.Mem.nodeId? m path) ]
  let nodePathChecks (label : String) (nodeId : NodeId) (expected : Option Path)
      (m : Fuse.Mem.State) : List CheckCase :=
    [ checkEq s!"{label} nodePath binds expected" expected
        (Fuse.Mem.nodePath? m nodeId) ]
  let listingExpected : List DirEntry :=
    [ { name := Provider.metadataFileName, kind := .virtual }
    , { name := "deny0", kind := .directory }
    , { name := "deny0-file", kind := .virtual }
    , { name := "toggle", kind := .virtual }
    , { name := "tree", kind := .directory } ]
  let entryOpenStep24 : Provider.Entry :=
    { path := ["data", "tree", "open.txt"],
      kind := .virtual { version := 2, data := bytesOf [8] },
      openPolicy := .mode, writable := true,
      attr := attrOf 31 1 0x1b6 1 1 1 }
  let cases : List CheckCase :=
    initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks
    ++ lookupChecks "lookup data" 2 2 run2
    ++ lookupChecks "lookup deny0" 3 3 run3
    ++ lookupChecks "lookup deny0-file" 4 4 run4
    ++ lookupChecks "lookup toggle" 5 5 run5
    ++ lookupChecks "lookup tree" 6 6 run6
    ++ lookupChecks "lookup open.txt" 7 7 run7
    ++ run8.checks
    ++ okOpenChecks "setup open toggle write-intent" run8.result (fun out =>
      [ checkEq "setup open fh binds 1" (1 : UInt64) out.fh
      , checkEq "setup open openFlags zero" (0 : UInt32) out.openFlags
      , checkEq "setup open backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "setup open toggle write-intent" 8
        (Fuse.outHeaderSize + Fuse.openOutSize) run8.result
    ++ [ checkEq "setup open fh1 binds 1" (1 : UInt64) fh1
       , checkEq "setup handle fh1 binds writable non-append"
           (some ({ fh := 1, nodeId := 5,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf s0 1)
       , checkEq "setup nextFh binds 2" (2 : UInt64) s0.handles.nextFh
       , checkEq "setup nextNodeId binds 8" (8 : NodeId) s0.nextNodeId
       , checkEq "setup nextDirFh binds 1" (1 : UInt64) s0.nextDirFh
       , checkEq "setup clock binds 0" (0 : UInt64) s0.clock
       , checkEq "setup dirHandles empty" ([] : List Fuse.Mem.DirHandle) s0.dirHandles
       , checkEq "setup handle count binds 1" (1 : Nat) s0.handles.handles.length
       , checkEq "setup nodeId data binds 2" (some (2 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data"])
       , checkEq "setup nodeId deny0 binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data", "deny0"])
       , checkEq "setup nodeId deny0-file binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data", "deny0-file"])
       , checkEq "setup nodeId toggle binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data", "toggle"])
       , checkEq "setup nodeId tree binds 6" (some (6 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data", "tree"])
       , checkEq "setup nodeId open.txt binds 7" (some (7 : NodeId))
           (Fuse.Mem.nodeId? s0 ["data", "tree", "open.txt"])
       , checkEq "setup provider equals constructed provider" baseState.provider
           s0.provider ]
    ++ entries.flatMap (fun entry => resolveChecks s!"setup {repr entry.path}" entry s0)
    ++ listChecks "setup list data" listingExpected (Provider.list s0.provider ["data"])
    ++ run20.checks
    ++ errorStateChecks "step 1 open deny0-file write 0x1" 20 .perm s0 run20
    ++ run21.checks
    ++ errorStateChecks "step 2 open deny0-file truncate" 21 .perm s0 run21
    ++ run22.checks
    ++ errorStateChecks "step 3 setattr deny0-file size" 22 .perm s0 run22
    ++ run23.checks
    ++ errorStateChecks "step 4 setattr deny0-file atime" 23 .perm s0 run23
    ++ run24.checks
    ++ errorStateChecks "step 5 access deny0-file write" 24 .perm s0 run24
    ++ run25.checks
    ++ errorStateChecks "step 6 access deny0-file write+read" 25 .perm s0 run25
    ++ run26.checks
    ++ errorStateChecks "step 7 create in deny0" 26 .perm s0 run26
    ++ run27.checks
    ++ errorStateChecks "step 8 mkdir in deny0" 27 .perm s0 run27
    ++ run28.checks
    ++ errorStateChecks "step 9 unlink in deny0" 28 .perm s0 run28
    ++ run29.checks
    ++ errorStateChecks "step 10 rmdir in deny0" 29 .perm s0 run29
    ++ run30.checks
    ++ errorStateChecks "step 11 rename old parent deny0" 30 .perm s0 run30
    ++ run31.checks
    ++ errorStateChecks "step 12 rename2 new parent deny0" 31 .perm s0 run31
    ++ run33.checks
    ++ errorStateChecks "step 13 write toggle under deny" 33 .perm s1 run33
    ++ run34.checks
    ++ errorStateChecks "step 14 zero-length write toggle under deny" 34 .perm s1 run34
    ++ run35.checks
    ++ errorStateChecks "step 15 setattr toggle size under deny" 35 .perm s1 run35
    ++ run36.checks
    ++ errorStateChecks "step 16 setattr toggle atime under deny" 36 .perm s1 run36
    ++ run37.checks
    ++ errorStateChecks "step 17 access toggle write under deny" 37 .perm s1 run37
    ++ run38.checks
    ++ errorStateChecks "step 18 write toggle under mode" 38 .acces s2 run38
    ++ run39.checks
    ++ errorStateChecks "step 19 access toggle write under mode" 39 .acces s2 run39
    ++ run40.checks
    ++ errorStateChecks "step 20 setattr toggle size under mode" 40 .acces s2 run40
    ++ entryChecks "step 20 toggle entry unchanged" entryToggle run40.mem
    ++ [ checkEq "step 20 clock binds 0" (0 : UInt64) run40.mem.clock ]
    ++ run41.checks
    ++ okOpenChecks "step 21 open open.txt write-intent" run41.result (fun out =>
      [ checkEq "step 21 fh binds 2" (2 : UInt64) out.fh
      , checkEq "step 21 openFlags zero" (0 : UInt32) out.openFlags
      , checkEq "step 21 backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "step 21 open open.txt write-intent" 41
        (Fuse.outHeaderSize + Fuse.openOutSize) run41.result
    ++ [ checkEq "step 21 fh2 binds 2" (2 : UInt64) fh2
       , checkEq "step 21 handle fh2 binds writable non-append"
           (some ({ fh := 2, nodeId := 7,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf run41.mem 2)
       , checkEq "step 21 handle fh1 retained"
           (some ({ fh := 1, nodeId := 5,
                    payload := HandlePayload.writableVirtual false } : Handle))
           (handleOf run41.mem 1)
       , checkEq "step 21 nextFh binds 3" (3 : UInt64) run41.mem.handles.nextFh
       , checkEq "step 21 provider equals S2 provider" s2.provider run41.mem.provider
       , checkEq "step 21 clock binds 0" (0 : UInt64) run41.mem.clock ]
    ++ run42.checks
    ++ okEmptyStateChecks "step 22 flush live writable fh 2" 42 run41.mem run42
    ++ run43.checks
    ++ okEmptyStateChecks "step 23 fsync live writable fh 2" 43 run41.mem run43
    ++ run44.checks
    ++ okWriteReplyChecks "step 24 write open.txt" 44 1 run44
    ++ [ checkEq "step 24 clock binds 1" (1 : UInt64) run44.mem.clock
       , checkEq "step 24 handles unchanged" run43.mem.handles run44.mem.handles ]
    ++ entryChecks "step 24 open.txt entry" entryOpenStep24 run44.mem
    ++ run45.checks
    ++ okEmptyChecks "step 25 unlink open.txt" run45.result
    ++ outHeaderChecks "step 25 unlink open.txt" 45 Fuse.outHeaderSize run45.result
    ++ entryAbsentChecks "step 25 open.txt absent" ["data", "tree", "open.txt"] run45.mem
    ++ notFoundChecks "step 25 open.txt resolve" ["data", "tree", "open.txt"] run45.mem
    ++ nodeIdChecks "step 25 open.txt nodeId retained" ["data", "tree", "open.txt"]
        (some (7 : NodeId)) run45.mem
    ++ nodePathChecks "step 25 open.txt nodePath retained" 7
        (some ["data", "tree", "open.txt"]) run45.mem
    ++ [ checkEq "step 25 clock binds 1" (1 : UInt64) run45.mem.clock
       , checkEq "step 25 handles unchanged" run44.mem.handles run45.mem.handles
       , checkEq "step 25 nextFh binds 3" (3 : UInt64) run45.mem.handles.nextFh ]
    ++ run46.checks
    ++ okEmptyChecks "step 26 rmdir tree" run46.result
    ++ outHeaderChecks "step 26 rmdir tree" 46 Fuse.outHeaderSize run46.result
    ++ entryAbsentChecks "step 26 tree absent" ["data", "tree"] run46.mem
    ++ notFoundChecks "step 26 tree resolve" ["data", "tree"] run46.mem
    ++ nodeIdChecks "step 26 tree nodeId retained" ["data", "tree"]
        (some (6 : NodeId)) run46.mem
    ++ nodePathChecks "step 26 tree nodePath retained" 6
        (some ["data", "tree"]) run46.mem
    ++ nodeIdChecks "step 26 open.txt nodeId retained" ["data", "tree", "open.txt"]
        (some (7 : NodeId)) run46.mem
    ++ nodePathChecks "step 26 open.txt nodePath retained" 7
        (some ["data", "tree", "open.txt"]) run46.mem
    ++ [ checkEq "step 26 clock binds 1" (1 : UInt64) run46.mem.clock
       , checkEq "step 26 handles unchanged" run45.mem.handles run46.mem.handles ]
    ++ run47.checks
    ++ errorStateChecks "step 27 dangling write fh 2" 47 .badf run46.mem run47
    ++ run48.checks
    ++ errorStateChecks "step 28 dangling read fh 2" 48 .badf run46.mem run48
    ++ run49.checks
    ++ okEmptyStateChecks "step 29 flush dangling fh 2" 49 run46.mem run49
    ++ run50.checks
    ++ okEmptyStateChecks "step 30 fsync dangling fh 2" 50 run46.mem run50
    ++ run51.checks
    ++ errorStateChecks "step 31 rename2 reserved source" 51 .rofs run50.mem run51
    ++ run52.checks
    ++ errorStateChecks "step 32 rename2 reserved target" 52 .rofs run50.mem run52
    ++ entryChecks "step 32 toggle remains present" entryToggle run52.mem
    ++ [ checkEq "final state equals step 30 state" run50.mem run52.mem ]
  { name := "WM8b", cases := cases }

-- WM9 -------------------------------------------------------------------------------------------

def wm9Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let target : ByteArray := "target/file".toUTF8
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
  let symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name target : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.symlink name target }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem
    (symlinkRequest 3 2 uid gid "link".toUTF8 target)
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "link")
  let run5 := driveRequest run4.session run4.mem (getattrRequest 5 3 uid gid)
  let expectedAttr : Attr :=
    { ino := 3, size := 11, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedAttr }
  let expectedAttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := expectedAttr }
  let expectedContent : VirtualContent := { version := 1, data := emptyBytes }
  let expectedStoredAttr : NodeAttr :=
    { ino := 3, size := 11, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let storedEntryChecks : List CheckCase :=
    match Fuse.Provider.findEntry? run3.mem.provider ["data", "link"] with
    | some entry =>
      [ checkEq "WM9 stored entry path" ["data", "link"] entry.path
      , checkEq "WM9 stored entry kind" (NodeKind.virtual expectedContent) entry.kind
      , checkEq "WM9 stored entry attr" expectedStoredAttr entry.attr
      , checkEq "WM9 stored entry openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq "WM9 stored entry writable" false entry.writable
      , checkEq "WM9 stored entry contentVersion" (0 : UInt64) entry.contentVersion ]
    | none =>
      [ failCase "WM9 stored entry" "expected entry at [data,link], observed none" ]
  let cases : List CheckCase :=
    [ checkEq "WM9 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM9 setup nextNodeId binds 3" (3 : NodeId) run2.mem.nextNodeId
    , checkEq "WM9 setup clock binds 0" (0 : UInt64) run2.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ okEntryChecks "WM9 symlink" run3.result (fun entry =>
        [ checkEq "WM9 symlink entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "WM9 symlink" 3 (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
    ++ [ checkEq "WM9 symlink clock binds 1" (1 : UInt64) run3.mem.clock
       , checkEq "WM9 symlink nextNodeId binds 4" (4 : NodeId) run3.mem.nextNodeId
       , checkEq "WM9 symlink handles nextFh unchanged" (1 : UInt64)
           run3.mem.handles.nextFh
       , checkEq "WM9 symlink handles list unchanged" ([] : List Handle)
           run3.mem.handles.handles
       , checkEq "WM9 symlink nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "link"])
       , checkEq "WM9 symlink nodePath binds path" (some ["data", "link"])
           (Fuse.Mem.nodePath? run3.mem 3) ]
    ++ storedEntryChecks
    ++ run4.checks
    ++ okEntryChecks "WM9 lookup" run4.result (fun entry =>
        [ checkEq "WM9 lookup entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "WM9 lookup" 4 (Fuse.outHeaderSize + Fuse.entryOutSize) run4.result
    ++ [ checkEq "WM9 lookup clock remains 1" (1 : UInt64) run4.mem.clock
       , checkEq "WM9 lookup handles unchanged" run3.mem.handles run4.mem.handles ]
    ++ run5.checks
    ++ okAttrChecks "WM9 getattr" run5.result (fun out =>
        [ checkEq "WM9 getattr attrOut binds exact" expectedAttrOut out ])
    ++ outHeaderChecks "WM9 getattr" 5 (Fuse.outHeaderSize + Fuse.attrOutSize) run5.result
    ++ [ checkEq "WM9 getattr clock remains 1" (1 : UInt64) run5.mem.clock
       , checkEq "WM9 getattr handles unchanged" run4.mem.handles run5.mem.handles ]
  { name := "WM9", cases := cases }

-- WM10 ------------------------------------------------------------------------------------------

def wm10Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let groupGid : UInt32 := 2000
  let otherUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let existingAttr : NodeAttr :=
    { ino := 12, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 13, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 14, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let noexecAttr : NodeAttr :=
    { ino := 15, size := 0, mode := 0o600, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let otherOwnerAttr : NodeAttr :=
    { ino := 16, size := 0, mode := 0o700, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let groupOnlyAttr : NodeAttr :=
    { ino := 17, size := 0, mode := 0o755, nlink := 2, uid := 0, gid := 0,
      mtime := 1, mtimeNsec := 0 }
  let emptyContent : VirtualContent := { version := 1, data := emptyBytes }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "file"], kind := .virtual emptyContent, attr := fileAttr,
        openPolicy := .mode, writable := false }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "existing"], kind := .virtual emptyContent,
        attr := existingAttr, openPolicy := .mode, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .directory, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny"], kind := .directory, attr := denyAttr,
        openPolicy := .deny .perm, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "noexec"], kind := .directory, attr := noexecAttr,
        openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "other-owner"], kind := .directory, attr := otherOwnerAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s7
      { path := ["data", "group-only"], kind := .directory, attr := groupOnlyAttr,
        openPolicy := .mode, writable := true }
  let symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name target : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.symlink name target }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "file")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "existing")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "ro")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "deny")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "noexec")
  let run8 := driveRequest run7.session run7.mem
    (lookupRequest 8 2 uid gid "other-owner")
  let run9 := driveRequest run8.session run8.mem
    (lookupRequest 9 2 uid gid "group-only")
  let setupState := run9.mem
  let name255Str : String := String.ofList (List.replicate 255 'a')
  let name256Str : String := String.ofList (List.replicate 256 'a')
  let name255 : ByteArray := name255Str.toUTF8
  let name256 : ByteArray := name256Str.toUTF8
  let target4095 : ByteArray := bytesOf (List.replicate 4095 116)
  let target4096 : ByteArray := bytesOf (List.replicate 4096 116)
  let errorStepChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" prior run.mem ]
  let r20 := driveRequest run9.session setupState
    (symlinkRequest 20 999 uid gid "a/b".toUTF8 target4096)
  let r21 := driveRequest r20.session setupState
    (symlinkRequest 21 3 uid gid "a/b".toUTF8 target4096)
  let r22 := driveRequest r21.session setupState
    (symlinkRequest 22 5 uid gid "a/b".toUTF8 target4096)
  let r23 := driveRequest r22.session setupState
    (symlinkRequest 23 6 uid gid "a/b".toUTF8 target4096)
  let r24 := driveRequest r23.session setupState
    (symlinkRequest 24 7 uid gid "a/b".toUTF8 target4096)
  let r25 := driveRequest r24.session setupState
    (symlinkRequest 25 8 otherUid otherGid "a/b".toUTF8 target4096)
  let r26 := driveRequest r25.session setupState
    (symlinkRequest 26 9 groupUid groupGid "a/b".toUTF8 target4096)
  let r27 := driveRequest r26.session setupState
    (symlinkRequest 27 2 uid gid "a/b".toUTF8 target4096)
  let r28 := driveRequest r27.session setupState
    (symlinkRequest 28 2 uid gid ".".toUTF8 target4096)
  let r29 := driveRequest r28.session setupState
    (symlinkRequest 29 2 uid gid "..".toUTF8 target4096)
  let r30 := driveRequest r29.session setupState
    (symlinkRequest 30 2 uid gid (bytesOf [0xff]) target4096)
  let r31 := driveRequest r30.session setupState
    (symlinkRequest 31 2 uid gid name256 target4096)
  let r32 := driveRequest r31.session setupState
    (symlinkRequest 32 2 uid gid ".metadata.json".toUTF8 target4096)
  let r33 := driveRequest r32.session setupState
    (symlinkRequest 33 2 uid gid "existing".toUTF8 target4096)
  let r34 := driveRequest r33.session setupState
    (symlinkRequest 34 2 uid gid "ok4096".toUTF8 target4096)
  let reqEmptyName : Request :=
    { header := memHeader 60 2 uid gid,
      body := RequestBody.symlink emptyBytes emptyBytes }
  let (stateEmptyName, resEmptyName) := Fuse.Mem.handleRequest setupState reqEmptyName
  let reqEmptyTarget : Request :=
    { header := memHeader 61 2 uid gid,
      body := RequestBody.symlink "ok".toUTF8 emptyBytes }
  let (stateEmptyTarget, resEmptyTarget) :=
    Fuse.Mem.handleRequest setupState reqEmptyTarget
  let r80 := driveRequest r34.session setupState
    (symlinkRequest 80 2 uid gid name255 target4095)
  let r81 := driveRequest r80.session r80.mem
    (symlinkRequest 81 2 uid gid "other4096".toUTF8 target4096)
  let expectedPositiveAttr : Attr :=
    { ino := 10, size := 4095, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedPositiveEntryOut : EntryOut :=
    { nodeid := 10, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedPositiveAttr }
  let expectedPositiveStoredAttr : NodeAttr :=
    { ino := 10, size := 4095, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let positiveEntryChecks : List CheckCase :=
    match Fuse.Provider.findEntry? r80.mem.provider ["data", name255Str] with
    | some entry =>
      [ checkEq "WM10 positive entry path" ["data", name255Str] entry.path
      , checkEq "WM10 positive entry kind"
          (NodeKind.virtual { version := 1, data := emptyBytes }) entry.kind
      , checkEq "WM10 positive entry attr" expectedPositiveStoredAttr entry.attr
      , checkEq "WM10 positive entry openPolicy" OpenPolicy.mode entry.openPolicy
      , checkEq "WM10 positive entry writable" false entry.writable
      , checkEq "WM10 positive entry contentVersion" (0 : UInt64)
          entry.contentVersion ]
    | none =>
      [ failCase "WM10 positive stored entry"
          "expected stored symlink entry, observed none" ]
  let setupNodeChecks : List CheckCase :=
    [ checkEq "WM10 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM10 setup file nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM10 setup existing nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM10 setup ro nodeid 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "WM10 setup deny nodeid 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "WM10 setup noexec nodeid 7" (7 : UInt64) (entryNodeIdOf run7.result)
    , checkEq "WM10 setup other-owner nodeid 8" (8 : UInt64) (entryNodeIdOf run8.result)
    , checkEq "WM10 setup group-only nodeid 9" (9 : UInt64) (entryNodeIdOf run9.result)
    , checkEq "WM10 setup nextNodeId 10" (10 : NodeId) setupState.nextNodeId
    , checkEq "WM10 setup clock 0" (0 : UInt64) setupState.clock ]
  let cases : List CheckCase :=
    setupNodeChecks
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks
    ++ r20.checks
    ++ errorStepChecks "WM10 unbound parent 999" 20 .noent setupState r20
    ++ r21.checks
    ++ errorStepChecks "WM10 parent regular file" 21 .notdir setupState r21
    ++ r22.checks
    ++ errorStepChecks "WM10 parent rofs precedes policy" 22 .rofs setupState r22
    ++ r23.checks
    ++ errorStepChecks "WM10 parent deny policy" 23 .perm setupState r23
    ++ r24.checks
    ++ errorStepChecks "WM10 parent noexec owner" 24 .acces setupState r24
    ++ r25.checks
    ++ errorStepChecks "WM10 parent other-owner other caller" 25 .acces setupState r25
    ++ r26.checks
    ++ errorStepChecks "WM10 parent group-only group caller" 26 .acces setupState r26
    ++ r27.checks
    ++ errorStepChecks "WM10 name slash inval" 27 .inval setupState r27
    ++ r28.checks
    ++ errorStepChecks "WM10 name dot inval" 28 .inval setupState r28
    ++ r29.checks
    ++ errorStepChecks "WM10 name dotdot inval" 29 .inval setupState r29
    ++ r30.checks
    ++ errorStepChecks "WM10 name invalid UTF-8 inval" 30 .inval setupState r30
    ++ r31.checks
    ++ errorStepChecks "WM10 name 256 bytes nametoolong" 31 .nametoolong setupState r31
    ++ r32.checks
    ++ errorStepChecks "WM10 metadata name exist" 32 .exist setupState r32
    ++ r33.checks
    ++ errorStepChecks "WM10 existing child exist" 33 .exist setupState r33
    ++ r34.checks
    ++ errorStepChecks "WM10 target 4096 nametoolong" 34 .nametoolong setupState r34
    ++ errorReplyChecks "WM10 direct empty name" .inval resEmptyName
    ++ outHeaderChecks "WM10 direct empty name" 60 Fuse.outHeaderSize resEmptyName
    ++ [ checkEq "WM10 direct empty name whole state unchanged" setupState stateEmptyName ]
    ++ errorReplyChecks "WM10 direct empty target" .inval resEmptyTarget
    ++ outHeaderChecks "WM10 direct empty target" 61 Fuse.outHeaderSize resEmptyTarget
    ++ [ checkEq "WM10 direct empty target whole state unchanged" setupState
          stateEmptyTarget ]
    ++ r80.checks
    ++ okEntryChecks "WM10 positive 255-name 4095-target" r80.result (fun entry =>
        [ checkEq "WM10 positive entryOut binds exact" expectedPositiveEntryOut entry ])
    ++ outHeaderChecks "WM10 positive" 80 (Fuse.outHeaderSize + Fuse.entryOutSize)
        r80.result
    ++ [ checkEq "WM10 positive clock binds 1" (1 : UInt64) r80.mem.clock
       , checkEq "WM10 positive nextNodeId binds 11" (11 : NodeId) r80.mem.nextNodeId
       , checkEq "WM10 positive nodeId binds 10" (some (10 : NodeId))
           (Fuse.Mem.nodeId? r80.mem ["data", name255Str])
       , checkEq "WM10 positive nodePath binds path" (some ["data", name255Str])
           (Fuse.Mem.nodePath? r80.mem 10)
       , checkEq "WM10 positive handles unchanged" setupState.handles r80.mem.handles ]
    ++ positiveEntryChecks
    ++ r81.checks
    ++ errorStepChecks "WM10 post-positive target 4096 nametoolong" 81 .nametoolong
        r80.mem r81
  { name := "WM10", cases := cases }

-- WM11 ------------------------------------------------------------------------------------------

def wm11Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
  let mknodRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (mknod : MknodIn) (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.mknod mknod name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem
    (mknodRequest 3 2 uid gid
      { mode := 0o100666, rdev := 0, umask := 0o022, padding := 0 } "reg1".toUTF8)
  let run4 := driveRequest run3.session run3.mem
    (mknodRequest 4 2 uid gid
      { mode := 0o666, rdev := 0x1234, umask := 0o077, padding := 0 } "reg2".toUTF8)
  let run5 := driveRequest run4.session run4.mem (openFlagsRequest 5 3 0x0 uid gid)
  let fh1 := openFhOf run5.result
  let run6 := driveRequest run5.session run5.mem (readRequest 6 fh1 0 16 uid gid)
  let expectedAttr1 : Attr :=
    { ino := 3, size := 0, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedEntryOut1 : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedAttr1 }
  let expectedAttr2 : Attr :=
    { ino := 4, size := 0, blocks := 0, atime := 2, mtime := 2, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x8180, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedEntryOut2 : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedAttr2 }
  let expectedEntry1 : Entry :=
    { path := ["data", "reg1"],
      kind := .virtual { version := 1, data := emptyBytes },
      attr :=
        { ino := 3, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := true }
  let expectedEntry2 : Entry :=
    { path := ["data", "reg2"],
      kind := .virtual { version := 1, data := emptyBytes },
      attr :=
        { ino := 4, size := 0, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
          mtime := 2, mtimeNsec := 0, atime := 2, atimeNsec := 0, ctime := 2,
          ctimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := true }
  let cases : List CheckCase :=
    [ checkEq "WM11 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM11 setup nextNodeId 3" (3 : NodeId) run2.mem.nextNodeId
    , checkEq "WM11 setup clock 0" (0 : UInt64) run2.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ okEntryChecks "WM11 mknod reg1" run3.result (fun entry =>
        [ checkEq "WM11 reg1 entryOut binds exact" expectedEntryOut1 entry ])
    ++ outHeaderChecks "WM11 mknod reg1" 3 (Fuse.outHeaderSize + Fuse.entryOutSize)
        run3.result
    ++ [ checkEq "WM11 reg1 clock binds 1" (1 : UInt64) run3.mem.clock
       , checkEq "WM11 reg1 nextNodeId binds 4" (4 : NodeId) run3.mem.nextNodeId
       , checkEq "WM11 reg1 handles nextFh unchanged" (1 : UInt64)
           run3.mem.handles.nextFh
       , checkEq "WM11 reg1 handles list unchanged" ([] : List Handle)
           run3.mem.handles.handles
       , checkEq "WM11 reg1 nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "reg1"])
       , checkEq "WM11 reg1 nodePath binds path" (some ["data", "reg1"])
           (Fuse.Mem.nodePath? run3.mem 3)
       , checkEq "WM11 reg1 provider entry binds exact"
           (some expectedEntry1)
           (Fuse.Provider.findEntry? run3.mem.provider ["data", "reg1"]) ]
    ++ run4.checks
    ++ okEntryChecks "WM11 mknod reg2" run4.result (fun entry =>
        [ checkEq "WM11 reg2 entryOut binds exact" expectedEntryOut2 entry ])
    ++ outHeaderChecks "WM11 mknod reg2" 4 (Fuse.outHeaderSize + Fuse.entryOutSize)
        run4.result
    ++ [ checkEq "WM11 reg2 clock binds 2" (2 : UInt64) run4.mem.clock
       , checkEq "WM11 reg2 nextNodeId binds 5" (5 : NodeId) run4.mem.nextNodeId
       , checkEq "WM11 reg2 handles unchanged" run3.mem.handles run4.mem.handles
       , checkEq "WM11 reg2 nodeId binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run4.mem ["data", "reg2"])
       , checkEq "WM11 reg2 nodePath binds path" (some ["data", "reg2"])
           (Fuse.Mem.nodePath? run4.mem 4)
       , checkEq "WM11 reg2 provider entry binds exact"
           (some expectedEntry2)
           (Fuse.Provider.findEntry? run4.mem.provider ["data", "reg2"]) ]
    ++ run5.checks
    ++ okOpenChecks "WM11 read open reg1" run5.result (fun out =>
        [ checkEq "WM11 read open fh binds 1" (1 : UInt64) out.fh
        , checkEq "WM11 read open fh binds prior nextFh" (1 : UInt64)
            run4.mem.handles.nextFh
        , checkEq "WM11 read open openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "WM11 read open backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "WM11 read open reg1" 5 (Fuse.outHeaderSize + Fuse.openOutSize)
        run5.result
    ++ [ checkEq "WM11 read open stored handle binds node 3 and snapshot"
          (some ({ fh := 1, nodeId := 3,
                   payload := .virtual { version := 1, data := emptyBytes } } : Handle))
          (run5.mem.handles.findHandle? 1)
       , checkEq "WM11 read open nextFh binds 2" (2 : UInt64) run5.mem.handles.nextFh
       , checkEq "WM11 read open clock remains 2" (2 : UInt64) run5.mem.clock
       , checkEq "WM11 read open provider unchanged" run4.mem.provider run5.mem.provider ]
    ++ run6.checks
    ++ okDataChecks "WM11 read reg1 empty" run6.result (fun bytes =>
        [ checkBytesEq "WM11 read reg1 data binds empty" emptyBytes bytes ])
    ++ outHeaderChecks "WM11 read reg1" 6 Fuse.outHeaderSize run6.result
    ++ [ checkEq "WM11 read reg1 state unchanged" run5.mem run6.mem ]
  { name := "WM11", cases := cases }

-- WM12 ------------------------------------------------------------------------------------------

def wm12Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
  let mknodRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (mknod : MknodIn) (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.mknod mknod name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let setupState := run2.mem
  let listingNames (st : Fuse.Mem.State) : List String :=
    match Fuse.Provider.list st.provider ["data"] with
    | .ok entries => entries.map (fun entry => entry.name)
    | .error _ => []
  let deniedChecks (label : String) (unique : UInt64) (name : String)
      (run : KernelRun) : List CheckCase :=
    errorReplyChecks label .notsupp run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" setupState run.mem
       , checkEq s!"{label} clock unchanged" (0 : UInt64) run.mem.clock
       , checkEq s!"{label} nextNodeId unchanged" (3 : NodeId) run.mem.nextNodeId
       , checkEq s!"{label} nodeId absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? run.mem ["data", name])
       , checkEq s!"{label} entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? run.mem.provider ["data", name])
       , checkEq s!"{label} listing names unchanged" (listingNames setupState)
           (listingNames run.mem) ]
  let r10 := driveRequest run2.session setupState
    (mknodRequest 10 2 uid gid
      { mode := 0o10644, rdev := 0, umask := 0o022, padding := 0 } "fifo".toUTF8)
  let r11 := driveRequest r10.session setupState
    (mknodRequest 11 2 uid gid
      { mode := 0o20644, rdev := 0x1234, umask := 0o077, padding := 0 } "chr".toUTF8)
  let r12 := driveRequest r11.session setupState
    (mknodRequest 12 2 uid gid
      { mode := 0o60644, rdev := 0x5678, umask := 0, padding := 0 } "blk".toUTF8)
  let r13 := driveRequest r12.session setupState
    (mknodRequest 13 2 uid gid
      { mode := 0o40644, rdev := 0, umask := 0o022, padding := 0 } "dir".toUTF8)
  let r14 := driveRequest r13.session setupState
    (mknodRequest 14 2 uid gid
      { mode := 0o120777, rdev := 0, umask := 0o077, padding := 0 } "lnk".toUTF8)
  let r15 := driveRequest r14.session setupState
    (mknodRequest 15 2 uid gid
      { mode := 0o140644, rdev := 0, umask := 0, padding := 0 } "sock".toUTF8)
  let r16 := driveRequest r15.session setupState
    (mknodRequest 16 2 uid gid
      { mode := 0o30644, rdev := 0, umask := 0o022, padding := 0 } "unk3".toUTF8)
  let r17 := driveRequest r16.session setupState
    (mknodRequest 17 2 uid gid
      { mode := 0o170644, rdev := 0, umask := 0o077, padding := 0 } "unkf".toUTF8)
  let r19 := driveRequest r17.session setupState
    (mknodRequest 19 2 uid gid
      { mode := 0o100644, rdev := 0, umask := 0, padding := 0 } "reg".toUTF8)
  let expectedPositiveAttr : Attr :=
    { ino := 3, size := 0, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedPositiveEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedPositiveAttr }
  let expectedPositiveEntry : Entry :=
    { path := ["data", "reg"],
      kind := .virtual { version := 1, data := emptyBytes },
      attr :=
        { ino := 3, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := true }
  let cases : List CheckCase :=
    [ checkEq "WM12 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM12 setup nextNodeId 3" (3 : NodeId) run2.mem.nextNodeId
    , checkEq "WM12 setup clock 0" (0 : UInt64) run2.mem.clock
    , checkEq "WM12 notsupp errno encodes -95" (-95 : Int32) Errno.notsupp.toInt32 ]
    ++ initRun.checks ++ run2.checks
    ++ r10.checks ++ deniedChecks "WM12 fifo S_IFIFO" 10 "fifo" r10
    ++ r11.checks ++ deniedChecks "WM12 chr S_IFCHR" 11 "chr" r11
    ++ r12.checks ++ deniedChecks "WM12 blk S_IFBLK" 12 "blk" r12
    ++ r13.checks ++ deniedChecks "WM12 dir S_IFDIR" 13 "dir" r13
    ++ r14.checks ++ deniedChecks "WM12 lnk S_IFLNK" 14 "lnk" r14
    ++ r15.checks ++ deniedChecks "WM12 sock S_IFSOCK" 15 "sock" r15
    ++ r16.checks ++ deniedChecks "WM12 unknown 0x3000" 16 "unk3" r16
    ++ r17.checks ++ deniedChecks "WM12 unknown 0xF000" 17 "unkf" r17
    ++ r19.checks
    ++ okEntryChecks "WM12 regular control" r19.result (fun entry =>
        [ checkEq "WM12 regular control entryOut binds exact"
            expectedPositiveEntryOut entry ])
    ++ outHeaderChecks "WM12 regular control" 19
        (Fuse.outHeaderSize + Fuse.entryOutSize) r19.result
    ++ [ checkEq "WM12 regular control clock binds 1" (1 : UInt64) r19.mem.clock
       , checkEq "WM12 regular control nextNodeId binds 4" (4 : NodeId)
           r19.mem.nextNodeId
       , checkEq "WM12 regular control nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? r19.mem ["data", "reg"])
       , checkEq "WM12 regular control nodePath binds path" (some ["data", "reg"])
           (Fuse.Mem.nodePath? r19.mem 3)
       , checkEq "WM12 regular control provider entry binds exact"
           (some expectedPositiveEntry)
           (Fuse.Provider.findEntry? r19.mem.provider ["data", "reg"]) ]
  { name := "WM12", cases := cases }

-- WM13 ------------------------------------------------------------------------------------------

def wm13Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let groupGid : UInt32 := 2000
  let otherUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let existingAttr : NodeAttr :=
    { ino := 12, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 13, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 14, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let noexecAttr : NodeAttr :=
    { ino := 15, size := 0, mode := 0o600, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let otherOwnerAttr : NodeAttr :=
    { ino := 16, size := 0, mode := 0o700, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let groupOnlyAttr : NodeAttr :=
    { ino := 17, size := 0, mode := 0o755, nlink := 2, uid := 0, gid := 0,
      mtime := 1, mtimeNsec := 0 }
  let emptyContent : VirtualContent := { version := 1, data := emptyBytes }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "file"], kind := .virtual emptyContent, attr := fileAttr,
        openPolicy := .mode, writable := false }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "existing"], kind := .virtual emptyContent,
        attr := existingAttr, openPolicy := .mode, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .directory, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny"], kind := .directory, attr := denyAttr,
        openPolicy := .deny .perm, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "noexec"], kind := .directory, attr := noexecAttr,
        openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "other-owner"], kind := .directory, attr := otherOwnerAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s7
      { path := ["data", "group-only"], kind := .directory, attr := groupOnlyAttr,
        openPolicy := .mode, writable := true }
  let mknodRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (mknod : MknodIn) (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.mknod mknod name }
  let fifoMknod : MknodIn :=
    { mode := 0o10644, rdev := 0, umask := 0o022, padding := 0 }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "file")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "existing")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "ro")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "deny")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "noexec")
  let run8 := driveRequest run7.session run7.mem
    (lookupRequest 8 2 uid gid "other-owner")
  let run9 := driveRequest run8.session run8.mem
    (lookupRequest 9 2 uid gid "group-only")
  let setupState := run9.mem
  let name255Str : String := String.ofList (List.replicate 255 'a')
  let name256Str : String := String.ofList (List.replicate 256 'a')
  let name255 : ByteArray := name255Str.toUTF8
  let name256 : ByteArray := name256Str.toUTF8
  let errorStepChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" prior run.mem ]
  let r20 := driveRequest run9.session setupState
    (mknodRequest 20 999 uid gid fifoMknod "valid".toUTF8)
  let r21 := driveRequest r20.session setupState
    (mknodRequest 21 3 uid gid fifoMknod "valid".toUTF8)
  let r22 := driveRequest r21.session setupState
    (mknodRequest 22 5 uid gid fifoMknod "valid".toUTF8)
  let r23 := driveRequest r22.session setupState
    (mknodRequest 23 6 uid gid fifoMknod "valid".toUTF8)
  let r24 := driveRequest r23.session setupState
    (mknodRequest 24 7 uid gid fifoMknod "valid".toUTF8)
  let r25 := driveRequest r24.session setupState
    (mknodRequest 25 8 otherUid otherGid fifoMknod "valid".toUTF8)
  let r26 := driveRequest r25.session setupState
    (mknodRequest 26 9 groupUid groupGid fifoMknod "valid".toUTF8)
  let r27 := driveRequest r26.session setupState
    (mknodRequest 27 2 uid gid fifoMknod "a/b".toUTF8)
  let r28 := driveRequest r27.session setupState
    (mknodRequest 28 2 uid gid fifoMknod ".".toUTF8)
  let r29 := driveRequest r28.session setupState
    (mknodRequest 29 2 uid gid fifoMknod "..".toUTF8)
  let r30 := driveRequest r29.session setupState
    (mknodRequest 30 2 uid gid fifoMknod (bytesOf [0xff]))
  let r31 := driveRequest r30.session setupState
    (mknodRequest 31 2 uid gid fifoMknod name256)
  let r32 := driveRequest r31.session setupState
    (mknodRequest 32 2 uid gid fifoMknod ".metadata.json".toUTF8)
  let r33 := driveRequest r32.session setupState
    (mknodRequest 33 2 uid gid fifoMknod "existing".toUTF8)
  let reqEmptyName : Request :=
    { header := memHeader 34 2 uid gid,
      body := RequestBody.mknod
        { mode := 0o10644, rdev := 0, umask := 0o022, padding := 0 } emptyBytes }
  let (stateEmptyName, resEmptyName) := Fuse.Mem.handleRequest setupState reqEmptyName
  let r35 := driveRequest r33.session setupState
    (mknodRequest 35 2 uid gid
      { mode := 0o100644, rdev := 0, umask := 0, padding := 0 } name255)
  let expectedPositiveAttr : Attr :=
    { ino := 10, size := 0, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedPositiveEntryOut : EntryOut :=
    { nodeid := 10, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedPositiveAttr }
  let expectedPositiveEntry : Entry :=
    { path := ["data", name255Str],
      kind := .virtual { version := 1, data := emptyBytes },
      attr :=
        { ino := 10, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
          ctimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := true }
  let setupNodeChecks : List CheckCase :=
    [ checkEq "WM13 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM13 setup file nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM13 setup existing nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM13 setup ro nodeid 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "WM13 setup deny nodeid 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "WM13 setup noexec nodeid 7" (7 : UInt64) (entryNodeIdOf run7.result)
    , checkEq "WM13 setup other-owner nodeid 8" (8 : UInt64) (entryNodeIdOf run8.result)
    , checkEq "WM13 setup group-only nodeid 9" (9 : UInt64) (entryNodeIdOf run9.result)
    , checkEq "WM13 setup nextNodeId 10" (10 : NodeId) setupState.nextNodeId
    , checkEq "WM13 setup clock 0" (0 : UInt64) setupState.clock ]
  let cases : List CheckCase :=
    setupNodeChecks
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks
    ++ r20.checks
    ++ errorStepChecks "WM13 unbound parent 999" 20 .noent setupState r20
    ++ r21.checks
    ++ errorStepChecks "WM13 parent regular file" 21 .notdir setupState r21
    ++ r22.checks
    ++ errorStepChecks "WM13 parent rofs precedes policy" 22 .rofs setupState r22
    ++ r23.checks
    ++ errorStepChecks "WM13 parent deny policy" 23 .perm setupState r23
    ++ r24.checks
    ++ errorStepChecks "WM13 parent noexec owner" 24 .acces setupState r24
    ++ r25.checks
    ++ errorStepChecks "WM13 parent other-owner other caller" 25 .acces setupState r25
    ++ r26.checks
    ++ errorStepChecks "WM13 parent group-only group caller" 26 .acces setupState r26
    ++ r27.checks
    ++ errorStepChecks "WM13 name slash inval precedes type" 27 .inval setupState r27
    ++ r28.checks
    ++ errorStepChecks "WM13 name dot inval precedes type" 28 .inval setupState r28
    ++ r29.checks
    ++ errorStepChecks "WM13 name dotdot inval precedes type" 29 .inval setupState r29
    ++ r30.checks
    ++ errorStepChecks "WM13 name invalid UTF-8 inval precedes type" 30 .inval
        setupState r30
    ++ r31.checks
    ++ errorStepChecks "WM13 name 256 bytes nametoolong precedes type" 31 .nametoolong
        setupState r31
    ++ r32.checks
    ++ errorStepChecks "WM13 metadata name exist precedes type" 32 .exist setupState r32
    ++ r33.checks
    ++ errorStepChecks "WM13 existing child exist precedes type" 33 .exist setupState r33
    ++ errorReplyChecks "WM13 direct empty name" .inval resEmptyName
    ++ outHeaderChecks "WM13 direct empty name" 34 Fuse.outHeaderSize resEmptyName
    ++ [ checkEq "WM13 direct empty name whole state unchanged" setupState stateEmptyName ]
    ++ r35.checks
    ++ okEntryChecks "WM13 positive 255-name regular" r35.result (fun entry =>
        [ checkEq "WM13 positive entryOut binds exact" expectedPositiveEntryOut entry ])
    ++ outHeaderChecks "WM13 positive" 35 (Fuse.outHeaderSize + Fuse.entryOutSize)
        r35.result
    ++ [ checkEq "WM13 positive clock binds 1" (1 : UInt64) r35.mem.clock
       , checkEq "WM13 positive nextNodeId binds 11" (11 : NodeId) r35.mem.nextNodeId
       , checkEq "WM13 positive nodeId binds 10" (some (10 : NodeId))
           (Fuse.Mem.nodeId? r35.mem ["data", name255Str])
       , checkEq "WM13 positive nodePath binds path" (some ["data", name255Str])
           (Fuse.Mem.nodePath? r35.mem 10)
       , checkEq "WM13 positive handles unchanged" setupState.handles r35.mem.handles
       , checkEq "WM13 positive provider entry binds exact"
           (some expectedPositiveEntry)
           (Fuse.Provider.findEntry? r35.mem.provider ["data", name255Str]) ]
  { name := "WM13", cases := cases }

-- MEM14 -----------------------------------------------------------------------------------------

def mem14Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let target : ByteArray := "target/path".toUTF8
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let emptyContent : VirtualContent := { version := 1, data := emptyBytes }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "file"], kind := .virtual emptyContent, attr := fileAttr,
        openPolicy := .mode, writable := true }
  let symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name target : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.symlink name target }
  let readlinkRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique nodeid uid gid, body := .readlink }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem
    (symlinkRequest 3 2 uid gid "link".toUTF8 target)
  let run4 := driveRequest run3.session run3.mem (readlinkRequest 4 3 uid gid)
  let run5 := driveRequest run4.session run4.mem (getattrRequest 5 3 uid gid)
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "link")
  let run7 := driveRequest run6.session run6.mem (openFlagsRequest 7 3 0x0 uid gid)
  let run8 := driveRequest run7.session run7.mem (openFlagsRequest 8 3 0x1 uid gid)
  let run9 := driveRequest run8.session run8.mem (readlinkRequest 9 2 uid gid)
  let run10Lookup := driveRequest run9.session run9.mem
    (lookupRequest 40 2 uid gid "file")
  let run10Readlink := driveRequest run10Lookup.session run10Lookup.mem
    (readlinkRequest 10 4 uid gid)
  let run11 := driveRequest run10Readlink.session run10Readlink.mem
    (readlinkRequest 11 999 uid gid)
  let run12 := driveRequest run11.session run11.mem (opendirRequest 12 2 uid gid)
  let run13 := driveRequest run12.session run12.mem
    (readdirRequest 13 1 0 4096 uid gid)
  let run14 := driveRequest run13.session run13.mem (releasedirRequest 14 1 uid gid)
  let expectedAttr : Attr :=
    { ino := 3, size := 11, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedAttr }
  let expectedAttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := expectedAttr }
  let expectedDirents : List Dirent :=
    [ { ino := 5, off := 1, direntType := 8, name := ".metadata.json".toUTF8 }
    , { ino := 4, off := 2, direntType := 8, name := "file".toUTF8 }
    , { ino := 3, off := 3, direntType := 10, name := "link".toUTF8 } ]
  let expectedReaddirLen : Nat :=
    Fuse.outHeaderSize + Fuse.direntSize ".metadata.json".toUTF8.size
      + Fuse.direntSize "file".toUTF8.size + Fuse.direntSize "link".toUTF8.size
  let cases : List CheckCase :=
    [ checkEq "MEM14 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "MEM14 setup nextNodeId 3" (3 : NodeId) run2.mem.nextNodeId
    , checkEq "MEM14 setup clock 0" (0 : UInt64) run2.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ okEntryChecks "MEM14 symlink link" run3.result (fun entry =>
        [ checkEq "MEM14 symlink entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "MEM14 symlink link" 3
        (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
    ++ [ checkEq "MEM14 symlink clock binds 1" (1 : UInt64) run3.mem.clock
       , checkEq "MEM14 symlink nextNodeId binds 4" (4 : NodeId) run3.mem.nextNodeId
       , checkEq "MEM14 symlink handles nextFh 1" (1 : UInt64)
           run3.mem.handles.nextFh
       , checkEq "MEM14 symlink handles list empty" ([] : List Handle)
           run3.mem.handles.handles
       , checkEq "MEM14 symlink nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "link"])
       , checkEq "MEM14 symlink nodePath binds path" (some ["data", "link"])
           (Fuse.Mem.nodePath? run3.mem 3) ]
    ++ run4.checks
    ++ okDataChecks "MEM14 readlink link" run4.result (fun bytes =>
        [ checkBytesEq "MEM14 readlink target bytes" target bytes ])
    ++ outHeaderChecks "MEM14 readlink link" 4 (Fuse.outHeaderSize + target.size)
        run4.result
    ++ [ checkEq "MEM14 readlink leaves whole state unchanged" run3.mem run4.mem ]
    ++ run5.checks
    ++ okAttrChecks "MEM14 getattr link" run5.result (fun out =>
        [ checkEq "MEM14 getattr attrOut binds exact" expectedAttrOut out ])
    ++ outHeaderChecks "MEM14 getattr link" 5 (Fuse.outHeaderSize + Fuse.attrOutSize)
        run5.result
    ++ [ checkEq "MEM14 getattr leaves state unchanged" run4.mem run5.mem ]
    ++ run6.checks
    ++ okEntryChecks "MEM14 lookup link" run6.result (fun entry =>
        [ checkEq "MEM14 lookup entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "MEM14 lookup link" 6 (Fuse.outHeaderSize + Fuse.entryOutSize)
        run6.result
    ++ [ checkEq "MEM14 lookup link state unchanged" run5.mem run6.mem ]
    ++ run7.checks
    ++ errorReplyChecks "MEM14 read open symlink" .loop run7.result
    ++ outHeaderChecks "MEM14 read open symlink" 7 Fuse.outHeaderSize run7.result
    ++ [ checkEq "MEM14 read open symlink state unchanged" run6.mem run7.mem
       , checkEq "MEM14 read open symlink nextFh 1" (1 : UInt64)
           run7.mem.handles.nextFh
       , checkEq "MEM14 read open symlink handles empty" ([] : List Handle)
           run7.mem.handles.handles
       , checkEq "MEM14 read open symlink clock 1" (1 : UInt64) run7.mem.clock ]
    ++ run8.checks
    ++ errorReplyChecks "MEM14 write open symlink" .loop run8.result
    ++ outHeaderChecks "MEM14 write open symlink" 8 Fuse.outHeaderSize run8.result
    ++ [ checkEq "MEM14 write open symlink state unchanged" run7.mem run8.mem ]
    ++ run9.checks
    ++ errorReplyChecks "MEM14 readlink directory" .inval run9.result
    ++ outHeaderChecks "MEM14 readlink directory" 9 Fuse.outHeaderSize run9.result
    ++ [ checkEq "MEM14 readlink directory state unchanged" run8.mem run9.mem ]
    ++ run10Lookup.checks
    ++ okEntryChecks "MEM14 lookup file" run10Lookup.result (fun entry =>
        [ checkEq "MEM14 lookup file nodeid binds 4" (4 : UInt64) entry.nodeid ])
    ++ outHeaderChecks "MEM14 lookup file" 40
        (Fuse.outHeaderSize + Fuse.entryOutSize) run10Lookup.result
    ++ [ checkEq "MEM14 lookup file binds node 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run10Lookup.mem ["data", "file"])
       , checkEq "MEM14 lookup file nextNodeId binds 5" (5 : NodeId)
           run10Lookup.mem.nextNodeId ]
    ++ run10Readlink.checks
    ++ errorReplyChecks "MEM14 readlink regular file" .inval run10Readlink.result
    ++ outHeaderChecks "MEM14 readlink regular file" 10 Fuse.outHeaderSize
        run10Readlink.result
    ++ [ checkEq "MEM14 readlink regular file state unchanged"
          run10Lookup.mem run10Readlink.mem
       , checkEq "MEM14 readlink regular file clock 1" (1 : UInt64)
           run10Readlink.mem.clock
       , checkEq "MEM14 readlink regular file nextFh 1" (1 : UInt64)
           run10Readlink.mem.handles.nextFh ]
    ++ run11.checks
    ++ errorReplyChecks "MEM14 readlink unbound 999" .noent run11.result
    ++ outHeaderChecks "MEM14 readlink unbound 999" 11 Fuse.outHeaderSize run11.result
    ++ [ checkEq "MEM14 readlink unbound state unchanged"
          run10Readlink.mem run11.mem ]
    ++ run12.checks
    ++ okOpenChecks "MEM14 opendir data" run12.result (fun out =>
        [ checkEq "MEM14 opendir fh binds 1" (1 : UInt64) out.fh
        , checkEq "MEM14 opendir openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "MEM14 opendir backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "MEM14 opendir data" 12 (Fuse.outHeaderSize + Fuse.openOutSize)
        run12.result
    ++ [ checkEq "MEM14 opendir binds metadata node 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? run12.mem ["data", ".metadata.json"])
       , checkEq "MEM14 opendir nextNodeId binds 6" (6 : NodeId)
           run12.mem.nextNodeId
       , checkEq "MEM14 opendir dirHandles binds fh 1 node 2"
           [{ fh := 1, nodeId := 2 }] run12.mem.dirHandles
       , checkEq "MEM14 opendir clock stays 1" (1 : UInt64) run12.mem.clock
       , checkEq "MEM14 opendir handles unchanged" run11.mem.handles run12.mem.handles
       , checkEq "MEM14 opendir provider unchanged" run11.mem.provider run12.mem.provider ]
    ++ run13.checks
    ++ okDirectoryChecks "MEM14 readdir data" run13.result (fun entries =>
        [ checkEq "MEM14 readdir entries bind exact" expectedDirents entries ])
    ++ outHeaderChecks "MEM14 readdir data" 13 expectedReaddirLen run13.result
    ++ [ checkEq "MEM14 readdir leaves state unchanged" run12.mem run13.mem ]
    ++ run14.checks
    ++ okEmptyChecks "MEM14 releasedir" run14.result
    ++ outHeaderChecks "MEM14 releasedir" 14 Fuse.outHeaderSize run14.result
    ++ [ checkEq "MEM14 releasedir clears dirHandles" ([] : List Fuse.Mem.DirHandle)
           run14.mem.dirHandles
       , checkEq "MEM14 releasedir clears dirStreams" ([] : List Fuse.Mem.DirStream)
           run14.mem.dirStreams
       , checkEq "MEM14 releasedir clock stays 1" (1 : UInt64) run14.mem.clock
       , checkEq "MEM14 releasedir handles unchanged" run13.mem.handles
           run14.mem.handles
       , checkEq "MEM14 releasedir nextFh 1" (1 : UInt64)
           run14.mem.handles.nextFh ]
  { name := "MEM14", cases := cases }

-- WM14 ------------------------------------------------------------------------------------------

def wm14Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state : Fuse.Mem.State :=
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
  let symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
      (name target : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.symlink name target }
  let readlinkRequest (unique nodeid : UInt64) (uid gid : UInt32) : Request :=
    { header := memHeader unique nodeid uid gid, body := .readlink }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let runSetup := driveRequest run2.session run2.mem
    (lookupRequest 9 2 uid gid "orig")
  let run3 := driveRequest runSetup.session runSetup.mem
    (linkRequest 3 2 3 uid gid "alias".toUTF8)
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "alias")
  let run5 := driveRequest run4.session run4.mem (openFlagsRequest 5 3 0x0 uid gid)
  let run6 := driveRequest run5.session run5.mem (readRequest 6 1 0 16 uid gid)
  let run7 := driveRequest run6.session run6.mem (openFlagsRequest 7 3 0x0 uid gid)
  let run8 := driveRequest run7.session run7.mem (readRequest 8 2 0 16 uid gid)
  let expectedAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedAttr }
  let expectedStoredAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State) :
      List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds shared content"
          (NodeKind.virtual origContent) entry.kind
      , checkEq s!"{label} attr binds shared nlink and ctime"
          expectedStoredAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let expectedHandle1 : Handle :=
    { fh := 1, nodeId := 3, payload := .virtual origContent }
  let expectedHandle2 : Handle :=
    { fh := 2, nodeId := 3, payload := .virtual origContent }
  let symState : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
  let symInit := driveInit (initRequest 1)
  let symData := driveRequest symInit.session symState (lookupRequest 2 1 uid gid "data")
  let symRun := driveRequest symData.session symData.mem
    (symlinkRequest 30 2 uid gid "sym".toUTF8 "t1".toUTF8)
  let symLink := driveRequest symRun.session symRun.mem
    (linkRequest 31 2 3 uid gid "sym-alias".toUTF8)
  let symReadlink := driveRequest symLink.session symLink.mem
    (readlinkRequest 32 3 uid gid)
  let symEntryAttr : Attr :=
    { ino := 3, size := 2, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let symEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := symEntryAttr }
  let symLinkedAttr : Attr :=
    { symEntryAttr with ctime := 2, nlink := 2 }
  let symLinkedEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := symLinkedAttr }
  let symStoredAttr : NodeAttr :=
    { ino := 3, size := 2, mode := 0o777, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let symStoredChecks (label : String) (path : Path) : List CheckCase :=
    match Fuse.Provider.findEntry? symLink.mem.provider path with
    | some entry =>
      [ checkEq s!"{label} kind binds empty virtual content"
          (NodeKind.virtual { version := 1, data := emptyBytes }) entry.kind
      , checkEq s!"{label} attr binds shared symlink attrs" symStoredAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} writable binds false" false entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored symlink entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "WM14 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM14 setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf runSetup.result)
    , checkEq "WM14 setup nextNodeId 4" (4 : NodeId) runSetup.mem.nextNodeId
    , checkEq "WM14 setup clock 0" (0 : UInt64) runSetup.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ runSetup.checks
    ++ run3.checks
    ++ okEntryChecks "WM14 link alias" run3.result (fun entry =>
        [ checkEq "WM14 link entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "WM14 link alias" 3
        (Fuse.outHeaderSize + Fuse.entryOutSize) run3.result
    ++ [ checkEq "WM14 link clock binds 1" (1 : UInt64) run3.mem.clock
       , checkEq "WM14 link nextNodeId 4 unchanged" (4 : NodeId) run3.mem.nextNodeId
       , checkEq "WM14 link handles unchanged" runSetup.mem.handles run3.mem.handles
       , checkEq "WM14 link nodeId orig binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "orig"])
       , checkEq "WM14 link nodeId alias binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? run3.mem ["data", "alias"])
       , checkEq "WM14 link nodePath 3 binds first orig" (some ["data", "orig"])
           (Fuse.Mem.nodePath? run3.mem 3) ]
    ++ storedChecks "WM14 link orig stored" ["data", "orig"] run3.mem
    ++ storedChecks "WM14 link alias stored" ["data", "alias"] run3.mem
    ++ run4.checks
    ++ okEntryChecks "WM14 lookup alias" run4.result (fun entry =>
        [ checkEq "WM14 lookup alias entryOut binds exact" expectedEntryOut entry ])
    ++ outHeaderChecks "WM14 lookup alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) run4.result
    ++ [ checkEq "WM14 lookup alias state unchanged" run3.mem run4.mem ]
    ++ run5.checks
    ++ okOpenChecks "WM14 open read node 3" run5.result (fun out =>
        [ checkEq "WM14 open fh 1" (1 : UInt64) out.fh
        , checkEq "WM14 open openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "WM14 open backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "WM14 open read node 3" 5
        (Fuse.outHeaderSize + Fuse.openOutSize) run5.result
    ++ [ checkEq "WM14 open handle 1 binds pinned snapshot"
          (some expectedHandle1) (run5.mem.handles.findHandle? 1)
       , checkEq "WM14 open nextFh binds 2" (2 : UInt64) run5.mem.handles.nextFh
       , checkEq "WM14 open clock stays 1" (1 : UInt64) run5.mem.clock
       , checkEq "WM14 open provider unchanged" run4.mem.provider run5.mem.provider ]
    ++ run6.checks
    ++ okDataChecks "WM14 read fh 1" run6.result (fun bytes =>
        [ checkBytesEq "WM14 read fh 1 bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM14 read fh 1" 6 (Fuse.outHeaderSize + 3) run6.result
    ++ [ checkEq "WM14 read fh 1 leaves state unchanged" run5.mem run6.mem ]
    ++ run7.checks
    ++ okOpenChecks "WM14 open read node 3 second" run7.result (fun out =>
        [ checkEq "WM14 open second fh 2" (2 : UInt64) out.fh
        , checkEq "WM14 open second openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "WM14 open second backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "WM14 open read node 3 second" 7
        (Fuse.outHeaderSize + Fuse.openOutSize) run7.result
    ++ [ checkEq "WM14 open second handle 2 binds pinned snapshot"
          (some expectedHandle2) (run7.mem.handles.findHandle? 2)
       , checkEq "WM14 open second nextFh binds 3" (3 : UInt64)
           run7.mem.handles.nextFh
       , checkEq "WM14 open second provider unchanged"
           run6.mem.provider run7.mem.provider ]
    ++ run8.checks
    ++ okDataChecks "WM14 read fh 2" run8.result (fun bytes =>
        [ checkBytesEq "WM14 read fh 2 bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM14 read fh 2" 8 (Fuse.outHeaderSize + 3) run8.result
    ++ [ checkEq "WM14 read fh 2 leaves state unchanged" run7.mem run8.mem ]
    ++ symInit.checks ++ symData.checks ++ symRun.checks
    ++ okEntryChecks "WM14 symlink create" symRun.result (fun entry =>
        [ checkEq "WM14 symlink entryOut binds exact" symEntryOut entry ])
    ++ outHeaderChecks "WM14 symlink create" 30
        (Fuse.outHeaderSize + Fuse.entryOutSize) symRun.result
    ++ [ checkEq "WM14 symlink clock binds 1" (1 : UInt64) symRun.mem.clock
       , checkEq "WM14 symlink nextNodeId 4" (4 : NodeId) symRun.mem.nextNodeId
       , checkEq "WM14 symlink nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? symRun.mem ["data", "sym"]) ]
    ++ symLink.checks
    ++ okEntryChecks "WM14 symlink link sym-alias" symLink.result (fun entry =>
        [ checkEq "WM14 symlink link entryOut binds exact" symLinkedEntryOut entry ])
    ++ outHeaderChecks "WM14 symlink link sym-alias" 31
        (Fuse.outHeaderSize + Fuse.entryOutSize) symLink.result
    ++ [ checkEq "WM14 symlink link clock binds 2" (2 : UInt64) symLink.mem.clock
       , checkEq "WM14 symlink link nextNodeId stays 4" (4 : NodeId)
           symLink.mem.nextNodeId
       , checkEq "WM14 symlink link nodeId alias binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? symLink.mem ["data", "sym-alias"])
       , checkEq "WM14 symlink link nodePath binds sym" (some ["data", "sym"])
           (Fuse.Mem.nodePath? symLink.mem 3) ]
    ++ symStoredChecks "WM14 symlink link sym" ["data", "sym"]
    ++ symStoredChecks "WM14 symlink link sym-alias" ["data", "sym-alias"]
    ++ symReadlink.checks
    ++ okDataChecks "WM14 readlink shared node" symReadlink.result (fun bytes =>
        [ checkBytesEq "WM14 readlink target bytes" "t1".toUTF8 bytes ])
    ++ outHeaderChecks "WM14 readlink shared node" 32 (Fuse.outHeaderSize + 2)
        symReadlink.result
    ++ [ checkEq "WM14 readlink leaves state unchanged" symLink.mem symReadlink.mem ]
  { name := "WM14", cases := cases }

-- WM15 ------------------------------------------------------------------------------------------

def wm15Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let groupGid : UInt32 := 2000
  let otherUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let existingAttr : NodeAttr :=
    { ino := 12, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 13, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 14, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let noexecAttr : NodeAttr :=
    { ino := 15, size := 0, mode := 0o600, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let otherOwnerAttr : NodeAttr :=
    { ino := 16, size := 0, mode := 0o700, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let groupOnlyAttr : NodeAttr :=
    { ino := 17, size := 0, mode := 0o755, nlink := 2, uid := 0, gid := 0,
      mtime := 1, mtimeNsec := 0 }
  let srcAttr : NodeAttr :=
    { ino := 18, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let goneAttr : NodeAttr :=
    { ino := 19, size := 0, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let emptyContent : VirtualContent := { version := 1, data := emptyBytes }
  let srcContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "file"], kind := .virtual emptyContent, attr := fileAttr,
        openPolicy := .mode, writable := false }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "existing"], kind := .virtual emptyContent,
        attr := existingAttr, openPolicy := .mode, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .directory, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny"], kind := .directory, attr := denyAttr,
        openPolicy := .deny .perm, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "noexec"], kind := .directory, attr := noexecAttr,
        openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "other-owner"], kind := .directory, attr := otherOwnerAttr,
        openPolicy := .mode, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "group-only"], kind := .directory, attr := groupOnlyAttr,
        openPolicy := .mode, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "src"], kind := .virtual srcContent, attr := srcAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s9
      { path := ["data", "gone"], kind := .virtual emptyContent, attr := goneAttr,
        openPolicy := .mode, writable := true }
  let linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "file")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "existing")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "ro")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "deny")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "noexec")
  let run8 := driveRequest run7.session run7.mem
    (lookupRequest 8 2 uid gid "other-owner")
  let run9 := driveRequest run8.session run8.mem
    (lookupRequest 9 2 uid gid "group-only")
  let run10 := driveRequest run9.session run9.mem (lookupRequest 10 2 uid gid "src")
  let run11 := driveRequest run10.session run10.mem (lookupRequest 11 2 uid gid "gone")
  let runUnlink := driveRequest run11.session run11.mem
    (unlinkRequest 12 2 uid gid "gone".toUTF8)
  let setupState := runUnlink.mem
  let name255Str : String := String.ofList (List.replicate 255 'a')
  let name256Str : String := String.ofList (List.replicate 256 'a')
  let name256 : ByteArray := name256Str.toUTF8
  let errorStepChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" prior run.mem ]
  let r20 := driveRequest runUnlink.session setupState
    (linkRequest 20 999 999 uid gid "a/b".toUTF8)
  let r21 := driveRequest r20.session setupState
    (linkRequest 21 3 999 uid gid "a/b".toUTF8)
  let r22 := driveRequest r21.session setupState
    (linkRequest 22 5 999 uid gid "a/b".toUTF8)
  let r23 := driveRequest r22.session setupState
    (linkRequest 23 6 999 uid gid "a/b".toUTF8)
  let r24 := driveRequest r23.session setupState
    (linkRequest 24 7 999 uid gid "a/b".toUTF8)
  let r25 := driveRequest r24.session setupState
    (linkRequest 25 8 999 otherUid otherGid "a/b".toUTF8)
  let r26 := driveRequest r25.session setupState
    (linkRequest 26 9 999 groupUid groupGid "a/b".toUTF8)
  let r27 := driveRequest r26.session setupState
    (linkRequest 27 2 999 uid gid "a/b".toUTF8)
  let r28 := driveRequest r27.session setupState
    (linkRequest 28 2 999 uid gid ".".toUTF8)
  let r29 := driveRequest r28.session setupState
    (linkRequest 29 2 999 uid gid "..".toUTF8)
  let r30 := driveRequest r29.session setupState
    (linkRequest 30 2 999 uid gid (bytesOf [0xff]))
  let r31 := driveRequest r30.session setupState
    (linkRequest 31 2 999 uid gid name256)
  let r32 := driveRequest r31.session setupState
    (linkRequest 32 2 999 uid gid ".metadata.json".toUTF8)
  let r33 := driveRequest r32.session setupState
    (linkRequest 33 2 999 uid gid "existing".toUTF8)
  let reqEmptyName : Request :=
    { header := memHeader 34 2 uid gid,
      body := RequestBody.link { oldnodeid := 999 } emptyBytes }
  let (stateEmptyName, resEmptyName) := Fuse.Mem.handleRequest setupState reqEmptyName
  let metaRecord : Fuse.Provider.Metadata := { version := 1, entries := [("k", "v")] }
  let stateWithMeta := Fuse.Mem.putMetadata setupState scopeA ["data"] metaRecord
  let metaLookup := driveRequest r33.session stateWithMeta
    (lookupRequest 50 2 uid gid ".metadata.json")
  let metaLink := driveRequest metaLookup.session metaLookup.mem
    (linkRequest 51 2 12 uid gid "meta-link".toUTF8)
  let r35 := driveRequest r33.session setupState
    (linkRequest 35 2 999 uid gid "fresh1".toUTF8)
  let r36 := driveRequest r35.session setupState
    (linkRequest 36 2 2 uid gid "fresh2".toUTF8)
  let r37 := driveRequest r36.session setupState
    (linkRequest 37 2 11 uid gid "fresh-gone".toUTF8)
  let r40 := driveRequest r37.session setupState
    (linkRequest 40 2 10 uid gid "src-link".toUTF8)
  let r41 := driveRequest r40.session r40.mem
    (linkRequest 41 2 999 uid gid "post".toUTF8)
  let expectedPositiveAttr : Attr :=
    { ino := 10, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let expectedPositiveEntryOut : EntryOut :=
    { nodeid := 10, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := expectedPositiveAttr }
  let expectedPositiveStoredAttr : NodeAttr :=
    { ino := 18, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State) :
      List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds shared content"
          (NodeKind.virtual srcContent) entry.kind
      , checkEq s!"{label} attr binds shared nlink and ctime"
          expectedPositiveStoredAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "WM15 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM15 setup file nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM15 setup existing nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM15 setup ro nodeid 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "WM15 setup deny nodeid 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "WM15 setup noexec nodeid 7" (7 : UInt64) (entryNodeIdOf run7.result)
    , checkEq "WM15 setup other-owner nodeid 8" (8 : UInt64) (entryNodeIdOf run8.result)
    , checkEq "WM15 setup group-only nodeid 9" (9 : UInt64) (entryNodeIdOf run9.result)
    , checkEq "WM15 setup src nodeid 10" (10 : UInt64) (entryNodeIdOf run10.result)
    , checkEq "WM15 setup gone nodeid 11" (11 : UInt64) (entryNodeIdOf run11.result)
    , checkEq "WM15 setup nextNodeId 12" (12 : NodeId) setupState.nextNodeId
    , checkEq "WM15 setup clock 0" (0 : UInt64) setupState.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks
    ++ run11.checks
    ++ runUnlink.checks
    ++ okEmptyChecks "WM15 setup unlink gone" runUnlink.result
    ++ outHeaderChecks "WM15 setup unlink gone" 12 Fuse.outHeaderSize runUnlink.result
    ++ [ checkEq "WM15 setup gone binding retained" (some (11 : NodeId))
           (Fuse.Mem.nodeId? setupState ["data", "gone"])
       , checkEq "WM15 setup gone entry removed" (none : Option Entry)
           (Fuse.Provider.findEntry? setupState.provider ["data", "gone"])
       , checkEq "WM15 setup clock stays 0" (0 : UInt64) setupState.clock ]
    ++ r20.checks
    ++ errorStepChecks "WM15 unbound parent 999" 20 .noent setupState r20
    ++ r21.checks
    ++ errorStepChecks "WM15 parent regular file" 21 .notdir setupState r21
    ++ r22.checks
    ++ errorStepChecks "WM15 parent rofs precedes policy" 22 .rofs setupState r22
    ++ r23.checks
    ++ errorStepChecks "WM15 parent deny policy" 23 .perm setupState r23
    ++ r24.checks
    ++ errorStepChecks "WM15 parent noexec owner" 24 .acces setupState r24
    ++ r25.checks
    ++ errorStepChecks "WM15 parent other-owner other caller" 25 .acces setupState r25
    ++ r26.checks
    ++ errorStepChecks "WM15 parent group-only group caller" 26 .acces setupState r26
    ++ r27.checks
    ++ errorStepChecks "WM15 name slash inval precedes source" 27 .inval setupState r27
    ++ r28.checks
    ++ errorStepChecks "WM15 name dot inval precedes source" 28 .inval setupState r28
    ++ r29.checks
    ++ errorStepChecks "WM15 name dotdot inval precedes source" 29 .inval setupState r29
    ++ r30.checks
    ++ errorStepChecks "WM15 name invalid UTF-8 inval precedes source" 30 .inval
        setupState r30
    ++ r31.checks
    ++ errorStepChecks "WM15 name 256 bytes nametoolong precedes source" 31
        .nametoolong setupState r31
    ++ r32.checks
    ++ errorStepChecks "WM15 metadata name exist precedes source" 32 .exist
        setupState r32
    ++ r33.checks
    ++ errorStepChecks "WM15 existing child exist precedes source" 33 .exist
        setupState r33
    ++ errorReplyChecks "WM15 direct empty name" .inval resEmptyName
    ++ outHeaderChecks "WM15 direct empty name" 34 Fuse.outHeaderSize resEmptyName
    ++ [ checkEq "WM15 direct empty name whole state unchanged"
          setupState stateEmptyName ]
    ++ metaLookup.checks
    ++ okEntryChecks "WM15 metadata lookup synthetic" metaLookup.result (fun entry =>
        [ checkEq "WM15 metadata lookup nodeid binds 12" (12 : UInt64) entry.nodeid ])
    ++ outHeaderChecks "WM15 metadata lookup synthetic" 50
        (Fuse.outHeaderSize + Fuse.entryOutSize) metaLookup.result
    ++ [ checkEq "WM15 metadata lookup binds 12" (some (12 : NodeId))
           (Fuse.Mem.nodeId? metaLookup.mem ["data", ".metadata.json"])
       , checkEq "WM15 metadata lookup nextNodeId binds 13" (13 : NodeId)
           metaLookup.mem.nextNodeId ]
    ++ metaLink.checks
    ++ errorStepChecks "WM15 metadata source rofs" 51 .rofs metaLookup.mem metaLink
    ++ r35.checks
    ++ errorStepChecks "WM15 unbound source noent" 35 .noent setupState r35
    ++ r36.checks
    ++ errorStepChecks "WM15 directory source perm" 36 .perm setupState r36
    ++ r37.checks
    ++ errorStepChecks "WM15 removed single-link source noent" 37 .noent setupState r37
    ++ r40.checks
    ++ okEntryChecks "WM15 positive src link" r40.result (fun entry =>
        [ checkEq "WM15 positive entryOut binds exact"
            expectedPositiveEntryOut entry ])
    ++ outHeaderChecks "WM15 positive src link" 40
        (Fuse.outHeaderSize + Fuse.entryOutSize) r40.result
    ++ [ checkEq "WM15 positive clock binds 1" (1 : UInt64) r40.mem.clock
       , checkEq "WM15 positive nextNodeId stays 12" (12 : NodeId)
           r40.mem.nextNodeId
       , checkEq "WM15 positive nodeId src binds 10" (some (10 : NodeId))
           (Fuse.Mem.nodeId? r40.mem ["data", "src"])
       , checkEq "WM15 positive nodeId src-link binds 10" (some (10 : NodeId))
           (Fuse.Mem.nodeId? r40.mem ["data", "src-link"])
       , checkEq "WM15 positive nodePath binds first src" (some ["data", "src"])
           (Fuse.Mem.nodePath? r40.mem 10) ]
    ++ storedChecks "WM15 positive src stored" ["data", "src"] r40.mem
    ++ storedChecks "WM15 positive src-link stored" ["data", "src-link"] r40.mem
    ++ r41.checks
    ++ errorStepChecks "WM15 post-positive unbound source leaves state" 41 .noent
        r40.mem r41
  { name := "WM15", cases := cases }

-- WM16 ------------------------------------------------------------------------------------------

def wm16Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state : Fuse.Mem.State :=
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
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0,
      mtime := 0, ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0,
      mode := 0, unused4 := 0, uid := 0, gid := 0, unused5 := 0 }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let runSetup := driveRequest run2.session run2.mem
    (lookupRequest 3 2 uid gid "orig")
  let linkRun := driveRequest runSetup.session runSetup.mem
    (linkRequest 4 2 3 uid gid "alias".toUTF8)
  let openRead1 := driveRequest linkRun.session linkRun.mem
    (openFlagsRequest 10 3 0x0 uid gid)
  let openWrite := driveRequest openRead1.session openRead1.mem
    (openFlagsRequest 11 3 0x1 uid gid)
  let write1 := driveRequest openWrite.session openWrite.mem
    (writeRequest 12 2 1 1 (bytesOf [9]) uid gid)
  let readPinned := driveRequest write1.session write1.mem
    (readRequest 13 1 0 16 uid gid)
  let openRead2 := driveRequest readPinned.session readPinned.mem
    (openFlagsRequest 14 3 0x0 uid gid)
  let readNew := driveRequest openRead2.session openRead2.mem
    (readRequest 15 3 0 16 uid gid)
  let openTrunc := driveRequest readNew.session readNew.mem
    (openFlagsRequest 16 3 0x201 uid gid)
  let readPinned3 := driveRequest openTrunc.session openTrunc.mem
    (readRequest 17 3 0 16 uid gid)
  let write2 := driveRequest readPinned3.session readPinned3.mem
    (writeRequest 18 4 0 2 (bytesOf [7, 8]) uid gid)
  let setattrSize := driveRequest write2.session write2.mem
    (setattrRequest 19 3 uid gid { sa0 with valid := fattrSize, size := 5 })
  let getattr1 := driveRequest setattrSize.session setattrSize.mem
    (getattrRequest 20 3 uid gid)
  let setattrMtime := driveRequest getattr1.session getattr1.mem
    (setattrRequest 21 3 uid gid
      { sa0 with valid := fattrMtime, mtime := 100, mtimensec := 7 })
  let getattr2 := driveRequest setattrMtime.session setattrMtime.mem
    (getattrRequest 22 3 uid gid)
  let openRead3 := driveRequest getattr2.session getattr2.mem
    (openFlagsRequest 23 3 0x0 uid gid)
  let readFresh := driveRequest openRead3.session openRead3.mem
    (readRequest 24 5 0 16 uid gid)
  let content1 : VirtualContent := origContent
  let content2 : VirtualContent := { version := 2, data := bytesOf [1, 9, 3] }
  let content3 : VirtualContent := { version := 3, data := emptyBytes }
  let content4 : VirtualContent := { version := 4, data := bytesOf [7, 8] }
  let content5 : VirtualContent := { version := 5, data := bytesOf [7, 8, 0, 0, 0] }
  let attr1 : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let attr2 : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let attr3 : NodeAttr :=
    { ino := 20, size := 0, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 3, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
      ctimeNsec := 0 }
  let attr4 : NodeAttr :=
    { ino := 20, size := 2, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 4, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 4,
      ctimeNsec := 0 }
  let attr5 : NodeAttr :=
    { ino := 20, size := 5, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 5, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 5,
      ctimeNsec := 0 }
  let attr6 : NodeAttr :=
    { ino := 20, size := 5, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 100, mtimeNsec := 7, atime := 0, atimeNsec := 0, ctime := 5,
      ctimeNsec := 0 }
  let wireAttr5 : Attr :=
    { ino := 3, size := 5, blocks := 0, atime := 0, mtime := 5, ctime := 5,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let wireAttr6 : Attr :=
    { ino := 3, size := 5, blocks := 0, atime := 0, mtime := 100, ctime := 5,
      atimensec := 0, mtimensec := 7, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let attrOut5 : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := wireAttr5 }
  let attrOut6 : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := wireAttr6 }
  let storedChecks (label : String) (st : Fuse.Mem.State)
      (content : VirtualContent) (attr : NodeAttr) : List CheckCase :=
    (match Fuse.Provider.findEntry? st.provider ["data", "orig"] with
    | some entry =>
      [ checkEq s!"{label} orig path" ["data", "orig"] entry.path
      , checkEq s!"{label} orig kind binds content"
          (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} orig attr binds stored attrs" attr entry.attr
      , checkEq s!"{label} orig openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} orig contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} orig writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} orig entry" "expected stored orig entry, observed none" ])
    ++ (match Fuse.Provider.findEntry? st.provider ["data", "alias"] with
    | some entry =>
      [ checkEq s!"{label} alias path" ["data", "alias"] entry.path
      , checkEq s!"{label} alias kind binds content"
          (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} alias attr binds stored attrs" attr entry.attr
      , checkEq s!"{label} alias openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} alias contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} alias writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} alias entry" "expected stored alias entry, observed none" ])
  let openChecks (label : String) (unique : UInt64) (fh : UInt64)
      (payload : HandlePayload) (prior : Fuse.Mem.State) (run : KernelRun) :
      List CheckCase :=
    okOpenChecks label run.result (fun out =>
      [ checkEq s!"{label} fh binds {fh}" fh out.fh
      , checkEq s!"{label} openFlags zero" (0 : UInt32) out.openFlags
      , checkEq s!"{label} backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.openOutSize) run.result
    ++ [ checkEq s!"{label} handle binds payload"
          (some { fh := fh, nodeId := 3, payload := payload })
          (run.mem.handles.findHandle? fh)
       , checkEq s!"{label} nextFh binds {fh + 1}" (fh + 1 : UInt64)
           run.mem.handles.nextFh
       , checkEq s!"{label} provider unchanged" prior.provider run.mem.provider ]
  let dataChecks (label : String) (unique : UInt64) (expected : ByteArray)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    okDataChecks label run.result (fun bytes =>
      [ checkBytesEq s!"{label} bytes bind expected" expected bytes ])
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + expected.size) run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let cases : List CheckCase :=
    [ checkEq "WM16 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM16 setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf runSetup.result)
    , checkEq "WM16 setup nextNodeId 4" (4 : NodeId) runSetup.mem.nextNodeId
    , checkEq "WM16 setup clock 0" (0 : UInt64) runSetup.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ runSetup.checks
    ++ linkRun.checks
    ++ okEntryChecks "WM16 link alias" linkRun.result (fun entry =>
        [ checkEq "WM16 link nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM16 link attr nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM16 link attr ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM16 link alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ storedChecks "WM16 link" linkRun.mem content1 attr1
    ++ [ checkEq "WM16 link clock binds 1" (1 : UInt64) linkRun.mem.clock
       , checkEq "WM16 link nextNodeId 4 unchanged" (4 : NodeId) linkRun.mem.nextNodeId ]
    ++ openRead1.checks
    ++ openChecks "WM16 step1 read open" 10 1 (.virtual content1) linkRun.mem openRead1
    ++ [ checkEq "WM16 step1 clock stays 1" (1 : UInt64) openRead1.mem.clock ]
    ++ openWrite.checks
    ++ openChecks "WM16 step2 write open" 11 2 (.writableVirtual false)
        openRead1.mem openWrite
    ++ [ checkEq "WM16 step2 write open clock stays 1" (1 : UInt64) openWrite.mem.clock ]
    ++ write1.checks
    ++ match write1.result with
       | .ok (.write out) =>
         [ checkEq "WM16 step3 write reply size binds 1" (1 : UInt32) out.size
         , checkEq "WM16 step3 write reply padding zero" (0 : UInt32) out.padding ]
       | other => [ failCase "WM16 step3 write reply"
                      s!"expected ok write reply, observed {repr other}" ]
    ++ outHeaderChecks "WM16 step3 write" 12 (Fuse.outHeaderSize + Fuse.writeOutSize)
        write1.result
    ++ [ checkEq "WM16 step3 clock binds 2" (2 : UInt64) write1.mem.clock
       , checkEq "WM16 step3 handles unchanged" openWrite.mem.handles
           write1.mem.handles ]
    ++ storedChecks "WM16 step3 write" write1.mem content2 attr2
    ++ readPinned.checks
    ++ dataChecks "WM16 step3 pinned read fh 1" 13 (bytesOf [1, 2, 3])
        write1.mem readPinned
    ++ openRead2.checks
    ++ openChecks "WM16 step3 read open 2" 14 3 (.virtual content2)
        readPinned.mem openRead2
    ++ readNew.checks
    ++ dataChecks "WM16 step3 read fh 3 live" 15 (bytesOf [1, 9, 3])
        openRead2.mem readNew
    ++ openTrunc.checks
    ++ openChecks "WM16 step4 truncating write open" 16 4 (.writableVirtual false)
        readNew.mem openTrunc
    ++ [ checkEq "WM16 step4 truncate clock binds 3" (3 : UInt64) openTrunc.mem.clock ]
    ++ storedChecks "WM16 step4 truncate" openTrunc.mem content3 attr3
    ++ readPinned3.checks
    ++ dataChecks "WM16 step4 pinned read fh 3" 17 (bytesOf [1, 9, 3])
        openTrunc.mem readPinned3
    ++ write2.checks
    ++ match write2.result with
       | .ok (.write out) =>
         [ checkEq "WM16 step4 write reply size binds 2" (2 : UInt32) out.size
         , checkEq "WM16 step4 write reply padding zero" (0 : UInt32) out.padding ]
       | other => [ failCase "WM16 step4 write reply"
                      s!"expected ok write reply, observed {repr other}" ]
    ++ outHeaderChecks "WM16 step4 write" 18 (Fuse.outHeaderSize + Fuse.writeOutSize)
        write2.result
    ++ [ checkEq "WM16 step4 clock binds 4" (4 : UInt64) write2.mem.clock
       , checkEq "WM16 step4 handles unchanged" readPinned3.mem.handles
           write2.mem.handles ]
    ++ storedChecks "WM16 step4 write" write2.mem content4 attr4
    ++ setattrSize.checks
    ++ okAttrChecks "WM16 step5 setattr size" setattrSize.result (fun out =>
        [ checkEq "WM16 step5 attrOut binds exact" attrOut5 out ])
    ++ outHeaderChecks "WM16 step5 setattr size" 19
        (Fuse.outHeaderSize + Fuse.attrOutSize) setattrSize.result
    ++ [ checkEq "WM16 step5 clock binds 5" (5 : UInt64) setattrSize.mem.clock
       , checkEq "WM16 step5 handles unchanged" write2.mem.handles
           setattrSize.mem.handles ]
    ++ storedChecks "WM16 step5 setattr size" setattrSize.mem content5 attr5
    ++ getattr1.checks
    ++ okAttrChecks "WM16 step5 getattr" getattr1.result (fun out =>
        [ checkEq "WM16 step5 getattr attrOut binds exact" attrOut5 out ])
    ++ outHeaderChecks "WM16 step5 getattr" 20
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattr1.result
    ++ [ checkEq "WM16 step5 getattr leaves state unchanged"
          setattrSize.mem getattr1.mem ]
    ++ setattrMtime.checks
    ++ okAttrChecks "WM16 step6 setattr mtime" setattrMtime.result (fun out =>
        [ checkEq "WM16 step6 attrOut binds exact" attrOut6 out ])
    ++ outHeaderChecks "WM16 step6 setattr mtime" 21
        (Fuse.outHeaderSize + Fuse.attrOutSize) setattrMtime.result
    ++ [ checkEq "WM16 step6 clock binds 6" (6 : UInt64) setattrMtime.mem.clock
       , checkEq "WM16 step6 handles unchanged" getattr1.mem.handles
           setattrMtime.mem.handles ]
    ++ storedChecks "WM16 step6 setattr mtime" setattrMtime.mem content5 attr6
    ++ getattr2.checks
    ++ okAttrChecks "WM16 step6 getattr" getattr2.result (fun out =>
        [ checkEq "WM16 step6 getattr attrOut binds exact" attrOut6 out ])
    ++ outHeaderChecks "WM16 step6 getattr" 22
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattr2.result
    ++ [ checkEq "WM16 step6 getattr leaves state unchanged"
          setattrMtime.mem getattr2.mem ]
    ++ openRead3.checks
    ++ openChecks "WM16 step6 read open 3" 23 5 (.virtual content5)
        getattr2.mem openRead3
    ++ [ checkEq "WM16 step6 read open clock stays 6" (6 : UInt64)
           openRead3.mem.clock ]
    ++ readFresh.checks
    ++ dataChecks "WM16 step6 fresh read fh 5" 24 (bytesOf [7, 8, 0, 0, 0])
        openRead3.mem readFresh
  { name := "WM16", cases := cases }

-- WM17a -----------------------------------------------------------------------------------------

def wm17aGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state : Fuse.Mem.State :=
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
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "orig")
  let linkRun := driveRequest run3.session run3.mem
    (linkRequest 4 2 3 uid gid "alias".toUTF8)
  let openRun := driveRequest linkRun.session linkRun.mem
    (openFlagsRequest 5 3 0x0 uid gid)
  let unlinkRun := driveRequest openRun.session openRun.mem
    (unlinkRequest 6 2 uid gid "alias".toUTF8)
  let readRun := driveRequest unlinkRun.session unlinkRun.mem
    (readRequest 7 1 0 16 uid gid)
  let getattrRun := driveRequest readRun.session readRun.mem
    (getattrRequest 8 3 uid gid)
  let lookupOrigRun := driveRequest getattrRun.session getattrRun.mem
    (lookupRequest 9 2 uid gid "orig")
  let lookupAliasRun := driveRequest lookupOrigRun.session lookupOrigRun.mem
    (lookupRequest 10 2 uid gid "alias")
  let releaseRun := driveRequest lookupAliasRun.session lookupAliasRun.mem
    (releaseRequest 11 1 uid gid)
  let remainingAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let remainingWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let remainingEntryOut : EntryOut :=
    { nodeid := 3, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := remainingWireAttr }
  let remainingAttrOut : AttrOut :=
    { attrValid := 0, attrValidNsec := 0, dummy := 0, attr := remainingWireAttr }
  let storedChecks : List CheckCase :=
    match Fuse.Provider.findEntry? unlinkRun.mem.provider ["data", "orig"] with
    | some entry =>
      [ checkEq "WM17a orig stored path" ["data", "orig"] entry.path
      , checkEq "WM17a orig stored kind binds content"
          (NodeKind.virtual origContent) entry.kind
      , checkEq "WM17a orig stored attr binds nlink 1 ctime 2"
          remainingAttr entry.attr
      , checkEq "WM17a orig stored openPolicy binds mode"
          OpenPolicy.mode entry.openPolicy
      , checkEq "WM17a orig stored contentVersion binds 0" (0 : UInt64)
          entry.contentVersion
      , checkEq "WM17a orig stored writable binds true" true entry.writable ]
    | none =>
      [ failCase "WM17a orig stored entry"
          "expected stored orig entry, observed none" ]
  let errorStepChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" prior run.mem ]
  let r12 := driveRequest releaseRun.session releaseRun.mem
    (unlinkRequest 12 2 uid gid "missing".toUTF8)
  let r13 := driveRequest r12.session releaseRun.mem
    (unlinkRequest 13 2 uid gid "alias".toUTF8)
  let r14 := driveRequest r13.session releaseRun.mem
    (unlinkRequest 14 2 uid gid ".metadata.json".toUTF8)
  let cases : List CheckCase :=
    [ checkEq "WM17a setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM17a setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM17a setup nextNodeId 4" (4 : NodeId) run3.mem.nextNodeId
    , checkEq "WM17a setup clock 0" (0 : UInt64) run3.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ linkRun.checks
    ++ okEntryChecks "WM17a link alias" linkRun.result (fun entry =>
        [ checkEq "WM17a link nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM17a link nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM17a link ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM17a link alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ [ checkEq "WM17a link clock binds 1" (1 : UInt64) linkRun.mem.clock ]
    ++ openRun.checks
    ++ okOpenChecks "WM17a open read node 3" openRun.result (fun out =>
        [ checkEq "WM17a open fh 1" (1 : UInt64) out.fh
        , checkEq "WM17a open openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "WM17a open backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "WM17a open read node 3" 5
        (Fuse.outHeaderSize + Fuse.openOutSize) openRun.result
    ++ [ checkEq "WM17a open handle 1 binds pinned snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual origContent })
          (openRun.mem.handles.findHandle? 1)
       , checkEq "WM17a open nextFh binds 2" (2 : UInt64)
           openRun.mem.handles.nextFh ]
    ++ unlinkRun.checks
    ++ okEmptyChecks "WM17a unlink alias" unlinkRun.result
    ++ outHeaderChecks "WM17a unlink alias" 6 Fuse.outHeaderSize unlinkRun.result
    ++ [ checkEq "WM17a unlink clock binds 2" (2 : UInt64) unlinkRun.mem.clock
       , checkEq "WM17a unlink nextNodeId stays 4" (4 : NodeId)
           unlinkRun.mem.nextNodeId
       , checkEq "WM17a unlink alias entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkRun.mem.provider ["data", "alias"])
       , checkEq "WM17a unlink alias nodeId absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? unlinkRun.mem ["data", "alias"])
       , checkEq "WM17a unlink orig nodeId binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? unlinkRun.mem ["data", "orig"])
       , checkEq "WM17a unlink nodePath binds orig" (some ["data", "orig"])
           (Fuse.Mem.nodePath? unlinkRun.mem 3)
       , checkEq "WM17a unlink id 3 not retired" false
           (Fuse.Mem.isRetiredNodeId unlinkRun.mem 3)
       , checkEq "WM17a unlink handles unchanged" openRun.mem.handles
           unlinkRun.mem.handles ]
    ++ storedChecks
    ++ readRun.checks
    ++ okDataChecks "WM17a read fh 1" readRun.result (fun bytes =>
        [ checkBytesEq "WM17a read fh 1 bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM17a read fh 1" 7 (Fuse.outHeaderSize + 3) readRun.result
    ++ [ checkEq "WM17a read fh 1 leaves state unchanged" unlinkRun.mem readRun.mem ]
    ++ getattrRun.checks
    ++ okAttrChecks "WM17a getattr node 3" getattrRun.result (fun out =>
        [ checkEq "WM17a getattr attrOut binds exact" remainingAttrOut out ])
    ++ outHeaderChecks "WM17a getattr node 3" 8
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattrRun.result
    ++ [ checkEq "WM17a getattr leaves state unchanged" readRun.mem getattrRun.mem ]
    ++ lookupOrigRun.checks
    ++ okEntryChecks "WM17a lookup orig" lookupOrigRun.result (fun entry =>
        [ checkEq "WM17a lookup orig entryOut binds exact" remainingEntryOut entry ])
    ++ outHeaderChecks "WM17a lookup orig" 9
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupOrigRun.result
    ++ [ checkEq "WM17a lookup orig leaves state unchanged"
          getattrRun.mem lookupOrigRun.mem ]
    ++ lookupAliasRun.checks
    ++ errorReplyChecks "WM17a lookup alias" .noent lookupAliasRun.result
    ++ outHeaderChecks "WM17a lookup alias" 10 Fuse.outHeaderSize lookupAliasRun.result
    ++ [ checkEq "WM17a lookup alias leaves state unchanged"
          lookupOrigRun.mem lookupAliasRun.mem ]
    ++ releaseRun.checks
    ++ okEmptyChecks "WM17a release fh 1" releaseRun.result
    ++ outHeaderChecks "WM17a release fh 1" 11 Fuse.outHeaderSize releaseRun.result
    ++ [ checkEq "WM17a release removes handle 1" (none : Option Handle)
           (releaseRun.mem.handles.findHandle? 1)
       , checkEq "WM17a release nextFh stays 2" (2 : UInt64)
           releaseRun.mem.handles.nextFh
       , checkEq "WM17a release clock stays 2" (2 : UInt64) releaseRun.mem.clock
       , checkEq "WM17a release bindings unchanged" lookupAliasRun.mem.nodes
           releaseRun.mem.nodes ]
    ++ r12.checks
    ++ errorStepChecks "WM17a unlink missing noent" 12 .noent releaseRun.mem r12
    ++ r13.checks
    ++ errorStepChecks "WM17a unlink removed alias noent" 13 .noent releaseRun.mem r13
    ++ r14.checks
    ++ errorStepChecks "WM17a unlink metadata rofs" 14 .rofs releaseRun.mem r14
  { name := "WM17a", cases := cases }

-- WM17b -----------------------------------------------------------------------------------------

def wm17bGroup : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let soloAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let soloContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "orig"], kind := .virtual origContent, attr := origAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "solo"], kind := .virtual soloContent, attr := soloAttr,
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
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "orig")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "solo")
  let linkRun := driveRequest run4.session run4.mem
    (linkRequest 5 2 3 uid gid "alias".toUTF8)
  let openRead := driveRequest linkRun.session linkRun.mem
    (openFlagsRequest 6 3 0x0 uid gid)
  let openWrite := driveRequest openRead.session openRead.mem
    (openFlagsRequest 7 3 0x1 uid gid)
  let unlinkAlias := driveRequest openWrite.session openWrite.mem
    (unlinkRequest 8 2 uid gid "alias".toUTF8)
  let unlinkOrig := driveRequest unlinkAlias.session unlinkAlias.mem
    (unlinkRequest 9 2 uid gid "orig".toUTF8)
  let readPinned := driveRequest unlinkOrig.session unlinkOrig.mem
    (readRequest 10 1 0 16 uid gid)
  let readWritable := driveRequest readPinned.session readPinned.mem
    (readRequest 11 2 0 16 uid gid)
  let writeWritable := driveRequest readWritable.session readWritable.mem
    (writeRequest 12 2 0 1 (bytesOf [9]) uid gid)
  let release1 := driveRequest writeWritable.session writeWritable.mem
    (releaseRequest 13 1 uid gid)
  let release2 := driveRequest release1.session release1.mem
    (releaseRequest 14 2 uid gid)
  let readReleased := driveRequest release2.session release2.mem
    (readRequest 15 1 0 16 uid gid)
  let linkRetired := driveRequest readReleased.session readReleased.mem
    (linkRequest 16 2 3 uid gid "relink".toUTF8)
  let mknodFresh := driveRequest linkRetired.session linkRetired.mem
    (mknodRequest 17 2 uid gid
      { mode := 0o100644, rdev := 0, umask := 0, padding := 0 } "fresh".toUTF8)
  let unlinkSolo := driveRequest mknodFresh.session mknodFresh.mem
    (unlinkRequest 18 2 uid gid "solo".toUTF8)
  let remainingAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 2,
      ctimeNsec := 0 }
  let freshAttr : Attr :=
    { ino := 5, size := 0, blocks := 0, atime := 3, mtime := 3, ctime := 3,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let freshEntryOut : EntryOut :=
    { nodeid := 5, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := freshAttr }
  let cases : List CheckCase :=
    [ checkEq "WM17b setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM17b setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM17b setup solo nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM17b setup nextNodeId 5" (5 : NodeId) run4.mem.nextNodeId
    , checkEq "WM17b setup clock 0" (0 : UInt64) run4.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks
    ++ linkRun.checks
    ++ okEntryChecks "WM17b link alias" linkRun.result (fun entry =>
        [ checkEq "WM17b link nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM17b link nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM17b link ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM17b link alias" 5
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ [ checkEq "WM17b link clock binds 1" (1 : UInt64) linkRun.mem.clock ]
    ++ openRead.checks
    ++ okOpenChecks "WM17b open read" openRead.result (fun out =>
        [ checkEq "WM17b open read fh 1" (1 : UInt64) out.fh ])
    ++ outHeaderChecks "WM17b open read" 6
        (Fuse.outHeaderSize + Fuse.openOutSize) openRead.result
    ++ [ checkEq "WM17b open read handle 1 binds virtual snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual origContent })
          (openRead.mem.handles.findHandle? 1) ]
    ++ openWrite.checks
    ++ okOpenChecks "WM17b open write" openWrite.result (fun out =>
        [ checkEq "WM17b open write fh 2" (2 : UInt64) out.fh ])
    ++ outHeaderChecks "WM17b open write" 7
        (Fuse.outHeaderSize + Fuse.openOutSize) openWrite.result
    ++ [ checkEq "WM17b open write handle 2 binds writable payload"
          (some { fh := 2, nodeId := 3, payload := .writableVirtual false })
          (openWrite.mem.handles.findHandle? 2)
       , checkEq "WM17b open write nextFh binds 3" (3 : UInt64)
           openWrite.mem.handles.nextFh
       , checkEq "WM17b open write clock stays 1" (1 : UInt64)
           openWrite.mem.clock ]
    ++ unlinkAlias.checks
    ++ okEmptyChecks "WM17b unlink alias" unlinkAlias.result
    ++ outHeaderChecks "WM17b unlink alias" 8 Fuse.outHeaderSize unlinkAlias.result
    ++ [ checkEq "WM17b unlink alias clock binds 2" (2 : UInt64)
           unlinkAlias.mem.clock
       , checkEq "WM17b unlink alias orig attr nlink 1 ctime 2"
           (some remainingAttr)
           ((Fuse.Provider.findEntry? unlinkAlias.mem.provider ["data", "orig"]).map
             (fun entry => entry.attr)) ]
    ++ unlinkOrig.checks
    ++ okEmptyChecks "WM17b unlink orig last link" unlinkOrig.result
    ++ outHeaderChecks "WM17b unlink orig last link" 9 Fuse.outHeaderSize
        unlinkOrig.result
    ++ [ checkEq "WM17b unlink last clock unchanged 2" (2 : UInt64)
           unlinkOrig.mem.clock
       , checkEq "WM17b unlink last orig entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkOrig.mem.provider ["data", "orig"])
       , checkEq "WM17b unlink last alias entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkOrig.mem.provider ["data", "alias"])
       , checkEq "WM17b unlink last orig nodeId none" (none : Option NodeId)
           (Fuse.Mem.nodeId? unlinkOrig.mem ["data", "orig"])
       , checkEq "WM17b unlink last alias nodeId none" (none : Option NodeId)
           (Fuse.Mem.nodeId? unlinkOrig.mem ["data", "alias"])
       , checkEq "WM17b unlink last nodePath 3 none" (none : Option Path)
           (Fuse.Mem.nodePath? unlinkOrig.mem 3)
       , checkEq "WM17b unlink last id 3 retired" true
           (Fuse.Mem.isRetiredNodeId unlinkOrig.mem 3)
       , checkEq "WM17b unlink last retired list binds 3" ([3] : List NodeId)
           unlinkOrig.mem.retiredNodeIds
       , checkEq "WM17b unlink last nextNodeId stays 5" (5 : NodeId)
           unlinkOrig.mem.nextNodeId
       , checkEq "WM17b unlink last handles unchanged" openWrite.mem.handles
           unlinkOrig.mem.handles ]
    ++ readPinned.checks
    ++ okDataChecks "WM17b read pinned fh 1" readPinned.result (fun bytes =>
        [ checkBytesEq "WM17b read pinned bytes" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM17b read pinned fh 1" 10 (Fuse.outHeaderSize + 3)
        readPinned.result
    ++ [ checkEq "WM17b read pinned leaves state unchanged"
          unlinkOrig.mem readPinned.mem ]
    ++ readWritable.checks
    ++ errorReplyChecks "WM17b read dangling writable fh 2" .badf
        readWritable.result
    ++ outHeaderChecks "WM17b read dangling writable fh 2" 11 Fuse.outHeaderSize
        readWritable.result
    ++ [ checkEq "WM17b read dangling writable leaves state unchanged"
          readPinned.mem readWritable.mem ]
    ++ writeWritable.checks
    ++ errorReplyChecks "WM17b write dangling writable fh 2" .badf
        writeWritable.result
    ++ outHeaderChecks "WM17b write dangling writable fh 2" 12 Fuse.outHeaderSize
        writeWritable.result
    ++ [ checkEq "WM17b write dangling writable leaves state unchanged"
          readWritable.mem writeWritable.mem ]
    ++ release1.checks
    ++ okEmptyChecks "WM17b release fh 1" release1.result
    ++ outHeaderChecks "WM17b release fh 1" 13 Fuse.outHeaderSize release1.result
    ++ [ checkEq "WM17b release fh 1 removes handle"
          (none : Option Handle) (release1.mem.handles.findHandle? 1)
       , checkEq "WM17b release fh 1 keeps handle 2"
          (some { fh := 2, nodeId := 3, payload := .writableVirtual false })
          (release1.mem.handles.findHandle? 2) ]
    ++ release2.checks
    ++ okEmptyChecks "WM17b release fh 2" release2.result
    ++ outHeaderChecks "WM17b release fh 2" 14 Fuse.outHeaderSize release2.result
    ++ [ checkEq "WM17b release fh 2 removes handle"
          (none : Option Handle) (release2.mem.handles.findHandle? 2)
       , checkEq "WM17b release fh 2 clears handles" ([] : List Handle)
           release2.mem.handles.handles
       , checkEq "WM17b release nextFh stays 3" (3 : UInt64)
           release2.mem.handles.nextFh ]
    ++ readReleased.checks
    ++ errorReplyChecks "WM17b read released fh 1" .badf readReleased.result
    ++ outHeaderChecks "WM17b read released fh 1" 15 Fuse.outHeaderSize
        readReleased.result
    ++ [ checkEq "WM17b read released leaves state unchanged"
          release2.mem readReleased.mem ]
    ++ linkRetired.checks
    ++ errorReplyChecks "WM17b link retired id noent" .noent linkRetired.result
    ++ outHeaderChecks "WM17b link retired id noent" 16 Fuse.outHeaderSize
        linkRetired.result
    ++ [ checkEq "WM17b link retired leaves state unchanged"
          readReleased.mem linkRetired.mem ]
    ++ mknodFresh.checks
    ++ okEntryChecks "WM17b mknod fresh" mknodFresh.result (fun entry =>
        [ checkEq "WM17b mknod fresh entryOut binds exact" freshEntryOut entry ])
    ++ outHeaderChecks "WM17b mknod fresh" 17
        (Fuse.outHeaderSize + Fuse.entryOutSize) mknodFresh.result
    ++ [ checkEq "WM17b mknod fresh nodeId binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? mknodFresh.mem ["data", "fresh"])
       , checkEq "WM17b mknod fresh nodePath binds fresh" (some ["data", "fresh"])
           (Fuse.Mem.nodePath? mknodFresh.mem 5)
       , checkEq "WM17b mknod fresh id 3 retired" true
           (Fuse.Mem.isRetiredNodeId mknodFresh.mem 3)
       , checkEq "WM17b mknod fresh id 5 not retired" false
           (Fuse.Mem.isRetiredNodeId mknodFresh.mem 5)
       , checkEq "WM17b mknod fresh nextNodeId binds 6" (6 : NodeId)
           mknodFresh.mem.nextNodeId
       , checkEq "WM17b mknod fresh clock binds 3" (3 : UInt64)
           mknodFresh.mem.clock ]
    ++ unlinkSolo.checks
    ++ okEmptyChecks "WM17b unlink ungrouped solo" unlinkSolo.result
    ++ outHeaderChecks "WM17b unlink ungrouped solo" 18 Fuse.outHeaderSize
        unlinkSolo.result
    ++ [ checkEq "WM17b unlink solo entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkSolo.mem.provider ["data", "solo"])
       , checkEq "WM17b unlink solo nodeId retained" (some (4 : NodeId))
           (Fuse.Mem.nodeId? unlinkSolo.mem ["data", "solo"])
       , checkEq "WM17b unlink solo nodePath retained" (some ["data", "solo"])
           (Fuse.Mem.nodePath? unlinkSolo.mem 4)
       , checkEq "WM17b unlink solo id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId unlinkSolo.mem 4)
       , checkEq "WM17b unlink solo clock stays 3" (3 : UInt64)
           unlinkSolo.mem.clock
       , checkEq "WM17b unlink solo nextNodeId stays 6" (6 : NodeId)
           unlinkSolo.mem.nextNodeId ]
  { name := "WM17b", cases := cases }

-- WM18 ------------------------------------------------------------------------------------------

def wm18Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let origAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let origContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state : Fuse.Mem.State :=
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
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "orig")
  let linkRun := driveRequest run3.session run3.mem
    (linkRequest 4 2 3 uid gid "alias".toUTF8)
  let renameRun := driveRequest linkRun.session linkRun.mem
    (renameRequest 5 2 2 uid gid "orig".toUTF8 "moved".toUTF8)
  let lookupOrigRun := driveRequest renameRun.session renameRun.mem
    (lookupRequest 6 2 uid gid "orig")
  let lookupMovedRun := driveRequest lookupOrigRun.session lookupOrigRun.mem
    (lookupRequest 7 2 uid gid "moved")
  let lookupAliasRun := driveRequest lookupMovedRun.session lookupMovedRun.mem
    (lookupRequest 8 2 uid gid "alias")
  let rename2MoveRun := driveRequest lookupAliasRun.session lookupAliasRun.mem
    (rename2Request 9 2 2 uid gid 0 "alias".toUTF8 "moved2".toUTF8)
  let rename2NoreplaceRun := driveRequest rename2MoveRun.session rename2MoveRun.mem
    (rename2Request 10 2 2 uid gid renameNoreplace "moved".toUTF8 "moved2".toUTF8)
  let rename2UnknownRun := driveRequest rename2NoreplaceRun.session
    rename2NoreplaceRun.mem
    (rename2Request 11 2 2 uid gid 0x8 "moved".toUTF8 "moved2".toUTF8)
  let openRun := driveRequest rename2UnknownRun.session rename2UnknownRun.mem
    (openFlagsRequest 12 3 0x0 uid gid)
  let readRun := driveRequest openRun.session openRun.mem
    (readRequest 13 1 0 16 uid gid)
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
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State) :
      List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds shared content"
          (NodeKind.virtual origContent) entry.kind
      , checkEq s!"{label} attr binds group nlink and ctime" linkedAttr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let errorStepChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" prior run.mem ]
  let cases : List CheckCase :=
    [ checkEq "WM18 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM18 setup orig nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM18 setup nextNodeId 4" (4 : NodeId) run3.mem.nextNodeId
    , checkEq "WM18 setup clock 0" (0 : UInt64) run3.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks
    ++ linkRun.checks
    ++ okEntryChecks "WM18 link alias" linkRun.result (fun entry =>
        [ checkEq "WM18 link nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM18 link nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM18 link ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM18 link alias" 4
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkRun.result
    ++ renameRun.checks
    ++ okEmptyChecks "WM18 rename orig to moved" renameRun.result
    ++ outHeaderChecks "WM18 rename orig to moved" 5 Fuse.outHeaderSize
        renameRun.result
    ++ [ checkEq "WM18 rename clock unchanged 1" (1 : UInt64) renameRun.mem.clock
       , checkEq "WM18 rename nextNodeId stays 4" (4 : NodeId)
           renameRun.mem.nextNodeId
       , checkEq "WM18 rename orig entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? renameRun.mem.provider ["data", "orig"])
       , checkEq "WM18 rename nodeId moved binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? renameRun.mem ["data", "moved"])
       , checkEq "WM18 rename nodeId alias binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? renameRun.mem ["data", "alias"])
       , checkEq "WM18 rename nodeId orig absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? renameRun.mem ["data", "orig"])
       , checkEq "WM18 rename nodePath 3 binds moved" (some ["data", "moved"])
           (Fuse.Mem.nodePath? renameRun.mem 3)
       , checkEq "WM18 rename id 3 not retired" false
           (Fuse.Mem.isRetiredNodeId renameRun.mem 3) ]
    ++ storedChecks "WM18 rename moved stored" ["data", "moved"] renameRun.mem
    ++ storedChecks "WM18 rename alias stored" ["data", "alias"] renameRun.mem
    ++ lookupOrigRun.checks
    ++ errorReplyChecks "WM18 lookup orig after move" .noent lookupOrigRun.result
    ++ outHeaderChecks "WM18 lookup orig after move" 6 Fuse.outHeaderSize
        lookupOrigRun.result
    ++ [ checkEq "WM18 lookup orig leaves state unchanged"
          renameRun.mem lookupOrigRun.mem ]
    ++ lookupMovedRun.checks
    ++ okEntryChecks "WM18 lookup moved" lookupMovedRun.result (fun entry =>
        [ checkEq "WM18 lookup moved entryOut binds exact" linkedEntryOut entry ])
    ++ outHeaderChecks "WM18 lookup moved" 7
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupMovedRun.result
    ++ [ checkEq "WM18 lookup moved leaves state unchanged"
          lookupOrigRun.mem lookupMovedRun.mem ]
    ++ lookupAliasRun.checks
    ++ okEntryChecks "WM18 lookup alias" lookupAliasRun.result (fun entry =>
        [ checkEq "WM18 lookup alias entryOut binds exact" linkedEntryOut entry ])
    ++ outHeaderChecks "WM18 lookup alias" 8
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupAliasRun.result
    ++ [ checkEq "WM18 lookup alias leaves state unchanged"
          lookupMovedRun.mem lookupAliasRun.mem ]
    ++ rename2MoveRun.checks
    ++ okEmptyChecks "WM18 rename2 alias to moved2" rename2MoveRun.result
    ++ outHeaderChecks "WM18 rename2 alias to moved2" 9 Fuse.outHeaderSize
        rename2MoveRun.result
    ++ [ checkEq "WM18 rename2 move clock unchanged 1" (1 : UInt64)
           rename2MoveRun.mem.clock
       , checkEq "WM18 rename2 move nextNodeId stays 4" (4 : NodeId)
           rename2MoveRun.mem.nextNodeId
       , checkEq "WM18 rename2 move alias absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? rename2MoveRun.mem ["data", "alias"])
       , checkEq "WM18 rename2 move moved binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? rename2MoveRun.mem ["data", "moved"])
       , checkEq "WM18 rename2 move moved2 binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? rename2MoveRun.mem ["data", "moved2"])
       , checkEq "WM18 rename2 move nodePath binds moved" (some ["data", "moved"])
           (Fuse.Mem.nodePath? rename2MoveRun.mem 3) ]
    ++ storedChecks "WM18 rename2 moved stored" ["data", "moved"] rename2MoveRun.mem
    ++ storedChecks "WM18 rename2 moved2 stored" ["data", "moved2"] rename2MoveRun.mem
    ++ rename2NoreplaceRun.checks
    ++ errorStepChecks "WM18 rename2 noreplace exist" 10 .exist
        rename2MoveRun.mem rename2NoreplaceRun
    ++ rename2UnknownRun.checks
    ++ errorStepChecks "WM18 rename2 unknown flag notsupp" 11 .notsupp
        rename2NoreplaceRun.mem rename2UnknownRun
    ++ openRun.checks
    ++ okOpenChecks "WM18 open moved node 3" openRun.result (fun out =>
        [ checkEq "WM18 open fh 1" (1 : UInt64) out.fh
        , checkEq "WM18 open openFlags zero" (0 : UInt32) out.openFlags
        , checkEq "WM18 open backingId zero" (0 : Int32) out.backingId ])
    ++ outHeaderChecks "WM18 open moved node 3" 12
        (Fuse.outHeaderSize + Fuse.openOutSize) openRun.result
    ++ [ checkEq "WM18 open handle 1 binds pinned content"
          (some { fh := 1, nodeId := 3, payload := .virtual origContent })
          (openRun.mem.handles.findHandle? 1)
       , checkEq "WM18 open clock stays 1" (1 : UInt64) openRun.mem.clock ]
    ++ readRun.checks
    ++ okDataChecks "WM18 read node 3 after moves" readRun.result (fun bytes =>
        [ checkBytesEq "WM18 read bytes after moves" (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM18 read node 3 after moves" 13 (Fuse.outHeaderSize + 3)
        readRun.result
    ++ [ checkEq "WM18 read leaves state unchanged" openRun.mem readRun.mem ]
  { name := "WM18", cases := cases }

-- WM19 ------------------------------------------------------------------------------------------

def wm19Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let t1Attr : NodeAttr :=
    { ino := 30, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let u1Attr : NodeAttr :=
    { ino := 40, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let sAttr : NodeAttr :=
    { ino := 50, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0, atime := 3, atimeNsec := 0, ctime := 4,
      ctimeNsec := 0 }
  let vAttr : NodeAttr :=
    { ino := 60, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 21, mtimeNsec := 0, atime := 5, atimeNsec := 0, ctime := 6,
      ctimeNsec := 0 }
  let tContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let uContent : VirtualContent := { version := 1, data := bytesOf [4, 6] }
  let sContent : VirtualContent := { version := 1, data := bytesOf [7, 8] }
  let vContent : VirtualContent := { version := 1, data := bytesOf [5] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "t1"], kind := .virtual tContent, attr := t1Attr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "u1"], kind := .virtual uContent, attr := u1Attr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "s"], kind := .virtual sContent, attr := sAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s4
      { path := ["data", "v"], kind := .virtual vContent, attr := vAttr,
        openPolicy := .mode, writable := true }
  let linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "t1")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "u1")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "s")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "v")
  let linkT := driveRequest run6.session run6.mem
    (linkRequest 7 2 3 uid gid "t2".toUTF8)
  let linkU := driveRequest linkT.session linkT.mem
    (linkRequest 8 2 4 uid gid "u2".toUTF8)
  let renameS := driveRequest linkU.session linkU.mem
    (renameRequest 9 2 2 uid gid "s".toUTF8 "t1".toUTF8)
  let lookupT1 := driveRequest renameS.session renameS.mem
    (lookupRequest 10 2 uid gid "t1")
  let lookupT2 := driveRequest lookupT1.session lookupT1.mem
    (lookupRequest 11 2 uid gid "t2")
  let renameV := driveRequest lookupT2.session lookupT2.mem
    (rename2Request 12 2 2 uid gid 0 "v".toUTF8 "u1".toUTF8)
  let lookupU1 := driveRequest renameV.session renameV.mem
    (lookupRequest 13 2 uid gid "u1")
  let lookupU2 := driveRequest lookupU1.session lookupU1.mem
    (lookupRequest 14 2 uid gid "u2")
  let tLinkedAttr : NodeAttr :=
    { t1Attr with nlink := 2, atime := 0, atimeNsec := 0, ctime := 1, ctimeNsec := 0 }
  let uLinkedAttr : NodeAttr :=
    { u1Attr with nlink := 2, atime := 0, atimeNsec := 0, ctime := 2, ctimeNsec := 0 }
  let tSurvivingAttr : NodeAttr :=
    { ino := 30, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
      ctimeNsec := 0 }
  let uSurvivingAttr : NodeAttr :=
    { ino := 40, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 4,
      ctimeNsec := 0 }
  let t1WireAttr : Attr :=
    { ino := 5, size := 2, blocks := 0, atime := 3, mtime := 20, ctime := 4,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let t2WireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 3,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let u1WireAttr : Attr :=
    { ino := 6, size := 1, blocks := 0, atime := 5, mtime := 21, ctime := 6,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let u2WireAttr : Attr :=
    { ino := 4, size := 2, blocks := 0, atime := 0, mtime := 11, ctime := 4,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let entryOutFor (nodeid : UInt64) (attr : Attr) : EntryOut :=
    { nodeid := nodeid, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := attr }
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State)
      (content : VirtualContent) (attr : NodeAttr) : List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds content" (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} attr binds expected" attr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "WM19 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM19 setup t1 nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM19 setup u1 nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM19 setup s nodeid 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "WM19 setup v nodeid 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "WM19 setup nextNodeId 7" (7 : NodeId) run6.mem.nextNodeId
    , checkEq "WM19 setup clock 0" (0 : UInt64) run6.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks
    ++ linkT.checks
    ++ okEntryChecks "WM19 link t2" linkT.result (fun entry =>
        [ checkEq "WM19 link t2 nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM19 link t2 nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM19 link t2 ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM19 link t2" 7
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkT.result
    ++ [ checkEq "WM19 link t2 clock binds 1" (1 : UInt64) linkT.mem.clock ]
    ++ linkU.checks
    ++ okEntryChecks "WM19 link u2" linkU.result (fun entry =>
        [ checkEq "WM19 link u2 nodeid binds 4" (4 : UInt64) entry.nodeid
        , checkEq "WM19 link u2 nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM19 link u2 ctime binds 2" (2 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM19 link u2" 8
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkU.result
    ++ [ checkEq "WM19 link u2 clock binds 2" (2 : UInt64) linkU.mem.clock
       , checkEq "WM19 link u2 nextNodeId stays 7" (7 : NodeId)
           linkU.mem.nextNodeId ]
    ++ storedChecks "WM19 setup t1 stored" ["data", "t1"] linkU.mem tContent
        tLinkedAttr
    ++ storedChecks "WM19 setup u1 stored" ["data", "u1"] linkU.mem uContent
        uLinkedAttr
    ++ renameS.checks
    ++ okEmptyChecks "WM19 rename s over t1" renameS.result
    ++ outHeaderChecks "WM19 rename s over t1" 9 Fuse.outHeaderSize renameS.result
    ++ [ checkEq "WM19 rename S clock binds 3" (3 : UInt64) renameS.mem.clock
       , checkEq "WM19 rename S nextNodeId stays 7" (7 : NodeId)
           renameS.mem.nextNodeId
       , checkEq "WM19 rename S nodeId t1 binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? renameS.mem ["data", "t1"])
       , checkEq "WM19 rename S nodeId t2 binds 3" (some (3 : NodeId))
           (Fuse.Mem.nodeId? renameS.mem ["data", "t2"])
       , checkEq "WM19 rename S nodePath 3 binds t2" (some ["data", "t2"])
           (Fuse.Mem.nodePath? renameS.mem 3)
       , checkEq "WM19 rename S nodePath 5 binds t1" (some ["data", "t1"])
           (Fuse.Mem.nodePath? renameS.mem 5)
       , checkEq "WM19 rename S nodeId s absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? renameS.mem ["data", "s"])
       , checkEq "WM19 rename S id 3 not retired" false
           (Fuse.Mem.isRetiredNodeId renameS.mem 3)
       , checkEq "WM19 rename S id 5 not retired" false
           (Fuse.Mem.isRetiredNodeId renameS.mem 5) ]
    ++ storedChecks "WM19 rename S t1 source stored" ["data", "t1"] renameS.mem
        sContent sAttr
    ++ storedChecks "WM19 rename S t2 surviving stored" ["data", "t2"] renameS.mem
        tContent tSurvivingAttr
    ++ lookupT1.checks
    ++ okEntryChecks "WM19 lookup t1" lookupT1.result (fun entry =>
        [ checkEq "WM19 lookup t1 entryOut binds exact"
            (entryOutFor 5 t1WireAttr) entry ])
    ++ outHeaderChecks "WM19 lookup t1" 10
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupT1.result
    ++ [ checkEq "WM19 lookup t1 leaves state unchanged"
          renameS.mem lookupT1.mem ]
    ++ lookupT2.checks
    ++ okEntryChecks "WM19 lookup t2" lookupT2.result (fun entry =>
        [ checkEq "WM19 lookup t2 entryOut binds exact"
            (entryOutFor 3 t2WireAttr) entry ])
    ++ outHeaderChecks "WM19 lookup t2" 11
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupT2.result
    ++ [ checkEq "WM19 lookup t2 leaves state unchanged"
          lookupT1.mem lookupT2.mem ]
    ++ renameV.checks
    ++ okEmptyChecks "WM19 rename2 v over u1" renameV.result
    ++ outHeaderChecks "WM19 rename2 v over u1" 12 Fuse.outHeaderSize
        renameV.result
    ++ [ checkEq "WM19 rename U clock binds 4" (4 : UInt64) renameV.mem.clock
       , checkEq "WM19 rename U nextNodeId stays 7" (7 : NodeId)
           renameV.mem.nextNodeId
       , checkEq "WM19 rename U nodeId u1 binds 6" (some (6 : NodeId))
           (Fuse.Mem.nodeId? renameV.mem ["data", "u1"])
       , checkEq "WM19 rename U nodeId u2 binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? renameV.mem ["data", "u2"])
       , checkEq "WM19 rename U nodePath 4 binds u2" (some ["data", "u2"])
           (Fuse.Mem.nodePath? renameV.mem 4)
       , checkEq "WM19 rename U nodePath 6 binds u1" (some ["data", "u1"])
           (Fuse.Mem.nodePath? renameV.mem 6)
       , checkEq "WM19 rename U nodeId v absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? renameV.mem ["data", "v"])
       , checkEq "WM19 rename U id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId renameV.mem 4)
       , checkEq "WM19 rename U id 6 not retired" false
           (Fuse.Mem.isRetiredNodeId renameV.mem 6) ]
    ++ storedChecks "WM19 rename U u1 source stored" ["data", "u1"] renameV.mem
        vContent vAttr
    ++ storedChecks "WM19 rename U u2 surviving stored" ["data", "u2"] renameV.mem
        uContent uSurvivingAttr
    ++ lookupU1.checks
    ++ okEntryChecks "WM19 lookup u1" lookupU1.result (fun entry =>
        [ checkEq "WM19 lookup u1 entryOut binds exact"
            (entryOutFor 6 u1WireAttr) entry ])
    ++ outHeaderChecks "WM19 lookup u1" 13
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupU1.result
    ++ [ checkEq "WM19 lookup u1 leaves state unchanged"
          renameV.mem lookupU1.mem ]
    ++ lookupU2.checks
    ++ okEntryChecks "WM19 lookup u2" lookupU2.result (fun entry =>
        [ checkEq "WM19 lookup u2 entryOut binds exact"
            (entryOutFor 4 u2WireAttr) entry ])
    ++ outHeaderChecks "WM19 lookup u2" 14
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupU2.result
    ++ [ checkEq "WM19 lookup u2 leaves state unchanged"
          lookupU1.mem lookupU2.mem ]
  { name := "WM19", cases := cases }

-- WM20 ------------------------------------------------------------------------------------------

def wm20Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let w1Attr : NodeAttr :=
    { ino := 30, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let zAttr : NodeAttr :=
    { ino := 50, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0, atime := 3, atimeNsec := 0, ctime := 4,
      ctimeNsec := 0 }
  let p1Attr : NodeAttr :=
    { ino := 40, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let wContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let zContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let pContent : VirtualContent := { version := 1, data := bytesOf [4, 5] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "w1"], kind := .virtual wContent, attr := w1Attr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "z"], kind := .virtual zContent, attr := zAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s3
      { path := ["data", "p1"], kind := .virtual pContent, attr := p1Attr,
        openPolicy := .mode, writable := true }
  let linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid uid gid,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "w1")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "z")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "p1")
  let linkW := driveRequest run5.session run5.mem
    (linkRequest 6 2 3 uid gid "w2".toUTF8)
  let linkP := driveRequest linkW.session linkW.mem
    (linkRequest 7 2 5 uid gid "p2".toUTF8)
  let unlinkW2 := driveRequest linkP.session linkP.mem
    (unlinkRequest 8 2 uid gid "w2".toUTF8)
  let renameZ := driveRequest unlinkW2.session unlinkW2.mem
    (renameRequest 9 2 2 uid gid "z".toUTF8 "w1".toUTF8)
  let renameP := driveRequest renameZ.session renameZ.mem
    (renameRequest 10 2 2 uid gid "p1".toUTF8 "p2".toUTF8)
  let lookupZ := driveRequest renameP.session renameP.mem
    (lookupRequest 11 2 uid gid "z")
  let lookupP2 := driveRequest lookupZ.session lookupZ.mem
    (lookupRequest 12 2 uid gid "p2")
  let lookupP1 := driveRequest lookupP2.session lookupP2.mem
    (lookupRequest 13 2 uid gid "p1")
  let wSurvivingAttr : NodeAttr :=
    { ino := 30, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 3,
      ctimeNsec := 0 }
  let pSurvivingAttr : NodeAttr :=
    { ino := 40, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 4,
      ctimeNsec := 0 }
  let p2WireAttr : Attr :=
    { ino := 5, size := 2, blocks := 0, atime := 0, mtime := 12, ctime := 4,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let p2EntryOut : EntryOut :=
    { nodeid := 5, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := p2WireAttr }
  let storedChecks (label : String) (path : Path) (st : Fuse.Mem.State)
      (content : VirtualContent) (attr : NodeAttr) : List CheckCase :=
    match Fuse.Provider.findEntry? st.provider path with
    | some entry =>
      [ checkEq s!"{label} path binds stored path" path entry.path
      , checkEq s!"{label} kind binds content" (NodeKind.virtual content) entry.kind
      , checkEq s!"{label} attr binds expected" attr entry.attr
      , checkEq s!"{label} openPolicy binds mode" OpenPolicy.mode entry.openPolicy
      , checkEq s!"{label} contentVersion binds 0" (0 : UInt64) entry.contentVersion
      , checkEq s!"{label} writable binds true" true entry.writable ]
    | none =>
      [ failCase s!"{label} entry" "expected stored entry, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "WM20 setup data nodeid 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM20 setup w1 nodeid 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM20 setup z nodeid 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM20 setup p1 nodeid 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "WM20 setup nextNodeId 6" (6 : NodeId) run5.mem.nextNodeId
    , checkEq "WM20 setup clock 0" (0 : UInt64) run5.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ linkW.checks
    ++ okEntryChecks "WM20 link w2" linkW.result (fun entry =>
        [ checkEq "WM20 link w2 nodeid binds 3" (3 : UInt64) entry.nodeid
        , checkEq "WM20 link w2 nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM20 link w2 ctime binds 1" (1 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM20 link w2" 6
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkW.result
    ++ [ checkEq "WM20 link w2 clock binds 1" (1 : UInt64) linkW.mem.clock ]
    ++ linkP.checks
    ++ okEntryChecks "WM20 link p2" linkP.result (fun entry =>
        [ checkEq "WM20 link p2 nodeid binds 5" (5 : UInt64) entry.nodeid
        , checkEq "WM20 link p2 nlink binds 2" (2 : UInt32) entry.attr.nlink
        , checkEq "WM20 link p2 ctime binds 2" (2 : UInt64) entry.attr.ctime ])
    ++ outHeaderChecks "WM20 link p2" 7
        (Fuse.outHeaderSize + Fuse.entryOutSize) linkP.result
    ++ [ checkEq "WM20 link p2 clock binds 2" (2 : UInt64) linkP.mem.clock
       , checkEq "WM20 link p2 nextNodeId stays 6" (6 : NodeId)
           linkP.mem.nextNodeId ]
    ++ unlinkW2.checks
    ++ okEmptyChecks "WM20 unlink w2" unlinkW2.result
    ++ outHeaderChecks "WM20 unlink w2" 8 Fuse.outHeaderSize unlinkW2.result
    ++ [ checkEq "WM20 unlink w2 clock binds 3" (3 : UInt64) unlinkW2.mem.clock
       , checkEq "WM20 unlink w2 w1 stored attr binds nlink 1 ctime 3"
           (some wSurvivingAttr)
           ((Fuse.Provider.findEntry? unlinkW2.mem.provider ["data", "w1"]).map
             (fun entry => entry.attr))
       , checkEq "WM20 unlink w2 removes w2 entry" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkW2.mem.provider ["data", "w2"])
       , checkEq "WM20 unlink w2 nodeId w2 absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? unlinkW2.mem ["data", "w2"]) ]
    ++ storedChecks "WM20 unlink w2 w1 stored" ["data", "w1"] unlinkW2.mem
        wContent wSurvivingAttr
    ++ renameZ.checks
    ++ okEmptyChecks "WM20 rename z over last-link w1" renameZ.result
    ++ outHeaderChecks "WM20 rename z over last-link w1" 9 Fuse.outHeaderSize
        renameZ.result
    ++ [ checkEq "WM20 rename C clock stays 3" (3 : UInt64) renameZ.mem.clock
       , checkEq "WM20 rename C nextNodeId stays 6" (6 : NodeId)
           renameZ.mem.nextNodeId
       , checkEq "WM20 rename C nodePath 3 none" (none : Option Path)
           (Fuse.Mem.nodePath? renameZ.mem 3)
       , checkEq "WM20 rename C id 3 retired" true
           (Fuse.Mem.isRetiredNodeId renameZ.mem 3)
       , checkEq "WM20 rename C nodeId w1 binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? renameZ.mem ["data", "w1"])
       , checkEq "WM20 rename C nodeId z absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? renameZ.mem ["data", "z"])
       , checkEq "WM20 rename C id 4 not retired" false
           (Fuse.Mem.isRetiredNodeId renameZ.mem 4) ]
    ++ storedChecks "WM20 rename C w1 source stored" ["data", "w1"] renameZ.mem
        zContent zAttr
    ++ renameP.checks
    ++ okEmptyChecks "WM20 rename p1 over same-group p2" renameP.result
    ++ outHeaderChecks "WM20 rename p1 over same-group p2" 10 Fuse.outHeaderSize
        renameP.result
    ++ [ checkEq "WM20 rename D clock binds 4" (4 : UInt64) renameP.mem.clock
       , checkEq "WM20 rename D nextNodeId stays 6" (6 : NodeId)
           renameP.mem.nextNodeId
       , checkEq "WM20 rename D nodeId p2 binds 5" (some (5 : NodeId))
           (Fuse.Mem.nodeId? renameP.mem ["data", "p2"])
       , checkEq "WM20 rename D nodeId p1 absent" (none : Option NodeId)
           (Fuse.Mem.nodeId? renameP.mem ["data", "p1"])
       , checkEq "WM20 rename D nodePath 5 binds p2" (some ["data", "p2"])
           (Fuse.Mem.nodePath? renameP.mem 5)
       , checkEq "WM20 rename D id 5 not retired" false
           (Fuse.Mem.isRetiredNodeId renameP.mem 5)
       , checkEq "WM20 rename D id 3 still retired" true
           (Fuse.Mem.isRetiredNodeId renameP.mem 3) ]
    ++ storedChecks "WM20 rename D p2 stored" ["data", "p2"] renameP.mem
        pContent pSurvivingAttr
    ++ lookupZ.checks
    ++ errorReplyChecks "WM20 lookup z after retirement" .noent lookupZ.result
    ++ outHeaderChecks "WM20 lookup z after retirement" 11 Fuse.outHeaderSize
        lookupZ.result
    ++ [ checkEq "WM20 lookup z leaves state unchanged" renameP.mem lookupZ.mem ]
    ++ lookupP2.checks
    ++ okEntryChecks "WM20 lookup p2" lookupP2.result (fun entry =>
        [ checkEq "WM20 lookup p2 entryOut binds exact" p2EntryOut entry ])
    ++ outHeaderChecks "WM20 lookup p2" 12
        (Fuse.outHeaderSize + Fuse.entryOutSize) lookupP2.result
    ++ [ checkEq "WM20 lookup p2 leaves state unchanged" lookupZ.mem lookupP2.mem ]
    ++ lookupP1.checks
    ++ errorReplyChecks "WM20 lookup p1 after move" .noent lookupP1.result
    ++ outHeaderChecks "WM20 lookup p1 after move" 13 Fuse.outHeaderSize
        lookupP1.result
    ++ [ checkEq "WM20 lookup p1 leaves state unchanged"
          lookupP2.mem lookupP1.mem ]
  { name := "WM20", cases := cases }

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

def concatNulTerminated (names : List ByteArray) : ByteArray :=
  names.foldl (fun acc name =>
    (acc.append name).append (ByteArray.mk #[(0 : UInt8)])) (ByteArray.mk #[])

def splitNulBytes (bytes : ByteArray) : List (List UInt8) :=
  let rec go (current : List UInt8) (rest : List UInt8) (acc : List (List UInt8)) :
      List (List UInt8) :=
    match rest with
    | [] => if current.isEmpty then acc else acc ++ [current]
    | b :: bs =>
      if b == (0 : UInt8) then go [] bs (acc ++ [current])
      else go (current ++ [b]) bs acc
  go [] bytes.toList []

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

-- WM21 ------------------------------------------------------------------------------------------

def wm21Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let nul : ByteArray := ByteArray.mk #[(0 : UInt8)]
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let groupAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let groupContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let removedAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "group"], kind := .virtual groupContent, attr := groupAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s4 scopeA ["data"] metaRec
  let linkRequest (unique nodeid oldnodeid : UInt64) (cu cg : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid cu cg,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let setRequest (unique nodeid : UInt64) (cu cg : UInt32) (flags : UInt32)
      (name value : ByteArray) : Request :=
    xattrSetRequest unique nodeid cu cg
      { size := UInt32.ofNat value.size, flags := flags, setxattrFlags := 0,
        padding := 0 } name value
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "group")
  let run5 := driveRequest run4.session run4.mem
    (linkRequest 5 2 4 uid gid "alias".toUTF8)
  let run6 := driveRequest run5.session run5.mem
    (lookupRequest 6 2 uid gid ".metadata.json")
  let run7 := driveRequest run6.session run6.mem
    (lookupRequest 7 2 uid gid "removed")
  let run8 := driveRequest run7.session run7.mem
    (unlinkRequest 8 2 uid gid "removed".toUTF8)
  let run20 := driveRequest run8.session run8.mem
    (setRequest 20 3 uid gid 0 "user.a".toUTF8 (bytesOf [1, 0, 2]))
  let run21 := driveRequest run20.session run20.mem
    (xattrGetRequest 21 3 uid gid 0 "user.a".toUTF8)
  let run22 := driveRequest run21.session run21.mem
    (xattrGetRequest 22 3 uid gid 3 "user.a".toUTF8)
  let run23 := driveRequest run22.session run22.mem
    (xattrListRequest 23 3 uid gid 0)
  let run24 := driveRequest run23.session run23.mem
    (xattrListRequest 24 3 uid gid 7)
  let run25 := driveRequest run24.session run24.mem
    (setRequest 25 3 uid gid 0 "user.a".toUTF8 emptyBytes)
  let run26 := driveRequest run25.session run25.mem
    (xattrGetRequest 26 3 uid gid 0 "user.a".toUTF8)
  let run27 := driveRequest run26.session run26.mem
    (xattrGetRequest 27 3 uid gid 8 "user.a".toUTF8)
  let run28 := driveRequest run27.session run27.mem
    (xattrListRequest 28 3 uid gid 0)
  let run29 := driveRequest run28.session run28.mem
    (setRequest 29 3 uid gid 0 "user.a".toUTF8 emptyBytes)
  let run30 := driveRequest run29.session run29.mem
    (setRequest 30 3 uid gid 1 "user.b".toUTF8 (bytesOf [9]))
  let run31 := driveRequest run30.session run30.mem
    (xattrGetRequest 31 3 uid gid 1 "user.b".toUTF8)
  let run32 := driveRequest run31.session run31.mem
    (setRequest 32 3 uid gid 1 "user.b".toUTF8 (bytesOf [9]))
  let run33 := driveRequest run32.session run32.mem
    (setRequest 33 3 uid gid 2 "user.b".toUTF8 (bytesOf [8, 7]))
  let run34 := driveRequest run33.session run33.mem
    (setRequest 34 3 uid gid 2 "user.c".toUTF8 (bytesOf [1]))
  let run35 := driveRequest run34.session run34.mem
    (setRequest 35 3 uid gid 3 "user.d".toUTF8 (bytesOf [1]))
  let run36 := driveRequest run35.session run35.mem
    (setRequest 36 3 uid gid 4 "user.d".toUTF8 (bytesOf [1]))
  let run37 := driveRequest run36.session run36.mem
    (xattrSetRequest 37 3 uid gid
      { size := 1, flags := 0, setxattrFlags := 1, padding := 0 }
      "user.e".toUTF8 (bytesOf [1]))
  let run38 := driveRequest run37.session run37.mem
    (xattrSetRequest 38 3 uid gid
      { size := 1, flags := 0, setxattrFlags := 2, padding := 0 }
      "user.e".toUTF8 (bytesOf [1]))
  let (mem39, res39) := Fuse.Mem.handleRequest run38.mem
    (xattrSetRequest 39 3 uid gid
      { size := 5, flags := 0, setxattrFlags := 0, padding := 0 }
      "user.size".toUTF8 (bytesOf [1, 2]))
  let (mem40, res40) := Fuse.Mem.handleRequest mem39
    (xattrSetRequest 40 3 uid gid
      { size := 0, flags := 0, setxattrFlags := 0, padding := 0 }
      emptyBytes emptyBytes)
  let (mem41, res41) := Fuse.Mem.handleRequest mem40
    (xattrSetRequest 41 3 uid gid
      { size := 1, flags := 0, setxattrFlags := 0, padding := 0 }
      (bytesOf [117, 0, 97]) (bytesOf [1]))
  let p256 : ByteArray := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 112))
  let q255 : ByteArray := ByteArray.mk (Array.replicate 255 (UInt8.ofNat 113))
  let ffName : ByteArray := bytesOf [255]
  let run42 := driveRequest run38.session mem41
    (setRequest 42 3 uid gid 0 p256 (bytesOf [1]))
  let run43 := driveRequest run42.session run42.mem
    (setRequest 43 3 uid gid 0 q255 (bytesOf [2]))
  let run44 := driveRequest run43.session run43.mem
    (setRequest 44 3 uid gid 0 ffName (bytesOf [3]))
  let run45 := driveRequest run44.session run44.mem
    (xattrGetRequest 45 3 uid gid 2 "user.b".toUTF8)
  let run46 := driveRequest run45.session run45.mem
    (xattrListRequest 46 3 uid gid 0)
  let run47 := driveRequest run46.session run46.mem
    (xattrListRequest 47 3 uid gid 272)
  let run48 := driveRequest run47.session run47.mem
    (setRequest 48 4 uid gid 0 "user.g".toUTF8 (bytesOf [5]))
  let run49 := driveRequest run48.session run48.mem
    (xattrGetRequest 49 4 uid gid 1 "user.g".toUTF8)
  let run50 := driveRequest run49.session run49.mem
    (lookupRequest 50 2 uid gid "alias")
  let run51 := driveRequest run50.session run50.mem
    (xattrListRequest 51 4 uid gid 0)
  let run52 := driveRequest run51.session run51.mem
    (xattrListRequest 52 4 uid gid 7)
  let run53 := driveRequest run52.session run52.mem
    (setRequest 53 4 uid gid 0 "user.g".toUTF8 (bytesOf [6]))
  let run54 := driveRequest run53.session run53.mem
    (xattrGetRequest 54 4 uid gid 1 "user.g".toUTF8)
  let run55 := driveRequest run54.session run54.mem
    (xattrListRequest 55 4 uid gid 0)
  let run56 := driveRequest run55.session run55.mem
    (setRequest 56 5 uid gid 0 "user.m".toUTF8 (bytesOf [1]))
  let run57 := driveRequest run56.session run56.mem
    (setRequest 57 999 uid gid 0 "user.m".toUTF8 (bytesOf [1]))
  let run58 := driveRequest run57.session run57.mem
    (setRequest 58 6 uid gid 0 "user.m".toUTF8 (bytesOf [1]))
  let expectedListPayload : ByteArray :=
    concatNulTerminated [q255, "user.a".toUTF8, "user.b".toUTF8, ffName]
  let expectedSortedNames : List ByteArray :=
    [q255, "user.a".toUTF8, "user.b".toUTF8, ffName]
  let groupLinkedAttr (ct : UInt64) : NodeAttr :=
    { groupAttr with nlink := 2, ctime := ct, ctimeNsec := 0 }
  let groupLinkedChecks (label : String) (st : Fuse.Mem.State) (ct : UInt64) :
      List CheckCase :=
    xattrStoredChecks s!"{label} group" st ["data", "group"]
      (NodeKind.virtual groupContent) (groupLinkedAttr ct) OpenPolicy.mode true
    ++ xattrStoredChecks s!"{label} alias" st ["data", "alias"]
      (NodeKind.virtual groupContent) (groupLinkedAttr ct) OpenPolicy.mode true
  let linkedEntryAttr : Attr :=
    { ino := 4, size := 1, blocks := 0, atime := 0, mtime := 11, ctime := 9,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let linkedEntryOut : EntryOut :=
    { nodeid := 4, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := linkedEntryAttr }
  let cases : List CheckCase :=
    [ checkEq "WM21 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM21 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "WM21 setup group nodeid binds 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "WM21 setup metadata nodeid binds 5" (5 : UInt64)
        (entryNodeIdOf run6.result)
    , checkEq "WM21 setup removed nodeid binds 6" (6 : UInt64)
        (entryNodeIdOf run7.result)
    , checkEq "WM21 setup removed binding retained" (some (6 : NodeId))
        (Fuse.Mem.nodeId? run8.mem ["data", "removed"])
    , checkEq "WM21 setup nextNodeId binds 7" (7 : NodeId) run8.mem.nextNodeId ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks
    ++ run5.checks ++ run6.checks ++ run7.checks ++ run8.checks
    ++ run20.checks
    ++ okEmptyChecks "WM21 step 1 setxattr user.a" run20.result
    ++ outHeaderChecks "WM21 step 1 setxattr user.a" 20 Fuse.outHeaderSize run20.result
    ++ [ checkEq "WM21 step 1 clock binds 2" (2 : UInt64) run20.mem.clock
       , checkEq "WM21 step 1 nodes unchanged" run8.mem.nodes run20.mem.nodes
       , checkEq "WM21 step 1 nextNodeId unchanged" run8.mem.nextNodeId
           run20.mem.nextNodeId
       , checkEq "WM21 step 1 handles unchanged" run8.mem.handles run20.mem.handles ]
    ++ xattrStoredChecks "WM21 step 1 f" run20.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 2, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run21.checks
    ++ okXattrSizeChecks "WM21 step 2 get user.a size query" 3 run21.result
    ++ outHeaderChecks "WM21 step 2 get user.a size query" 21
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run21.result
    ++ [ checkEq "WM21 step 2 get leaves state unchanged" run20.mem run21.mem ]
    ++ run22.checks
    ++ okDataChecks "WM21 step 3 get user.a bytes" run22.result (fun bytes =>
        [ checkBytesEq "WM21 step 3 get user.a bytes bind exact"
            (bytesOf [1, 0, 2]) bytes ])
    ++ outHeaderChecks "WM21 step 3 get user.a bytes" 22 (Fuse.outHeaderSize + 3)
        run22.result
    ++ [ checkEq "WM21 step 3 get leaves state unchanged" run21.mem run22.mem ]
    ++ run23.checks
    ++ okXattrSizeChecks "WM21 step 4 list size query" 7 run23.result
    ++ outHeaderChecks "WM21 step 4 list size query" 23
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run23.result
    ++ [ checkEq "WM21 step 4 list leaves state unchanged" run22.mem run23.mem ]
    ++ run24.checks
    ++ okDataChecks "WM21 step 5 list payload" run24.result (fun payload =>
        [ checkBytesEq "WM21 step 5 list payload binds user.a and NUL"
            ("user.a".toUTF8.append nul) payload
        , checkEq "WM21 step 5 list payload splits to user.a"
            (["user.a".toUTF8].map (fun b => b.toList)) (splitNulBytes payload) ])
    ++ outHeaderChecks "WM21 step 5 list payload" 24 (Fuse.outHeaderSize + 7)
        run24.result
    ++ [ checkEq "WM21 step 5 list leaves state unchanged" run23.mem run24.mem ]
    ++ run25.checks
    ++ okEmptyChecks "WM21 step 6 replace user.a with empty" run25.result
    ++ outHeaderChecks "WM21 step 6 replace user.a with empty" 25 Fuse.outHeaderSize
        run25.result
    ++ [ checkEq "WM21 step 6 clock binds 3" (3 : UInt64) run25.mem.clock ]
    ++ xattrStoredChecks "WM21 step 6 f" run25.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 3, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run26.checks
    ++ okXattrSizeChecks "WM21 step 7 get empty size query" 0 run26.result
    ++ outHeaderChecks "WM21 step 7 get empty size query" 26
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run26.result
    ++ run27.checks
    ++ okDataChecks "WM21 step 8 get empty value" run27.result (fun bytes =>
        [ checkBytesEq "WM21 step 8 get empty value binds empty" emptyBytes bytes ])
    ++ outHeaderChecks "WM21 step 8 get empty value" 27 Fuse.outHeaderSize
        run27.result
    ++ [ checkEq "WM21 step 8 get leaves state unchanged" run26.mem run27.mem ]
    ++ run28.checks
    ++ okXattrSizeChecks "WM21 step 9 list still single name" 7 run28.result
    ++ outHeaderChecks "WM21 step 9 list still single name" 28
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run28.result
    ++ run29.checks
    ++ okEmptyChecks "WM21 step 10 replace identical empty value" run29.result
    ++ outHeaderChecks "WM21 step 10 replace identical empty value" 29
        Fuse.outHeaderSize run29.result
    ++ [ checkEq "WM21 step 10 clock binds 4" (4 : UInt64) run29.mem.clock ]
    ++ xattrStoredChecks "WM21 step 10 f" run29.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 4, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run30.checks
    ++ okEmptyChecks "WM21 step 11 create user.b" run30.result
    ++ outHeaderChecks "WM21 step 11 create user.b" 30 Fuse.outHeaderSize run30.result
    ++ [ checkEq "WM21 step 11 clock binds 5" (5 : UInt64) run30.mem.clock ]
    ++ run31.checks
    ++ okDataChecks "WM21 step 12 get user.b" run31.result (fun bytes =>
        [ checkBytesEq "WM21 step 12 get user.b binds 9" (bytesOf [9]) bytes ])
    ++ outHeaderChecks "WM21 step 12 get user.b" 31 (Fuse.outHeaderSize + 1)
        run31.result
    ++ [ checkEq "WM21 step 12 get leaves state unchanged" run30.mem run31.mem ]
    ++ run32.checks
    ++ errorReplyChecks "WM21 step 13 create existing user.b" .exist run32.result
    ++ outHeaderChecks "WM21 step 13 create existing user.b" 32 Fuse.outHeaderSize
        run32.result
    ++ [ checkEq "WM21 step 13 refusal leaves state unchanged" run31.mem run32.mem ]
    ++ run33.checks
    ++ okEmptyChecks "WM21 step 14 replace user.b" run33.result
    ++ outHeaderChecks "WM21 step 14 replace user.b" 33 Fuse.outHeaderSize run33.result
    ++ [ checkEq "WM21 step 14 clock binds 6" (6 : UInt64) run33.mem.clock ]
    ++ xattrStoredChecks "WM21 step 14 f" run33.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 6, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run34.checks
    ++ errorReplyChecks "WM21 step 15 replace absent user.c" .nodata run34.result
    ++ outHeaderChecks "WM21 step 15 replace absent user.c" 34 Fuse.outHeaderSize
        run34.result
    ++ [ checkEq "WM21 step 15 refusal leaves state unchanged" run33.mem run34.mem ]
    ++ run35.checks
    ++ errorReplyChecks "WM21 step 16 flags create-or-replace" .inval run35.result
    ++ outHeaderChecks "WM21 step 16 flags create-or-replace" 35 Fuse.outHeaderSize
        run35.result
    ++ [ checkEq "WM21 step 16 refusal leaves state unchanged" run34.mem run35.mem ]
    ++ run36.checks
    ++ errorReplyChecks "WM21 step 17 unknown flags" .inval run36.result
    ++ outHeaderChecks "WM21 step 17 unknown flags" 36 Fuse.outHeaderSize run36.result
    ++ [ checkEq "WM21 step 17 refusal leaves state unchanged" run35.mem run36.mem ]
    ++ run37.checks
    ++ errorReplyChecks "WM21 step 18 setxattrFlags 1 unsupported" .notsupp run37.result
    ++ outHeaderChecks "WM21 step 18 setxattrFlags 1 unsupported" 37 Fuse.outHeaderSize
        run37.result
    ++ [ checkEq "WM21 step 18 refusal leaves state unchanged" run36.mem run37.mem ]
    ++ run38.checks
    ++ errorReplyChecks "WM21 step 19 setxattrFlags 2 unsupported" .notsupp run38.result
    ++ outHeaderChecks "WM21 step 19 setxattrFlags 2 unsupported" 38 Fuse.outHeaderSize
        run38.result
    ++ [ checkEq "WM21 step 19 refusal leaves state unchanged" run37.mem run38.mem ]
    ++ errorReplyChecks "WM21 step 20 declared size mismatch" .inval res39
    ++ outHeaderChecks "WM21 step 20 declared size mismatch" 39 Fuse.outHeaderSize res39
    ++ [ checkEq "WM21 step 20 refusal leaves state unchanged" run38.mem mem39 ]
    ++ errorReplyChecks "WM21 step 21 empty name" .inval res40
    ++ outHeaderChecks "WM21 step 21 empty name" 40 Fuse.outHeaderSize res40
    ++ [ checkEq "WM21 step 21 refusal leaves state unchanged" mem39 mem40 ]
    ++ errorReplyChecks "WM21 step 22 NUL name" .inval res41
    ++ outHeaderChecks "WM21 step 22 NUL name" 41 Fuse.outHeaderSize res41
    ++ [ checkEq "WM21 step 22 refusal leaves state unchanged" mem40 mem41 ]
    ++ run42.checks
    ++ errorReplyChecks "WM21 step 23 256-byte name" .nametoolong run42.result
    ++ outHeaderChecks "WM21 step 23 256-byte name" 42 Fuse.outHeaderSize
        run42.result
    ++ [ checkEq "WM21 step 23 refusal leaves state unchanged" mem41 run42.mem ]
    ++ run43.checks
    ++ okEmptyChecks "WM21 step 24 255-byte name accepted" run43.result
    ++ outHeaderChecks "WM21 step 24 255-byte name accepted" 43 Fuse.outHeaderSize
        run43.result
    ++ [ checkEq "WM21 step 24 clock binds 7" (7 : UInt64) run43.mem.clock ]
    ++ xattrStoredChecks "WM21 step 24 f" run43.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 7, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run44.checks
    ++ okEmptyChecks "WM21 step 25 non-UTF-8 name accepted" run44.result
    ++ outHeaderChecks "WM21 step 25 non-UTF-8 name accepted" 44 Fuse.outHeaderSize
        run44.result
    ++ [ checkEq "WM21 step 25 clock binds 8" (8 : UInt64) run44.mem.clock ]
    ++ xattrStoredChecks "WM21 step 25 f" run44.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 8, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ run45.checks
    ++ okDataChecks "WM21 step 26 get replaced user.b" run45.result (fun bytes =>
        [ checkBytesEq "WM21 step 26 get replaced user.b binds [8, 7]"
            (bytesOf [8, 7]) bytes ])
    ++ outHeaderChecks "WM21 step 26 get replaced user.b" 45 (Fuse.outHeaderSize + 2)
        run45.result
    ++ [ checkEq "WM21 step 26 get leaves state unchanged" run44.mem run45.mem ]
    ++ run46.checks
    ++ okXattrSizeChecks "WM21 step 27 list size total" 272 run46.result
    ++ outHeaderChecks "WM21 step 27 list size total" 46
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run46.result
    ++ [ checkEq "WM21 step 27 list leaves state unchanged" run45.mem run46.mem ]
    ++ run47.checks
    ++ okDataChecks "WM21 step 28 list sorted payload" run47.result (fun payload =>
        [ checkBytesEq "WM21 step 28 list payload binds byte-lexicographic order"
            expectedListPayload payload
        , checkEq "WM21 step 28 list payload splits into sorted names"
            (expectedSortedNames.map (fun b => b.toList)) (splitNulBytes payload) ])
    ++ outHeaderChecks "WM21 step 28 list sorted payload" 47
        (Fuse.outHeaderSize + 272) run47.result
    ++ [ checkEq "WM21 step 28 list leaves state unchanged" run46.mem run47.mem ]
    ++ run48.checks
    ++ okEmptyChecks "WM21 step 29 setxattr group user.g" run48.result
    ++ outHeaderChecks "WM21 step 29 setxattr group user.g" 48 Fuse.outHeaderSize
        run48.result
    ++ [ checkEq "WM21 step 29 clock binds 9" (9 : UInt64) run48.mem.clock ]
    ++ groupLinkedChecks "WM21 step 29" run48.mem 9
    ++ run49.checks
    ++ okDataChecks "WM21 step 30 get group user.g" run49.result (fun bytes =>
        [ checkBytesEq "WM21 step 30 get group user.g binds [5]"
            (bytesOf [5]) bytes ])
    ++ outHeaderChecks "WM21 step 30 get group user.g" 49 (Fuse.outHeaderSize + 1)
        run49.result
    ++ [ checkEq "WM21 step 30 get leaves state unchanged" run48.mem run49.mem ]
    ++ run50.checks
    ++ okEntryChecks "WM21 step 31 lookup alias binds shared node" run50.result (fun entry =>
        [ checkEq "WM21 step 31 lookup alias entryOut binds exact" linkedEntryOut entry ])
    ++ outHeaderChecks "WM21 step 31 lookup alias binds shared node" 50
        (Fuse.outHeaderSize + Fuse.entryOutSize) run50.result
    ++ [ checkEq "WM21 step 31 lookup leaves state unchanged" run49.mem run50.mem
       , checkEq "WM21 step 31 group path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run50.mem ["data", "group"])
       , checkEq "WM21 step 31 alias path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run50.mem ["data", "alias"]) ]
    ++ run51.checks
    ++ okXattrSizeChecks "WM21 step 32 list group size query" 7 run51.result
    ++ outHeaderChecks "WM21 step 32 list group size query" 51
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run51.result
    ++ [ checkEq "WM21 step 32 list leaves state unchanged" run50.mem run51.mem ]
    ++ run52.checks
    ++ okDataChecks "WM21 step 33 list group payload" run52.result (fun payload =>
        [ checkBytesEq "WM21 step 33 list group payload binds user.g and NUL"
            ("user.g".toUTF8.append nul) payload ])
    ++ outHeaderChecks "WM21 step 33 list group payload" 52 (Fuse.outHeaderSize + 7)
        run52.result
    ++ [ checkEq "WM21 step 33 list leaves state unchanged" run51.mem run52.mem ]
    ++ run53.checks
    ++ okEmptyChecks "WM21 step 34 replace group user.g" run53.result
    ++ outHeaderChecks "WM21 step 34 replace group user.g" 53 Fuse.outHeaderSize
        run53.result
    ++ [ checkEq "WM21 step 34 clock binds 10" (10 : UInt64) run53.mem.clock ]
    ++ groupLinkedChecks "WM21 step 34" run53.mem 10
    ++ run54.checks
    ++ okDataChecks "WM21 step 35 get group replaced user.g" run54.result (fun bytes =>
        [ checkBytesEq "WM21 step 35 get group replaced user.g binds [6]"
            (bytesOf [6]) bytes ])
    ++ outHeaderChecks "WM21 step 35 get group replaced user.g" 54 (Fuse.outHeaderSize + 1)
        run54.result
    ++ [ checkEq "WM21 step 35 get leaves state unchanged" run53.mem run54.mem ]
    ++ run55.checks
    ++ okXattrSizeChecks "WM21 step 36 list group single name" 7 run55.result
    ++ outHeaderChecks "WM21 step 36 list group single name" 55
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) run55.result
    ++ run56.checks
    ++ errorReplyChecks "WM21 step 37 synthetic metadata refuses" .rofs run56.result
    ++ outHeaderChecks "WM21 step 37 synthetic metadata refuses" 56 Fuse.outHeaderSize
        run56.result
    ++ [ checkEq "WM21 step 37 refusal leaves state unchanged" run55.mem run56.mem ]
    ++ run57.checks
    ++ errorReplyChecks "WM21 step 38 unbound nodeid noent" .noent run57.result
    ++ outHeaderChecks "WM21 step 38 unbound nodeid noent" 57 Fuse.outHeaderSize
        run57.result
    ++ [ checkEq "WM21 step 38 refusal leaves state unchanged" run55.mem run57.mem ]
    ++ run58.checks
    ++ errorReplyChecks "WM21 step 39 removed binding noent" .noent run58.result
    ++ outHeaderChecks "WM21 step 39 removed binding noent" 58 Fuse.outHeaderSize
        run58.result
    ++ [ checkEq "WM21 step 39 refusal leaves state unchanged" run55.mem run58.mem ]
  { name := "WM21", cases := cases }

-- WM22 ------------------------------------------------------------------------------------------

def wm22Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 20, size := 1, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let roContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let rodirAttr : NodeAttr :=
    { ino := 21, size := 0, mode := 0o777, nlink := 2, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let robackAttr : NodeAttr :=
    { ino := 22, size := 100, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let denyAttr : NodeAttr :=
    { ino := 23, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let denyContent : VirtualContent := { version := 1, data := bytesOf [2] }
  let denyaccAttr : NodeAttr :=
    { ino := 24, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let denyaccContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let ownerwAttr : NodeAttr :=
    { ino := 25, size := 1, mode := 0o200, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let ownerwContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let groupwAttr : NodeAttr :=
    { ino := 26, size := 1, mode := 0o020, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let groupwContent : VirtualContent := { version := 1, data := bytesOf [5] }
  let otherwAttr : NodeAttr :=
    { ino := 27, size := 1, mode := 0o002, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let otherwContent : VirtualContent := { version := 1, data := bytesOf [6] }
  let allowAttr : NodeAttr :=
    { ino := 28, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let allowContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let backwAttr : NodeAttr :=
    { ino := 29, size := 50, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 19, mtimeNsec := 0 }
  let dirwAttr : NodeAttr :=
    { ino := 30, size := 0, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0 }
  let removedAttr : NodeAttr :=
    { ino := 31, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 21, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [8] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "ro"], kind := .virtual roContent, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "rodir"], kind := .directory, attr := rodirAttr,
        openPolicy := .allow, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "roback"], kind := .backing 42, attr := robackAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny"], kind := .virtual denyContent, attr := denyAttr,
        openPolicy := .deny .perm, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "denyacc"], kind := .virtual denyaccContent,
        attr := denyaccAttr, openPolicy := .deny .acces, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "ownerw"], kind := .virtual ownerwContent, attr := ownerwAttr,
        openPolicy := .mode, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "groupw"], kind := .virtual groupwContent, attr := groupwAttr,
        openPolicy := .mode, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "otherw"], kind := .virtual otherwContent,
        attr := otherwAttr, openPolicy := .mode, writable := true }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "allow"], kind := .virtual allowContent, attr := allowAttr,
        openPolicy := .allow, writable := true }
    let s11 := Fuse.Mem.putBaseEntry s10
      { path := ["data", "backw"], kind := .backing 43, attr := backwAttr,
        openPolicy := .mode, writable := true }
    let s12 := Fuse.Mem.putBaseEntry s11
      { path := ["data", "dirw"], kind := .directory, attr := dirwAttr,
        openPolicy := .mode, writable := true }
    let s13 := Fuse.Mem.putBaseEntry s12
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s13 scopeA ["data"] metaRec
  let setK (unique nodeid : UInt64) (cu cg : UInt32) : Request :=
    xattrSetRequest unique nodeid cu cg
      { size := 1, flags := 0, setxattrFlags := 0, padding := 0 }
      "user.k".toUTF8 (bytesOf [1])
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "ro")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "rodir")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "roback")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "deny")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "denyacc")
  let run8 := driveRequest run7.session run7.mem (lookupRequest 8 2 uid gid "ownerw")
  let run9 := driveRequest run8.session run8.mem (lookupRequest 9 2 uid gid "groupw")
  let run10 := driveRequest run9.session run9.mem (lookupRequest 10 2 uid gid "otherw")
  let run11 := driveRequest run10.session run10.mem (lookupRequest 11 2 uid gid "allow")
  let run12 := driveRequest run11.session run11.mem (lookupRequest 12 2 uid gid "backw")
  let run13 := driveRequest run12.session run12.mem (lookupRequest 13 2 uid gid "dirw")
  let run14 := driveRequest run13.session run13.mem
    (lookupRequest 14 2 uid gid ".metadata.json")
  let run15 := driveRequest run14.session run14.mem (lookupRequest 15 2 uid gid "removed")
  let run16 := driveRequest run15.session run15.mem
    (unlinkRequest 16 2 uid gid "removed".toUTF8)
  let r20 := driveRequest run16.session run16.mem (setK 20 3 uid gid)
  let r21 := driveRequest run16.session run16.mem (setK 21 4 uid gid)
  let r22 := driveRequest run16.session run16.mem (setK 22 5 uid gid)
  let r23 := driveRequest run16.session run16.mem (setK 23 6 uid gid)
  let r24 := driveRequest run16.session run16.mem (setK 24 7 uid gid)
  let r25 := driveRequest run16.session run16.mem (setK 25 8 uid gid)
  let r26 := driveRequest r25.session r25.mem (setK 26 8 groupUid gid)
  let r27 := driveRequest r26.session r25.mem (setK 27 8 groupUid otherGid)
  let r28 := driveRequest r26.session r25.mem (setK 28 9 groupUid gid)
  let r29 := driveRequest r28.session r28.mem (setK 29 9 uid gid)
  let r30 := driveRequest r29.session r28.mem (setK 30 9 groupUid otherGid)
  let r31 := driveRequest r28.session r28.mem (setK 31 10 groupUid otherGid)
  let r32 := driveRequest r31.session r31.mem (setK 32 10 uid gid)
  let r33 := driveRequest r32.session r31.mem (setK 33 10 groupUid gid)
  let r34 := driveRequest r31.session r31.mem (setK 34 11 groupUid otherGid)
  let r35 := driveRequest r34.session r34.mem (setK 35 12 uid gid)
  let r36 := driveRequest r35.session r35.mem
    (xattrGetRequest 36 12 uid gid 1 "user.k".toUTF8)
  let r37 := driveRequest r36.session r35.mem (xattrListRequest 37 12 uid gid 0)
  let r38 := driveRequest r37.session r37.mem (setK 38 13 uid gid)
  let r39 := driveRequest r38.session r38.mem
    (xattrGetRequest 39 13 uid gid 1 "user.k".toUTF8)
  let r40 := driveRequest r39.session r38.mem (xattrListRequest 40 13 uid gid 0)
  let r41 := driveRequest r40.session r40.mem (setK 41 14 uid gid)
  let r42 := driveRequest r40.session r40.mem (setK 42 999 uid gid)
  let r43 := driveRequest r40.session r40.mem (setK 43 15 uid gid)
  let r44 := driveRequest r43.session r40.mem (xattrListRequest 44 12 uid gid 7)
  let r45 := driveRequest r44.session r40.mem (xattrListRequest 45 13 uid gid 7)
  let cases : List CheckCase :=
    [ checkEq "WM22 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "WM22 setup nextNodeId binds 16" (16 : NodeId) run16.mem.nextNodeId
    , checkEq "WM22 setup clock binds 0" (0 : UInt64) run16.mem.clock ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks
    ++ run11.checks ++ run12.checks ++ run13.checks ++ run14.checks ++ run15.checks
    ++ run16.checks
    ++ r20.checks
    ++ errorReplyChecks "WM22 ro refuses rofs" .rofs r20.result
    ++ outHeaderChecks "WM22 ro refuses rofs" 20 Fuse.outHeaderSize r20.result
    ++ [ checkEq "WM22 ro refusal leaves state unchanged" run16.mem r20.mem ]
    ++ r21.checks
    ++ errorReplyChecks "WM22 rodir refuses rofs" .rofs r21.result
    ++ outHeaderChecks "WM22 rodir refuses rofs" 21 Fuse.outHeaderSize r21.result
    ++ [ checkEq "WM22 rodir refusal leaves state unchanged" run16.mem r21.mem ]
    ++ r22.checks
    ++ errorReplyChecks "WM22 roback refuses rofs" .rofs r22.result
    ++ outHeaderChecks "WM22 roback refuses rofs" 22 Fuse.outHeaderSize r22.result
    ++ [ checkEq "WM22 roback refusal leaves state unchanged" run16.mem r22.mem ]
    ++ r23.checks
    ++ errorReplyChecks "WM22 deny refuses perm" .perm r23.result
    ++ outHeaderChecks "WM22 deny refuses perm" 23 Fuse.outHeaderSize r23.result
    ++ [ checkEq "WM22 deny refusal leaves state unchanged" run16.mem r23.mem ]
    ++ r24.checks
    ++ errorReplyChecks "WM22 denyacc refuses acces" .acces r24.result
    ++ outHeaderChecks "WM22 denyacc refuses acces" 24 Fuse.outHeaderSize r24.result
    ++ [ checkEq "WM22 denyacc refusal leaves state unchanged" run16.mem r24.mem ]
    ++ r25.checks
    ++ okEmptyChecks "WM22 ownerw owner accepted" r25.result
    ++ outHeaderChecks "WM22 ownerw owner accepted" 25 Fuse.outHeaderSize r25.result
    ++ [ checkEq "WM22 ownerw owner clock binds 1" (1 : UInt64) r25.mem.clock ]
    ++ xattrStoredChecks "WM22 ownerw owner" r25.mem ["data", "ownerw"]
        (NodeKind.virtual ownerwContent)
        { ownerwAttr with ctime := 1, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r26.checks
    ++ errorReplyChecks "WM22 ownerw group refuses acces" .acces r26.result
    ++ outHeaderChecks "WM22 ownerw group refuses acces" 26 Fuse.outHeaderSize r26.result
    ++ [ checkEq "WM22 ownerw group leaves state unchanged" r25.mem r26.mem ]
    ++ r27.checks
    ++ errorReplyChecks "WM22 ownerw other refuses acces" .acces r27.result
    ++ outHeaderChecks "WM22 ownerw other refuses acces" 27 Fuse.outHeaderSize r27.result
    ++ [ checkEq "WM22 ownerw other leaves state unchanged" r25.mem r27.mem ]
    ++ r28.checks
    ++ okEmptyChecks "WM22 groupw group accepted" r28.result
    ++ outHeaderChecks "WM22 groupw group accepted" 28 Fuse.outHeaderSize r28.result
    ++ [ checkEq "WM22 groupw group clock binds 2" (2 : UInt64) r28.mem.clock ]
    ++ xattrStoredChecks "WM22 groupw group" r28.mem ["data", "groupw"]
        (NodeKind.virtual groupwContent)
        { groupwAttr with ctime := 2, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r29.checks
    ++ errorReplyChecks "WM22 groupw owner refuses acces" .acces r29.result
    ++ outHeaderChecks "WM22 groupw owner refuses acces" 29 Fuse.outHeaderSize r29.result
    ++ [ checkEq "WM22 groupw owner leaves state unchanged" r28.mem r29.mem ]
    ++ r30.checks
    ++ errorReplyChecks "WM22 groupw other refuses acces" .acces r30.result
    ++ outHeaderChecks "WM22 groupw other refuses acces" 30 Fuse.outHeaderSize r30.result
    ++ [ checkEq "WM22 groupw other leaves state unchanged" r28.mem r30.mem ]
    ++ r31.checks
    ++ okEmptyChecks "WM22 otherw other accepted" r31.result
    ++ outHeaderChecks "WM22 otherw other accepted" 31 Fuse.outHeaderSize r31.result
    ++ [ checkEq "WM22 otherw other clock binds 3" (3 : UInt64) r31.mem.clock ]
    ++ xattrStoredChecks "WM22 otherw other" r31.mem ["data", "otherw"]
        (NodeKind.virtual otherwContent)
        { otherwAttr with ctime := 3, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r32.checks
    ++ errorReplyChecks "WM22 otherw owner refuses acces" .acces r32.result
    ++ outHeaderChecks "WM22 otherw owner refuses acces" 32 Fuse.outHeaderSize r32.result
    ++ [ checkEq "WM22 otherw owner leaves state unchanged" r31.mem r32.mem ]
    ++ r33.checks
    ++ errorReplyChecks "WM22 otherw group refuses acces" .acces r33.result
    ++ outHeaderChecks "WM22 otherw group refuses acces" 33 Fuse.outHeaderSize r33.result
    ++ [ checkEq "WM22 otherw group leaves state unchanged" r31.mem r33.mem ]
    ++ r34.checks
    ++ okEmptyChecks "WM22 allow other accepted" r34.result
    ++ outHeaderChecks "WM22 allow other accepted" 34 Fuse.outHeaderSize r34.result
    ++ [ checkEq "WM22 allow other clock binds 4" (4 : UInt64) r34.mem.clock ]
    ++ xattrStoredChecks "WM22 allow other" r34.mem ["data", "allow"]
        (NodeKind.virtual allowContent)
        { allowAttr with ctime := 4, ctimeNsec := 0 } OpenPolicy.allow true
    ++ r35.checks
    ++ okEmptyChecks "WM22 backw owner accepted" r35.result
    ++ outHeaderChecks "WM22 backw owner accepted" 35 Fuse.outHeaderSize r35.result
    ++ [ checkEq "WM22 backw owner clock binds 5" (5 : UInt64) r35.mem.clock ]
    ++ xattrStoredChecks "WM22 backw owner" r35.mem ["data", "backw"]
        (NodeKind.backing 43) { backwAttr with ctime := 5, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r36.checks
    ++ okDataChecks "WM22 backw get user.k" r36.result (fun bytes =>
        [ checkBytesEq "WM22 backw get user.k binds [1]" (bytesOf [1]) bytes ])
    ++ outHeaderChecks "WM22 backw get user.k" 36 (Fuse.outHeaderSize + 1) r36.result
    ++ [ checkEq "WM22 backw get leaves state unchanged" r35.mem r36.mem ]
    ++ r37.checks
    ++ okXattrSizeChecks "WM22 backw list size query" 7 r37.result
    ++ outHeaderChecks "WM22 backw list size query" 37
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r37.result
    ++ [ checkEq "WM22 backw list leaves state unchanged" r35.mem r37.mem ]
    ++ r38.checks
    ++ okEmptyChecks "WM22 dirw owner accepted" r38.result
    ++ outHeaderChecks "WM22 dirw owner accepted" 38 Fuse.outHeaderSize r38.result
    ++ [ checkEq "WM22 dirw owner clock binds 6" (6 : UInt64) r38.mem.clock ]
    ++ xattrStoredChecks "WM22 dirw owner" r38.mem ["data", "dirw"]
        NodeKind.directory { dirwAttr with ctime := 6, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r39.checks
    ++ okDataChecks "WM22 dirw get user.k" r39.result (fun bytes =>
        [ checkBytesEq "WM22 dirw get user.k binds [1]" (bytesOf [1]) bytes ])
    ++ outHeaderChecks "WM22 dirw get user.k" 39 (Fuse.outHeaderSize + 1) r39.result
    ++ [ checkEq "WM22 dirw get leaves state unchanged" r38.mem r39.mem ]
    ++ r40.checks
    ++ okXattrSizeChecks "WM22 dirw list size query" 7 r40.result
    ++ outHeaderChecks "WM22 dirw list size query" 40
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r40.result
    ++ [ checkEq "WM22 dirw list leaves state unchanged" r38.mem r40.mem ]
    ++ r41.checks
    ++ errorReplyChecks "WM22 synthetic metadata refuses rofs" .rofs r41.result
    ++ outHeaderChecks "WM22 synthetic metadata refuses rofs" 41 Fuse.outHeaderSize
        r41.result
    ++ [ checkEq "WM22 metadata refusal leaves state unchanged" r40.mem r41.mem ]
    ++ r42.checks
    ++ errorReplyChecks "WM22 unbound nodeid noent" .noent r42.result
    ++ outHeaderChecks "WM22 unbound nodeid noent" 42 Fuse.outHeaderSize r42.result
    ++ [ checkEq "WM22 unbound refusal leaves state unchanged" r40.mem r42.mem ]
    ++ r43.checks
    ++ errorReplyChecks "WM22 removed binding noent" .noent r43.result
    ++ outHeaderChecks "WM22 removed binding noent" 43 Fuse.outHeaderSize r43.result
    ++ [ checkEq "WM22 removed refusal leaves state unchanged" r40.mem r43.mem ]
    ++ r44.checks
    ++ okDataChecks "WM22 backw list payload" r44.result (fun payload =>
        [ checkBytesEq "WM22 backw list payload binds user.k and NUL"
            ("user.k".toUTF8.append (ByteArray.mk #[(0 : UInt8)])) payload ])
    ++ outHeaderChecks "WM22 backw list payload" 44 (Fuse.outHeaderSize + 7)
        r44.result
    ++ [ checkEq "WM22 backw list payload leaves state unchanged" r40.mem r44.mem ]
    ++ r45.checks
    ++ okDataChecks "WM22 dirw list payload" r45.result (fun payload =>
        [ checkBytesEq "WM22 dirw list payload binds user.k and NUL"
            ("user.k".toUTF8.append (ByteArray.mk #[(0 : UInt8)])) payload ])
    ++ outHeaderChecks "WM22 dirw list payload" 45 (Fuse.outHeaderSize + 7)
        r45.result
    ++ [ checkEq "WM22 dirw list payload leaves state unchanged" r40.mem r45.mem ]
  { name := "WM22", cases := cases }

-- WM23 ------------------------------------------------------------------------------------------

def wm23Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let groupAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let groupContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let roAttr : NodeAttr :=
    { ino := 30, size := 1, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let roContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let denyAttr : NodeAttr :=
    { ino := 31, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let denyContent : VirtualContent := { version := 1, data := bytesOf [2] }
  let denyaccAttr : NodeAttr :=
    { ino := 32, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let denyaccContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let ownerwAttr : NodeAttr :=
    { ino := 33, size := 1, mode := 0o200, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let ownerwContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let groupwAttr : NodeAttr :=
    { ino := 34, size := 1, mode := 0o020, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let groupwContent : VirtualContent := { version := 1, data := bytesOf [5] }
  let otherwAttr : NodeAttr :=
    { ino := 35, size := 1, mode := 0o002, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let otherwContent : VirtualContent := { version := 1, data := bytesOf [6] }
  let allowAttr : NodeAttr :=
    { ino := 36, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 19, mtimeNsec := 0 }
  let allowContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let backwAttr : NodeAttr :=
    { ino := 37, size := 50, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0 }
  let dirwAttr : NodeAttr :=
    { ino := 38, size := 0, mode := 0o644, nlink := 2, uid := 1000, gid := 2000,
      mtime := 21, mtimeNsec := 0 }
  let removedAttr : NodeAttr :=
    { ino := 39, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 22, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [8] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "group"], kind := .virtual groupContent, attr := groupAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .virtual roContent, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "deny"], kind := .virtual denyContent, attr := denyAttr,
        openPolicy := .deny .perm, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "denyacc"], kind := .virtual denyaccContent,
        attr := denyaccAttr, openPolicy := .deny .acces, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "ownerw"], kind := .virtual ownerwContent, attr := ownerwAttr,
        openPolicy := .mode, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "groupw"], kind := .virtual groupwContent, attr := groupwAttr,
        openPolicy := .mode, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "otherw"], kind := .virtual otherwContent,
        attr := otherwAttr, openPolicy := .mode, writable := true }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "allow"], kind := .virtual allowContent, attr := allowAttr,
        openPolicy := .allow, writable := true }
    let s11 := Fuse.Mem.putBaseEntry s10
      { path := ["data", "backw"], kind := .backing 43, attr := backwAttr,
        openPolicy := .mode, writable := true }
    let s12 := Fuse.Mem.putBaseEntry s11
      { path := ["data", "dirw"], kind := .directory, attr := dirwAttr,
        openPolicy := .mode, writable := true }
    let s13 := Fuse.Mem.putBaseEntry s12
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s13 scopeA ["data"] metaRec
  let linkRequest (unique nodeid oldnodeid : UInt64) (cu cg : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid cu cg,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let setRequest (unique nodeid : UInt64) (cu cg : UInt32) (name : ByteArray)
      (value : ByteArray) : Request :=
    xattrSetRequest unique nodeid cu cg
      { size := UInt32.ofNat value.size, flags := 0, setxattrFlags := 0,
        padding := 0 } name value
  let initRun := driveInit (initRequest 1)
  let l2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let l3 := driveRequest l2.session l2.mem (lookupRequest 3 2 uid gid "f")
  let l4 := driveRequest l3.session l3.mem (lookupRequest 4 2 uid gid "group")
  let l5 := driveRequest l4.session l4.mem
    (linkRequest 5 2 4 uid gid "alias".toUTF8)
  let lro := driveRequest l5.session l5.mem (lookupRequest 6 2 uid gid "ro")
  let ldeny := driveRequest lro.session lro.mem (lookupRequest 7 2 uid gid "deny")
  let ldenyacc := driveRequest ldeny.session ldeny.mem
    (lookupRequest 8 2 uid gid "denyacc")
  let lownerw := driveRequest ldenyacc.session ldenyacc.mem
    (lookupRequest 9 2 uid gid "ownerw")
  let lgroupw := driveRequest lownerw.session lownerw.mem
    (lookupRequest 10 2 uid gid "groupw")
  let lotherw := driveRequest lgroupw.session lgroupw.mem
    (lookupRequest 11 2 uid gid "otherw")
  let lallow := driveRequest lotherw.session lotherw.mem
    (lookupRequest 12 2 uid gid "allow")
  let lbackw := driveRequest lallow.session lallow.mem
    (lookupRequest 13 2 uid gid "backw")
  let ldirw := driveRequest lbackw.session lbackw.mem
    (lookupRequest 14 2 uid gid "dirw")
  let lmeta := driveRequest ldirw.session ldirw.mem
    (lookupRequest 15 2 uid gid ".metadata.json")
  let lremoved := driveRequest lmeta.session lmeta.mem
    (lookupRequest 16 2 uid gid "removed")
  let lunlink := driveRequest lremoved.session lremoved.mem
    (unlinkRequest 17 2 uid gid "removed".toUTF8)
  let s20 := driveRequest lunlink.session lunlink.mem
    (setRequest 20 4 uid gid "user.g".toUTF8 (bytesOf [5]))
  let s21 := driveRequest s20.session s20.mem
    (setRequest 21 4 uid gid "user.h".toUTF8 (bytesOf [6]))
  let s22 := driveRequest s21.session s21.mem
    (setRequest 22 3 uid gid "user.k".toUTF8 (bytesOf [7]))
  let s23 := driveRequest s22.session s22.mem
    (setRequest 23 12 uid gid "user.b".toUTF8 (bytesOf [1]))
  let s24 := driveRequest s23.session s23.mem
    (setRequest 24 13 uid gid "user.d".toUTF8 (bytesOf [2]))
  let s25 := driveRequest s24.session s24.mem
    (setRequest 25 8 uid gid "user.o".toUTF8 (bytesOf [1]))
  let s26 := driveRequest s25.session s25.mem
    (setRequest 26 9 groupUid gid "user.gr".toUTF8 (bytesOf [2]))
  let s27 := driveRequest s26.session s26.mem
    (setRequest 27 10 groupUid otherGid "user.ot".toUTF8 (bytesOf [3]))
  let s28 := driveRequest s27.session s27.mem
    (setRequest 28 11 uid gid "user.al".toUTF8 (bytesOf [4]))
  let r30 := driveRequest s28.session s28.mem
    (xattrRemoveRequest 30 4 uid gid "user.g".toUTF8)
  let r31 := driveRequest r30.session r30.mem
    (xattrGetRequest 31 4 uid gid 8 "user.g".toUTF8)
  let r32 := driveRequest r31.session r31.mem
    (xattrGetRequest 32 4 uid gid 1 "user.h".toUTF8)
  let r33 := driveRequest r32.session r32.mem
    (xattrListRequest 33 4 uid gid 0)
  let r34 := driveRequest r33.session r33.mem
    (xattrRemoveRequest 34 4 uid gid "user.h".toUTF8)
  let r35 := driveRequest r34.session r34.mem
    (xattrGetRequest 35 4 uid gid 8 "user.g".toUTF8)
  let r36 := driveRequest r35.session r35.mem
    (xattrGetRequest 36 4 uid gid 8 "user.h".toUTF8)
  let r37 := driveRequest r36.session r36.mem
    (xattrListRequest 37 4 uid gid 0)
  let r38 := driveRequest r37.session r37.mem
    (xattrListRequest 38 4 uid gid 8)
  let r39 := driveRequest r38.session r38.mem
    (xattrRemoveRequest 39 3 uid gid "user.missing".toUTF8)
  let r40 := driveRequest r39.session r39.mem
    (xattrRemoveRequest 40 4 uid gid "user.absent".toUTF8)
  let (m41, q41) := Fuse.Mem.handleRequest r40.mem
    (xattrRemoveRequest 41 3 uid gid emptyBytes)
  let (m42, q42) := Fuse.Mem.handleRequest m41
    (xattrRemoveRequest 42 3 uid gid (bytesOf [117, 0, 97]))
  let p256 : ByteArray := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 112))
  let q255 : ByteArray := ByteArray.mk (Array.replicate 255 (UInt8.ofNat 113))
  let r43 := driveRequest r40.session m42
    (xattrRemoveRequest 43 3 uid gid p256)
  let r44 := driveRequest r43.session r43.mem
    (xattrRemoveRequest 44 3 uid gid q255)
  let r45 := driveRequest r44.session r44.mem
    (xattrRemoveRequest 45 5 uid gid "user.x".toUTF8)
  let r46 := driveRequest r45.session r45.mem
    (xattrRemoveRequest 46 6 uid gid "user.x".toUTF8)
  let r47 := driveRequest r46.session r46.mem
    (xattrRemoveRequest 47 7 uid gid "user.x".toUTF8)
  let r48 := driveRequest r47.session r47.mem
    (xattrRemoveRequest 48 8 groupUid gid "user.o".toUTF8)
  let r49 := driveRequest r48.session r48.mem
    (xattrRemoveRequest 49 8 groupUid otherGid "user.o".toUTF8)
  let r50 := driveRequest r49.session r49.mem
    (xattrRemoveRequest 50 8 uid gid "user.o".toUTF8)
  let r51 := driveRequest r50.session r50.mem
    (xattrRemoveRequest 51 9 uid gid "user.gr".toUTF8)
  let r52 := driveRequest r51.session r51.mem
    (xattrRemoveRequest 52 9 groupUid otherGid "user.gr".toUTF8)
  let r53 := driveRequest r52.session r52.mem
    (xattrRemoveRequest 53 9 groupUid gid "user.gr".toUTF8)
  let r54 := driveRequest r53.session r53.mem
    (xattrRemoveRequest 54 10 uid gid "user.ot".toUTF8)
  let r55 := driveRequest r54.session r54.mem
    (xattrRemoveRequest 55 10 groupUid gid "user.ot".toUTF8)
  let r56 := driveRequest r55.session r55.mem
    (xattrRemoveRequest 56 10 groupUid otherGid "user.ot".toUTF8)
  let r57 := driveRequest r56.session r56.mem
    (xattrRemoveRequest 57 11 uid gid "user.al".toUTF8)
  let r58 := driveRequest r57.session r57.mem
    (xattrRemoveRequest 58 12 uid gid "user.b".toUTF8)
  let r59 := driveRequest r58.session r58.mem
    (xattrRemoveRequest 59 13 uid gid "user.d".toUTF8)
  let r60 := driveRequest r59.session r59.mem
    (xattrRemoveRequest 60 14 uid gid "user.x".toUTF8)
  let r61 := driveRequest r60.session r60.mem
    (xattrRemoveRequest 61 999 uid gid "user.x".toUTF8)
  let r62 := driveRequest r61.session r61.mem
    (xattrRemoveRequest 62 15 uid gid "user.x".toUTF8)
  let groupAttrAt (ct : UInt64) : NodeAttr :=
    { groupAttr with nlink := 2, ctime := ct, ctimeNsec := 0 }
  let groupChecks (label : String) (st : Fuse.Mem.State) (ct : UInt64) :
      List CheckCase :=
    xattrStoredChecks s!"{label} group" st ["data", "group"]
      (NodeKind.virtual groupContent) (groupAttrAt ct) OpenPolicy.mode true
    ++ xattrStoredChecks s!"{label} alias" st ["data", "alias"]
      (NodeKind.virtual groupContent) (groupAttrAt ct) OpenPolicy.mode true
  let cases : List CheckCase :=
    [ checkEq "WM23 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf l2.result)
    , checkEq "WM23 setup nextNodeId binds 16" (16 : NodeId) lunlink.mem.nextNodeId
    , checkEq "WM23 setup removed binding retained" (some (15 : NodeId))
        (Fuse.Mem.nodeId? lunlink.mem ["data", "removed"]) ]
    ++ initRun.checks ++ l2.checks ++ l3.checks ++ l4.checks ++ l5.checks
    ++ lro.checks ++ ldeny.checks ++ ldenyacc.checks ++ lownerw.checks
    ++ lgroupw.checks ++ lotherw.checks ++ lallow.checks ++ lbackw.checks
    ++ ldirw.checks ++ lmeta.checks ++ lremoved.checks ++ lunlink.checks
    ++ s20.checks ++ okEmptyChecks "WM23 setup set group user.g" s20.result
    ++ s21.checks ++ okEmptyChecks "WM23 setup set group user.h" s21.result
    ++ s22.checks ++ okEmptyChecks "WM23 setup set f user.k" s22.result
    ++ s23.checks ++ okEmptyChecks "WM23 setup set backw user.b" s23.result
    ++ s24.checks ++ okEmptyChecks "WM23 setup set dirw user.d" s24.result
    ++ s25.checks ++ okEmptyChecks "WM23 setup set ownerw user.o" s25.result
    ++ s26.checks ++ okEmptyChecks "WM23 setup set groupw user.gr" s26.result
    ++ s27.checks ++ okEmptyChecks "WM23 setup set otherw user.ot" s27.result
    ++ s28.checks ++ okEmptyChecks "WM23 setup set allow user.al" s28.result
    ++ [ checkEq "WM23 setup clock binds 10" (10 : UInt64) s28.mem.clock ]
    ++ groupChecks "WM23 setup group" s28.mem 3
    ++ r30.checks
    ++ okEmptyChecks "WM23 step 1 remove group user.g" r30.result
    ++ outHeaderChecks "WM23 step 1 remove group user.g" 30 Fuse.outHeaderSize
        r30.result
    ++ [ checkEq "WM23 step 1 clock binds 11" (11 : UInt64) r30.mem.clock ]
    ++ groupChecks "WM23 step 1" r30.mem 11
    ++ [ checkEq "WM23 step 1 group path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? r30.mem ["data", "group"])
       , checkEq "WM23 step 1 alias path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? r30.mem ["data", "alias"]) ]
    ++ r31.checks
    ++ errorReplyChecks "WM23 step 2 get removed user.g nodata" .nodata r31.result
    ++ outHeaderChecks "WM23 step 2 get removed user.g nodata" 31 Fuse.outHeaderSize
        r31.result
    ++ [ checkEq "WM23 step 2 get leaves state unchanged" r30.mem r31.mem ]
    ++ r32.checks
    ++ okDataChecks "WM23 step 3 get remaining user.h" r32.result (fun bytes =>
        [ checkBytesEq "WM23 step 3 get remaining user.h binds [6]" (bytesOf [6]) bytes ])
    ++ outHeaderChecks "WM23 step 3 get remaining user.h" 32 (Fuse.outHeaderSize + 1)
        r32.result
    ++ [ checkEq "WM23 step 3 get leaves state unchanged" r31.mem r32.mem ]
    ++ r33.checks
    ++ okXattrSizeChecks "WM23 step 4 list remaining size query" 7 r33.result
    ++ outHeaderChecks "WM23 step 4 list remaining size query" 33
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r33.result
    ++ [ checkEq "WM23 step 4 list leaves state unchanged" r32.mem r33.mem ]
    ++ r34.checks
    ++ okEmptyChecks "WM23 step 5 remove group user.h" r34.result
    ++ outHeaderChecks "WM23 step 5 remove group user.h" 34 Fuse.outHeaderSize
        r34.result
    ++ [ checkEq "WM23 step 5 clock binds 12" (12 : UInt64) r34.mem.clock ]
    ++ groupChecks "WM23 step 5" r34.mem 12
    ++ r35.checks
    ++ errorReplyChecks "WM23 step 6 get user.g nodata" .nodata r35.result
    ++ outHeaderChecks "WM23 step 6 get user.g nodata" 35 Fuse.outHeaderSize r35.result
    ++ [ checkEq "WM23 step 6 get leaves state unchanged" r34.mem r35.mem ]
    ++ r36.checks
    ++ errorReplyChecks "WM23 step 7 get user.h nodata" .nodata r36.result
    ++ outHeaderChecks "WM23 step 7 get user.h nodata" 36 Fuse.outHeaderSize r36.result
    ++ [ checkEq "WM23 step 7 get leaves state unchanged" r34.mem r36.mem ]
    ++ r37.checks
    ++ okXattrSizeChecks "WM23 step 8 list empty size query" 0 r37.result
    ++ outHeaderChecks "WM23 step 8 list empty size query" 37
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r37.result
    ++ [ checkEq "WM23 step 8 list leaves state unchanged" r36.mem r37.mem ]
    ++ r38.checks
    ++ okDataChecks "WM23 step 9 list empty payload" r38.result (fun bytes =>
        [ checkBytesEq "WM23 step 9 list empty payload binds empty" emptyBytes bytes ])
    ++ outHeaderChecks "WM23 step 9 list empty payload" 38 Fuse.outHeaderSize
        r38.result
    ++ [ checkEq "WM23 step 9 list leaves state unchanged" r37.mem r38.mem ]
    ++ r39.checks
    ++ errorReplyChecks "WM23 step 10 remove absent name nodata" .nodata r39.result
    ++ outHeaderChecks "WM23 step 10 remove absent name nodata" 39 Fuse.outHeaderSize
        r39.result
    ++ [ checkEq "WM23 step 10 refusal leaves state unchanged" r38.mem r39.mem ]
    ++ r40.checks
    ++ errorReplyChecks "WM23 step 11 remove from no-xattr entry nodata" .nodata r40.result
    ++ outHeaderChecks "WM23 step 11 remove from no-xattr entry nodata" 40
        Fuse.outHeaderSize r40.result
    ++ [ checkEq "WM23 step 11 refusal leaves state unchanged" r39.mem r40.mem ]
    ++ errorReplyChecks "WM23 step 12 empty name inval" .inval q41
    ++ outHeaderChecks "WM23 step 12 empty name inval" 41 Fuse.outHeaderSize q41
    ++ [ checkEq "WM23 step 12 refusal leaves state unchanged" r40.mem m41 ]
    ++ errorReplyChecks "WM23 step 13 NUL name inval" .inval q42
    ++ outHeaderChecks "WM23 step 13 NUL name inval" 42 Fuse.outHeaderSize q42
    ++ [ checkEq "WM23 step 13 refusal leaves state unchanged" m41 m42 ]
    ++ r43.checks
    ++ errorReplyChecks "WM23 step 14 256-byte name nametoolong" .nametoolong r43.result
    ++ outHeaderChecks "WM23 step 14 256-byte name nametoolong" 43 Fuse.outHeaderSize
        r43.result
    ++ [ checkEq "WM23 step 14 refusal leaves state unchanged" m42 r43.mem ]
    ++ r44.checks
    ++ errorReplyChecks "WM23 step 15 255-byte absent name nodata" .nodata r44.result
    ++ outHeaderChecks "WM23 step 15 255-byte absent name nodata" 44 Fuse.outHeaderSize
        r44.result
    ++ [ checkEq "WM23 step 15 refusal leaves state unchanged" r43.mem r44.mem ]
    ++ r45.checks
    ++ errorReplyChecks "WM23 step 16 ro refuses rofs" .rofs r45.result
    ++ outHeaderChecks "WM23 step 16 ro refuses rofs" 45 Fuse.outHeaderSize r45.result
    ++ [ checkEq "WM23 step 16 refusal leaves state unchanged" r44.mem r45.mem ]
    ++ r46.checks
    ++ errorReplyChecks "WM23 step 17 deny refuses perm" .perm r46.result
    ++ outHeaderChecks "WM23 step 17 deny refuses perm" 46 Fuse.outHeaderSize r46.result
    ++ [ checkEq "WM23 step 17 refusal leaves state unchanged" r44.mem r46.mem ]
    ++ r47.checks
    ++ errorReplyChecks "WM23 step 18 denyacc refuses acces" .acces r47.result
    ++ outHeaderChecks "WM23 step 18 denyacc refuses acces" 47 Fuse.outHeaderSize
        r47.result
    ++ [ checkEq "WM23 step 18 refusal leaves state unchanged" r44.mem r47.mem ]
    ++ r48.checks
    ++ errorReplyChecks "WM23 step 19 ownerw group refuses acces" .acces r48.result
    ++ outHeaderChecks "WM23 step 19 ownerw group refuses acces" 48 Fuse.outHeaderSize
        r48.result
    ++ [ checkEq "WM23 step 19 refusal leaves state unchanged" r44.mem r48.mem ]
    ++ r49.checks
    ++ errorReplyChecks "WM23 step 20 ownerw other refuses acces" .acces r49.result
    ++ outHeaderChecks "WM23 step 20 ownerw other refuses acces" 49 Fuse.outHeaderSize
        r49.result
    ++ [ checkEq "WM23 step 20 refusal leaves state unchanged" r44.mem r49.mem ]
    ++ r50.checks
    ++ okEmptyChecks "WM23 step 21 ownerw owner accepted" r50.result
    ++ outHeaderChecks "WM23 step 21 ownerw owner accepted" 50 Fuse.outHeaderSize
        r50.result
    ++ [ checkEq "WM23 step 21 clock binds 13" (13 : UInt64) r50.mem.clock ]
    ++ xattrStoredChecks "WM23 step 21 ownerw" r50.mem ["data", "ownerw"]
        (NodeKind.virtual ownerwContent)
        { ownerwAttr with ctime := 13, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r51.checks
    ++ errorReplyChecks "WM23 step 22 groupw owner refuses acces" .acces r51.result
    ++ outHeaderChecks "WM23 step 22 groupw owner refuses acces" 51 Fuse.outHeaderSize
        r51.result
    ++ [ checkEq "WM23 step 22 refusal leaves state unchanged" r50.mem r51.mem ]
    ++ r52.checks
    ++ errorReplyChecks "WM23 step 23 groupw other refuses acces" .acces r52.result
    ++ outHeaderChecks "WM23 step 23 groupw other refuses acces" 52 Fuse.outHeaderSize
        r52.result
    ++ [ checkEq "WM23 step 23 refusal leaves state unchanged" r50.mem r52.mem ]
    ++ r53.checks
    ++ okEmptyChecks "WM23 step 24 groupw group accepted" r53.result
    ++ outHeaderChecks "WM23 step 24 groupw group accepted" 53 Fuse.outHeaderSize
        r53.result
    ++ [ checkEq "WM23 step 24 clock binds 14" (14 : UInt64) r53.mem.clock ]
    ++ xattrStoredChecks "WM23 step 24 groupw" r53.mem ["data", "groupw"]
        (NodeKind.virtual groupwContent)
        { groupwAttr with ctime := 14, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r54.checks
    ++ errorReplyChecks "WM23 step 25 otherw owner refuses acces" .acces r54.result
    ++ outHeaderChecks "WM23 step 25 otherw owner refuses acces" 54 Fuse.outHeaderSize
        r54.result
    ++ [ checkEq "WM23 step 25 refusal leaves state unchanged" r53.mem r54.mem ]
    ++ r55.checks
    ++ errorReplyChecks "WM23 step 26 otherw group refuses acces" .acces r55.result
    ++ outHeaderChecks "WM23 step 26 otherw group refuses acces" 55 Fuse.outHeaderSize
        r55.result
    ++ [ checkEq "WM23 step 26 refusal leaves state unchanged" r53.mem r55.mem ]
    ++ r56.checks
    ++ okEmptyChecks "WM23 step 27 otherw other accepted" r56.result
    ++ outHeaderChecks "WM23 step 27 otherw other accepted" 56 Fuse.outHeaderSize
        r56.result
    ++ [ checkEq "WM23 step 27 clock binds 15" (15 : UInt64) r56.mem.clock ]
    ++ xattrStoredChecks "WM23 step 27 otherw" r56.mem ["data", "otherw"]
        (NodeKind.virtual otherwContent)
        { otherwAttr with ctime := 15, ctimeNsec := 0 } OpenPolicy.mode true
    ++ r57.checks
    ++ okEmptyChecks "WM23 step 28 allow accepted" r57.result
    ++ outHeaderChecks "WM23 step 28 allow accepted" 57 Fuse.outHeaderSize r57.result
    ++ [ checkEq "WM23 step 28 clock binds 16" (16 : UInt64) r57.mem.clock ]
    ++ xattrStoredChecks "WM23 step 28 allow" r57.mem ["data", "allow"]
        (NodeKind.virtual allowContent)
        { allowAttr with ctime := 16, ctimeNsec := 0 } OpenPolicy.allow true
    ++ r58.checks
    ++ okEmptyChecks "WM23 step 29 backw accepted" r58.result
    ++ outHeaderChecks "WM23 step 29 backw accepted" 58 Fuse.outHeaderSize r58.result
    ++ [ checkEq "WM23 step 29 clock binds 17" (17 : UInt64) r58.mem.clock ]
    ++ xattrStoredChecks "WM23 step 29 backw" r58.mem ["data", "backw"]
        (NodeKind.backing 43) { backwAttr with ctime := 17, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r59.checks
    ++ okEmptyChecks "WM23 step 30 dirw accepted" r59.result
    ++ outHeaderChecks "WM23 step 30 dirw accepted" 59 Fuse.outHeaderSize r59.result
    ++ [ checkEq "WM23 step 30 clock binds 18" (18 : UInt64) r59.mem.clock ]
    ++ xattrStoredChecks "WM23 step 30 dirw" r59.mem ["data", "dirw"]
        NodeKind.directory { dirwAttr with ctime := 18, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r60.checks
    ++ errorReplyChecks "WM23 step 31 synthetic metadata refuses rofs" .rofs r60.result
    ++ outHeaderChecks "WM23 step 31 synthetic metadata refuses rofs" 60
        Fuse.outHeaderSize r60.result
    ++ [ checkEq "WM23 step 31 refusal leaves state unchanged" r59.mem r60.mem ]
    ++ r61.checks
    ++ errorReplyChecks "WM23 step 32 unbound nodeid noent" .noent r61.result
    ++ outHeaderChecks "WM23 step 32 unbound nodeid noent" 61 Fuse.outHeaderSize
        r61.result
    ++ [ checkEq "WM23 step 32 refusal leaves state unchanged" r59.mem r61.mem ]
    ++ r62.checks
    ++ errorReplyChecks "WM23 step 33 removed binding nodata" .nodata r62.result
    ++ outHeaderChecks "WM23 step 33 removed binding nodata" 62 Fuse.outHeaderSize
        r62.result
    ++ [ checkEq "WM23 step 33 refusal leaves state unchanged" r59.mem r62.mem ]
  { name := "WM23", cases := cases }

-- MEM15 -----------------------------------------------------------------------------------------

def mem15Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let gAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let gContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let ownerreadAttr : NodeAttr :=
    { ino := 30, size := 1, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let ownerreadContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let groupreadAttr : NodeAttr :=
    { ino := 31, size := 1, mode := 0o060, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let groupreadContent : VirtualContent := { version := 1, data := bytesOf [2] }
  let otherreadAttr : NodeAttr :=
    { ino := 32, size := 1, mode := 0o006, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let otherreadContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let denyAttr : NodeAttr :=
    { ino := 33, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let denyContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let denyaccAttr : NodeAttr :=
    { ino := 34, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let denyaccContent : VirtualContent := { version := 1, data := bytesOf [5] }
  let allowAttr : NodeAttr :=
    { ino := 35, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let allowContent : VirtualContent := { version := 1, data := bytesOf [6] }
  let removedAttr : NodeAttr :=
    { ino := 36, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [8] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ownerread"], kind := .virtual ownerreadContent,
        attr := ownerreadAttr, openPolicy := .mode, writable := true }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "groupread"], kind := .virtual groupreadContent,
        attr := groupreadAttr, openPolicy := .mode, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "otherread"], kind := .virtual otherreadContent,
        attr := otherreadAttr, openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "deny"], kind := .virtual denyContent, attr := denyAttr,
        openPolicy := .allow, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "denyacc"], kind := .virtual denyaccContent,
        attr := denyaccAttr, openPolicy := .allow, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "allow"], kind := .virtual allowContent, attr := allowAttr,
        openPolicy := .allow, writable := true }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s10 scopeA ["data"] metaRec
  let linkRequest (unique nodeid oldnodeid : UInt64) (cu cg : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid cu cg,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let setRequest (unique nodeid : UInt64) (cu cg : UInt32) (name value : ByteArray) :
      Request :=
    xattrSetRequest unique nodeid cu cg
      { size := UInt32.ofNat value.size, flags := 0, setxattrFlags := 0,
        padding := 0 } name value
  let initRun := driveInit (initRequest 1)
  let l2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let l3 := driveRequest l2.session l2.mem (lookupRequest 3 2 uid gid "f")
  let l4 := driveRequest l3.session l3.mem (lookupRequest 4 2 uid gid "g")
  let l5 := driveRequest l4.session l4.mem
    (linkRequest 5 2 4 uid gid "g2".toUTF8)
  let l6 := driveRequest l5.session l5.mem (lookupRequest 6 2 uid gid "ownerread")
  let l7 := driveRequest l6.session l6.mem (lookupRequest 7 2 uid gid "groupread")
  let l8 := driveRequest l7.session l7.mem (lookupRequest 8 2 uid gid "otherread")
  let l9 := driveRequest l8.session l8.mem (lookupRequest 9 2 uid gid "deny")
  let l10 := driveRequest l9.session l9.mem (lookupRequest 10 2 uid gid "denyacc")
  let l11 := driveRequest l10.session l10.mem (lookupRequest 11 2 uid gid "allow")
  let l12 := driveRequest l11.session l11.mem
    (lookupRequest 12 2 uid gid ".metadata.json")
  let l13 := driveRequest l12.session l12.mem (lookupRequest 13 2 uid gid "removed")
  let l14 := driveRequest l13.session l13.mem
    (unlinkRequest 14 2 uid gid "removed".toUTF8)
  let s20 := driveRequest l14.session l14.mem
    (setRequest 20 3 uid gid "user.bin".toUTF8 (bytesOf [0, 1, 0, 2]))
  let s21 := driveRequest s20.session s20.mem
    (setRequest 21 3 uid gid "user.empty".toUTF8 emptyBytes)
  let s22 := driveRequest s21.session s21.mem
    (setRequest 22 3 uid gid "user.z".toUTF8 (bytesOf [9]))
  let s23 := driveRequest s22.session s22.mem
    (setRequest 23 4 uid gid "user.shared".toUTF8 (bytesOf [5]))
  let s24 := driveRequest s23.session s23.mem
    (setRequest 24 5 uid gid "user.val".toUTF8 (bytesOf [11]))
  let s25 := driveRequest s24.session s24.mem
    (setRequest 25 6 groupUid gid "user.val".toUTF8 (bytesOf [22]))
  let s26 := driveRequest s25.session s25.mem
    (setRequest 26 7 groupUid otherGid "user.val".toUTF8 (bytesOf [33]))
  let s27 := driveRequest s26.session s26.mem
    (setRequest 27 8 uid gid "user.val".toUTF8 (bytesOf [44]))
  let s28 := driveRequest s27.session s27.mem
    (setRequest 28 9 uid gid "user.val".toUTF8 (bytesOf [55]))
  let s29 := driveRequest s28.session s28.mem
    (setRequest 29 10 uid gid "user.val".toUTF8 (bytesOf [66]))
  let stateDenied :=
    Fuse.Mem.putPolicy
      (Fuse.Mem.putPolicy s29.mem ["data", "deny"] (.deny .perm))
      ["data", "denyacc"] (.deny .acces)
  let r40 := driveRequest s29.session stateDenied
    (xattrGetRequest 40 3 uid gid 0 "user.bin".toUTF8)
  let r41 := driveRequest r40.session stateDenied
    (xattrGetRequest 41 3 uid gid 3 "user.bin".toUTF8)
  let r42 := driveRequest r41.session stateDenied
    (xattrGetRequest 42 3 uid gid 4 "user.bin".toUTF8)
  let r43 := driveRequest r42.session stateDenied
    (xattrGetRequest 43 3 uid gid 10 "user.bin".toUTF8)
  let r44 := driveRequest r43.session stateDenied
    (xattrGetRequest 44 3 uid gid 0 "user.empty".toUTF8)
  let r45 := driveRequest r44.session stateDenied
    (xattrGetRequest 45 3 uid gid 4 "user.empty".toUTF8)
  let r46 := driveRequest r45.session stateDenied
    (xattrGetRequest 46 3 uid gid 0 "user.z".toUTF8)
  let r47 := driveRequest r46.session stateDenied
    (xattrGetRequest 47 3 uid gid 0 "user.absent".toUTF8)
  let r48 := driveRequest r47.session stateDenied
    (xattrGetRequest 48 3 uid gid 8 "user.absent".toUTF8)
  let (m49, q49) := Fuse.Mem.handleRequest stateDenied
    (xattrGetRequest 49 3 uid gid 0 emptyBytes)
  let (m50, q50) := Fuse.Mem.handleRequest m49
    (xattrGetRequest 50 3 uid gid 8 (bytesOf [117, 0, 97]))
  let p256 : ByteArray := ByteArray.mk (Array.replicate 256 (UInt8.ofNat 112))
  let q255 : ByteArray := ByteArray.mk (Array.replicate 255 (UInt8.ofNat 113))
  let r51 := driveRequest r48.session stateDenied
    (xattrGetRequest 51 3 uid gid 8 p256)
  let r52 := driveRequest r51.session stateDenied
    (xattrGetRequest 52 3 uid gid 8 q255)
  let r53 := driveRequest r52.session stateDenied
    (xattrGetRequest 53 4 uid gid 0 "user.shared".toUTF8)
  let r54 := driveRequest r53.session stateDenied
    (xattrGetRequest 54 4 uid gid 1 "user.shared".toUTF8)
  let r55 := driveRequest r54.session stateDenied (lookupRequest 55 2 uid gid "g2")
  let r56 := driveRequest r55.session stateDenied
    (xattrGetRequest 56 4 uid gid 1 "user.shared".toUTF8)
  let r57 := driveRequest r56.session stateDenied
    (xattrGetRequest 57 5 uid gid 1 "user.val".toUTF8)
  let r58 := driveRequest r57.session stateDenied
    (xattrGetRequest 58 5 groupUid gid 1 "user.val".toUTF8)
  let r59 := driveRequest r58.session stateDenied
    (xattrGetRequest 59 5 groupUid otherGid 1 "user.val".toUTF8)
  let r60 := driveRequest r59.session stateDenied
    (xattrGetRequest 60 6 groupUid gid 1 "user.val".toUTF8)
  let r61 := driveRequest r60.session stateDenied
    (xattrGetRequest 61 6 uid gid 1 "user.val".toUTF8)
  let r62 := driveRequest r61.session stateDenied
    (xattrGetRequest 62 6 groupUid otherGid 1 "user.val".toUTF8)
  let r63 := driveRequest r62.session stateDenied
    (xattrGetRequest 63 7 groupUid otherGid 1 "user.val".toUTF8)
  let r64 := driveRequest r63.session stateDenied
    (xattrGetRequest 64 7 uid gid 1 "user.val".toUTF8)
  let r65 := driveRequest r64.session stateDenied
    (xattrGetRequest 65 7 groupUid gid 1 "user.val".toUTF8)
  let r66 := driveRequest r65.session stateDenied
    (xattrGetRequest 66 8 uid gid 1 "user.val".toUTF8)
  let r67 := driveRequest r66.session stateDenied
    (xattrGetRequest 67 9 uid gid 1 "user.val".toUTF8)
  let r68 := driveRequest r67.session stateDenied
    (xattrGetRequest 68 10 uid gid 1 "user.val".toUTF8)
  let r69 := driveRequest r68.session stateDenied
    (xattrGetRequest 69 10 groupUid gid 1 "user.val".toUTF8)
  let r70 := driveRequest r69.session stateDenied
    (xattrGetRequest 70 10 groupUid otherGid 1 "user.val".toUTF8)
  let r71 := driveRequest r70.session stateDenied
    (xattrGetRequest 71 11 uid gid 8 "user.val".toUTF8)
  let (m72, q72) := Fuse.Mem.handleRequest stateDenied
    (xattrGetRequest 72 11 uid gid 0 emptyBytes)
  let stateMetaDeny := Fuse.Mem.putPolicy stateDenied ["data", ".metadata.json"]
    (.deny .perm)
  let r73 := driveRequest r71.session stateMetaDeny
    (xattrGetRequest 73 11 uid gid 8 "user.val".toUTF8)
  let r74 := driveRequest r73.session stateDenied
    (xattrGetRequest 74 999 uid gid 0 "user.k".toUTF8)
  let r75 := driveRequest r74.session stateDenied
    (xattrGetRequest 75 12 uid gid 0 "user.k".toUTF8)
  let snapA := Fuse.Provider.Snapshot.ofState r75.mem.provider scopeA 3
  let stateSnap := Fuse.Mem.installSnapshot r75.mem snapA
  let r80 := driveRequest r75.session stateSnap
    (setRequest 80 3 uid gid "user.snap".toUTF8 (bytesOf [1]))
  let r81 := driveRequest r80.session r80.mem
    (xattrGetRequest 81 3 uid gid 8 "user.snap".toUTF8)
  let r82 := driveRequest r81.session r80.mem
    (xattrGetRequest 82 3 uid gid 4 "user.bin".toUTF8)
  let r83 := driveRequest r82.session r80.mem
    (xattrGetRequest 83 3 scopeB.uid scopeB.gid 1 "user.snap".toUTF8)
  let cases : List CheckCase :=
    [ checkEq "MEM15 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf l2.result)
    , checkEq "MEM15 setup g nodeid binds 4" (4 : UInt64) (entryNodeIdOf l4.result)
    , checkEq "MEM15 setup nextNodeId binds 13" (13 : NodeId) l14.mem.nextNodeId ]
    ++ initRun.checks ++ l2.checks ++ l3.checks ++ l4.checks ++ l5.checks
    ++ l6.checks ++ l7.checks ++ l8.checks ++ l9.checks ++ l10.checks
    ++ l11.checks ++ l12.checks ++ l13.checks ++ l14.checks
    ++ s20.checks ++ okEmptyChecks "MEM15 setup set user.bin" s20.result
    ++ s21.checks ++ okEmptyChecks "MEM15 setup set user.empty" s21.result
    ++ s22.checks ++ okEmptyChecks "MEM15 setup set user.z" s22.result
    ++ s23.checks ++ okEmptyChecks "MEM15 setup set group user.shared" s23.result
    ++ s24.checks ++ okEmptyChecks "MEM15 setup set ownerread user.val" s24.result
    ++ s25.checks ++ okEmptyChecks "MEM15 setup set groupread user.val" s25.result
    ++ s26.checks ++ okEmptyChecks "MEM15 setup set otherread user.val" s26.result
    ++ s27.checks ++ okEmptyChecks "MEM15 setup set deny user.val" s27.result
    ++ s28.checks ++ okEmptyChecks "MEM15 setup set denyacc user.val" s28.result
    ++ s29.checks ++ okEmptyChecks "MEM15 setup set allow user.val" s29.result
    ++ [ checkEq "MEM15 setup clock binds 11" (11 : UInt64) s29.mem.clock ]
    ++ r40.checks
    ++ okXattrSizeChecks "MEM15 step 1 get user.bin size query" 4 r40.result
    ++ outHeaderChecks "MEM15 step 1 get user.bin size query" 40
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r40.result
    ++ [ checkEq "MEM15 step 1 get leaves state unchanged" stateDenied r40.mem ]
    ++ r41.checks
    ++ errorReplyChecks "MEM15 step 2 get user.bin buffer too small" .range r41.result
    ++ outHeaderChecks "MEM15 step 2 get user.bin buffer too small" 41
        Fuse.outHeaderSize r41.result
    ++ [ checkEq "MEM15 step 2 refusal leaves state unchanged" stateDenied r41.mem ]
    ++ r42.checks
    ++ okDataChecks "MEM15 step 3 get user.bin exact bytes" r42.result (fun bytes =>
        [ checkBytesEq "MEM15 step 3 get user.bin exact bytes bind [0, 1, 0, 2]"
            (bytesOf [0, 1, 0, 2]) bytes ])
    ++ outHeaderChecks "MEM15 step 3 get user.bin exact bytes" 42
        (Fuse.outHeaderSize + 4) r42.result
    ++ [ checkEq "MEM15 step 3 get leaves state unchanged" stateDenied r42.mem ]
    ++ r43.checks
    ++ okDataChecks "MEM15 step 4 get user.bin larger buffer" r43.result (fun bytes =>
        [ checkBytesEq "MEM15 step 4 get user.bin larger buffer no padding"
            (bytesOf [0, 1, 0, 2]) bytes ])
    ++ outHeaderChecks "MEM15 step 4 get user.bin larger buffer" 43
        (Fuse.outHeaderSize + 4) r43.result
    ++ [ checkEq "MEM15 step 4 get leaves state unchanged" stateDenied r43.mem ]
    ++ r44.checks
    ++ okXattrSizeChecks "MEM15 step 5 get user.empty size query" 0 r44.result
    ++ outHeaderChecks "MEM15 step 5 get user.empty size query" 44
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r44.result
    ++ r45.checks
    ++ okDataChecks "MEM15 step 6 get user.empty value" r45.result (fun bytes =>
        [ checkBytesEq "MEM15 step 6 get user.empty value binds empty"
            emptyBytes bytes ])
    ++ outHeaderChecks "MEM15 step 6 get user.empty value" 45 Fuse.outHeaderSize
        r45.result
    ++ [ checkEq "MEM15 step 6 get leaves state unchanged" stateDenied r45.mem ]
    ++ r46.checks
    ++ okXattrSizeChecks "MEM15 step 7 get user.z size query" 1 r46.result
    ++ outHeaderChecks "MEM15 step 7 get user.z size query" 46
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r46.result
    ++ r47.checks
    ++ errorReplyChecks "MEM15 step 8 get absent user.absent nodata" .nodata r47.result
    ++ outHeaderChecks "MEM15 step 8 get absent user.absent nodata" 47
        Fuse.outHeaderSize r47.result
    ++ [ checkEq "MEM15 step 8 refusal leaves state unchanged" stateDenied r47.mem ]
    ++ r48.checks
    ++ errorReplyChecks "MEM15 step 9 get absent with buffer nodata" .nodata r48.result
    ++ outHeaderChecks "MEM15 step 9 get absent with buffer nodata" 48
        Fuse.outHeaderSize r48.result
    ++ [ checkEq "MEM15 step 9 refusal leaves state unchanged" stateDenied r48.mem ]
    ++ errorReplyChecks "MEM15 step 10 get empty name inval" .inval q49
    ++ outHeaderChecks "MEM15 step 10 get empty name inval" 49 Fuse.outHeaderSize q49
    ++ [ checkEq "MEM15 step 10 refusal leaves state unchanged" stateDenied m49 ]
    ++ errorReplyChecks "MEM15 step 11 get NUL name inval" .inval q50
    ++ outHeaderChecks "MEM15 step 11 get NUL name inval" 50 Fuse.outHeaderSize q50
    ++ [ checkEq "MEM15 step 11 refusal leaves state unchanged" m49 m50 ]
    ++ r51.checks
    ++ errorReplyChecks "MEM15 step 12 get 256-byte name nametoolong" .nametoolong
        r51.result
    ++ outHeaderChecks "MEM15 step 12 get 256-byte name nametoolong" 51
        Fuse.outHeaderSize r51.result
    ++ [ checkEq "MEM15 step 12 refusal leaves state unchanged" stateDenied r51.mem ]
    ++ r52.checks
    ++ errorReplyChecks "MEM15 step 13 get 255-byte absent name nodata" .nodata
        r52.result
    ++ outHeaderChecks "MEM15 step 13 get 255-byte absent name nodata" 52
        Fuse.outHeaderSize r52.result
    ++ [ checkEq "MEM15 step 13 refusal leaves state unchanged" stateDenied r52.mem ]
    ++ r53.checks
    ++ okXattrSizeChecks "MEM15 step 14 get shared attr size query" 1 r53.result
    ++ outHeaderChecks "MEM15 step 14 get shared attr size query" 53
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r53.result
    ++ [ checkEq "MEM15 step 14 get leaves state unchanged" stateDenied r53.mem ]
    ++ r54.checks
    ++ okDataChecks "MEM15 step 15 get shared attr value" r54.result (fun bytes =>
        [ checkBytesEq "MEM15 step 15 get shared attr binds [5]" (bytesOf [5]) bytes ])
    ++ outHeaderChecks "MEM15 step 15 get shared attr value" 54 (Fuse.outHeaderSize + 1)
        r54.result
    ++ [ checkEq "MEM15 step 15 get leaves state unchanged" stateDenied r54.mem ]
    ++ r55.checks
    ++ okEntryChecks "MEM15 step 16 lookup g2 shares node" r55.result (fun entry =>
        [ checkEq "MEM15 step 16 lookup g2 nodeid binds 4" (4 : UInt64) entry.nodeid ])
    ++ outHeaderChecks "MEM15 step 16 lookup g2 shares node" 55
        (Fuse.outHeaderSize + Fuse.entryOutSize) r55.result
    ++ [ checkEq "MEM15 step 16 lookup leaves state unchanged" stateDenied r55.mem
       , checkEq "MEM15 step 16 g path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? r55.mem ["data", "g"])
       , checkEq "MEM15 step 16 g2 path binds shared node" (some (4 : NodeId))
           (Fuse.Mem.nodeId? r55.mem ["data", "g2"]) ]
    ++ r56.checks
    ++ okDataChecks "MEM15 step 17 get shared via g2 lookup" r56.result (fun bytes =>
        [ checkBytesEq "MEM15 step 17 get shared via g2 lookup binds [5]"
            (bytesOf [5]) bytes ])
    ++ outHeaderChecks "MEM15 step 17 get shared via g2 lookup" 56
        (Fuse.outHeaderSize + 1) r56.result
    ++ r57.checks
    ++ okDataChecks "MEM15 step 18 ownerread owner allowed" r57.result (fun bytes =>
        [ checkBytesEq "MEM15 step 18 ownerread owner binds [11]"
            (bytesOf [11]) bytes ])
    ++ outHeaderChecks "MEM15 step 18 ownerread owner allowed" 57
        (Fuse.outHeaderSize + 1) r57.result
    ++ r58.checks
    ++ errorReplyChecks "MEM15 step 19 ownerread group refuses acces" .acces r58.result
    ++ outHeaderChecks "MEM15 step 19 ownerread group refuses acces" 58
        Fuse.outHeaderSize r58.result
    ++ [ checkEq "MEM15 step 19 refusal leaves state unchanged" stateDenied r58.mem ]
    ++ r59.checks
    ++ errorReplyChecks "MEM15 step 20 ownerread other refuses acces" .acces r59.result
    ++ outHeaderChecks "MEM15 step 20 ownerread other refuses acces" 59
        Fuse.outHeaderSize r59.result
    ++ [ checkEq "MEM15 step 20 refusal leaves state unchanged" stateDenied r59.mem ]
    ++ r60.checks
    ++ okDataChecks "MEM15 step 21 groupread group allowed" r60.result (fun bytes =>
        [ checkBytesEq "MEM15 step 21 groupread group binds [22]"
            (bytesOf [22]) bytes ])
    ++ outHeaderChecks "MEM15 step 21 groupread group allowed" 60
        (Fuse.outHeaderSize + 1) r60.result
    ++ r61.checks
    ++ errorReplyChecks "MEM15 step 22 groupread owner refuses acces" .acces
        r61.result
    ++ outHeaderChecks "MEM15 step 22 groupread owner refuses acces" 61
        Fuse.outHeaderSize r61.result
    ++ [ checkEq "MEM15 step 22 refusal leaves state unchanged" stateDenied r61.mem ]
    ++ r62.checks
    ++ errorReplyChecks "MEM15 step 23 groupread other refuses acces" .acces
        r62.result
    ++ outHeaderChecks "MEM15 step 23 groupread other refuses acces" 62
        Fuse.outHeaderSize r62.result
    ++ [ checkEq "MEM15 step 23 refusal leaves state unchanged" stateDenied r62.mem ]
    ++ r63.checks
    ++ okDataChecks "MEM15 step 24 otherread other allowed" r63.result (fun bytes =>
        [ checkBytesEq "MEM15 step 24 otherread other binds [33]"
            (bytesOf [33]) bytes ])
    ++ outHeaderChecks "MEM15 step 24 otherread other allowed" 63
        (Fuse.outHeaderSize + 1) r63.result
    ++ r64.checks
    ++ errorReplyChecks "MEM15 step 25 otherread owner refuses acces" .acces
        r64.result
    ++ outHeaderChecks "MEM15 step 25 otherread owner refuses acces" 64
        Fuse.outHeaderSize r64.result
    ++ [ checkEq "MEM15 step 25 refusal leaves state unchanged" stateDenied r64.mem ]
    ++ r65.checks
    ++ errorReplyChecks "MEM15 step 26 otherread group refuses acces" .acces
        r65.result
    ++ outHeaderChecks "MEM15 step 26 otherread group refuses acces" 65
        Fuse.outHeaderSize r65.result
    ++ [ checkEq "MEM15 step 26 refusal leaves state unchanged" stateDenied r65.mem ]
    ++ r66.checks
    ++ errorReplyChecks "MEM15 step 27 deny refuses perm" .perm r66.result
    ++ outHeaderChecks "MEM15 step 27 deny refuses perm" 66 Fuse.outHeaderSize r66.result
    ++ [ checkEq "MEM15 step 27 refusal leaves state unchanged" stateDenied r66.mem ]
    ++ r67.checks
    ++ errorReplyChecks "MEM15 step 28 denyacc refuses acces" .acces r67.result
    ++ outHeaderChecks "MEM15 step 28 denyacc refuses acces" 67 Fuse.outHeaderSize
        r67.result
    ++ [ checkEq "MEM15 step 28 refusal leaves state unchanged" stateDenied r67.mem ]
    ++ r68.checks
    ++ okDataChecks "MEM15 step 29 allow owner allowed" r68.result (fun bytes =>
        [ checkBytesEq "MEM15 step 29 allow owner binds [66]" (bytesOf [66]) bytes ])
    ++ outHeaderChecks "MEM15 step 29 allow owner allowed" 68 (Fuse.outHeaderSize + 1)
        r68.result
    ++ r69.checks
    ++ okDataChecks "MEM15 step 30 allow group allowed" r69.result (fun bytes =>
        [ checkBytesEq "MEM15 step 30 allow group binds [66]" (bytesOf [66]) bytes ])
    ++ outHeaderChecks "MEM15 step 30 allow group allowed" 69 (Fuse.outHeaderSize + 1)
        r69.result
    ++ r70.checks
    ++ okDataChecks "MEM15 step 31 allow other allowed" r70.result (fun bytes =>
        [ checkBytesEq "MEM15 step 31 allow other binds [66]" (bytesOf [66]) bytes ])
    ++ outHeaderChecks "MEM15 step 31 allow other allowed" 70 (Fuse.outHeaderSize + 1)
        r70.result
    ++ r71.checks
    ++ errorReplyChecks "MEM15 step 32 metadata get nodata" .nodata r71.result
    ++ outHeaderChecks "MEM15 step 32 metadata get nodata" 71 Fuse.outHeaderSize
        r71.result
    ++ [ checkEq "MEM15 step 32 refusal leaves state unchanged" stateDenied r71.mem ]
    ++ errorReplyChecks "MEM15 step 33 metadata invalid name inval" .inval q72
    ++ outHeaderChecks "MEM15 step 33 metadata invalid name inval" 72 Fuse.outHeaderSize
        q72
    ++ [ checkEq "MEM15 step 33 refusal leaves state unchanged" stateDenied m72 ]
    ++ r73.checks
    ++ errorReplyChecks "MEM15 step 34 metadata policy deny perm" .perm r73.result
    ++ outHeaderChecks "MEM15 step 34 metadata policy deny perm" 73 Fuse.outHeaderSize
        r73.result
    ++ [ checkEq "MEM15 step 34 refusal leaves state unchanged" stateMetaDeny r73.mem ]
    ++ r74.checks
    ++ errorReplyChecks "MEM15 step 35 unbound nodeid noent" .noent r74.result
    ++ outHeaderChecks "MEM15 step 35 unbound nodeid noent" 74 Fuse.outHeaderSize
        r74.result
    ++ [ checkEq "MEM15 step 35 refusal leaves state unchanged" stateDenied r74.mem ]
    ++ r75.checks
    ++ errorReplyChecks "MEM15 step 36 removed binding noent" .noent r75.result
    ++ outHeaderChecks "MEM15 step 36 removed binding noent" 75 Fuse.outHeaderSize
        r75.result
    ++ [ checkEq "MEM15 step 36 refusal leaves state unchanged" stateDenied r75.mem ]
    ++ [ checkEq "MEM15 snapshot A installed generation 3" (some (3 : UInt64))
           ((Fuse.Mem.snapshotFor? stateSnap scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "MEM15 snapshot A binds ofState value" (some snapA)
           (Fuse.Mem.snapshotFor? stateSnap scopeA) ]
    ++ r80.checks
    ++ okEmptyChecks "MEM15 step 37 live set user.snap" r80.result
    ++ outHeaderChecks "MEM15 step 37 live set user.snap" 80 Fuse.outHeaderSize
        r80.result
    ++ [ checkEq "MEM15 step 37 clock binds 12" (12 : UInt64) r80.mem.clock
       , checkEq "MEM15 step 37 snapshots unchanged" stateSnap.snapshots
           r80.mem.snapshots ]
    ++ xattrStoredChecks "MEM15 step 37 f" r80.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 12, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r81.checks
    ++ errorReplyChecks "MEM15 step 38 snapshot scope A hides user.snap" .nodata
        r81.result
    ++ outHeaderChecks "MEM15 step 38 snapshot scope A hides user.snap" 81
        Fuse.outHeaderSize r81.result
    ++ [ checkEq "MEM15 step 38 get leaves state unchanged" r80.mem r81.mem ]
    ++ r82.checks
    ++ okDataChecks "MEM15 step 39 snapshot scope A keeps user.bin" r82.result
        (fun bytes =>
          [ checkBytesEq "MEM15 step 39 snapshot scope A keeps user.bin bytes"
              (bytesOf [0, 1, 0, 2]) bytes ])
    ++ outHeaderChecks "MEM15 step 39 snapshot scope A keeps user.bin" 82
        (Fuse.outHeaderSize + 4) r82.result
    ++ [ checkEq "MEM15 step 39 get leaves state unchanged" r80.mem r82.mem ]
    ++ r83.checks
    ++ okDataChecks "MEM15 step 40 live scope B sees user.snap" r83.result
        (fun bytes =>
          [ checkBytesEq "MEM15 step 40 live scope B sees user.snap [1]"
              (bytesOf [1]) bytes ])
    ++ outHeaderChecks "MEM15 step 40 live scope B sees user.snap" 83
        (Fuse.outHeaderSize + 1) r83.result
    ++ [ checkEq "MEM15 step 40 get leaves state unchanged" r80.mem r83.mem
       , checkEq "MEM15 step 40 snapshot A preserved" (some snapA)
           (Fuse.Mem.snapshotFor? r83.mem scopeA) ]
  { name := "MEM15", cases := cases }

-- MEM16 -----------------------------------------------------------------------------------------

def mem16Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let emptyBytes : ByteArray := ByteArray.mk #[]
  let nul : ByteArray := ByteArray.mk #[(0 : UInt8)]
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let emptyAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let emptyContent : VirtualContent := { version := 1, data := bytesOf [0] }
  let gAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let gContent : VirtualContent := { version := 1, data := bytesOf [7] }
  let ownerreadAttr : NodeAttr :=
    { ino := 30, size := 1, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let ownerreadContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let groupreadAttr : NodeAttr :=
    { ino := 31, size := 1, mode := 0o060, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let groupreadContent : VirtualContent := { version := 1, data := bytesOf [2] }
  let otherreadAttr : NodeAttr :=
    { ino := 32, size := 1, mode := 0o006, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let otherreadContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let denyAttr : NodeAttr :=
    { ino := 33, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let denyContent : VirtualContent := { version := 1, data := bytesOf [4] }
  let denyaccAttr : NodeAttr :=
    { ino := 34, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let denyaccContent : VirtualContent := { version := 1, data := bytesOf [5] }
  let allowAttr : NodeAttr :=
    { ino := 35, size := 1, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let allowContent : VirtualContent := { version := 1, data := bytesOf [6] }
  let removedAttr : NodeAttr :=
    { ino := 36, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 19, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [8] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "empty"], kind := .virtual emptyContent, attr := emptyAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .mode, writable := true }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "ownerread"], kind := .virtual ownerreadContent,
        attr := ownerreadAttr, openPolicy := .mode, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "groupread"], kind := .virtual groupreadContent,
        attr := groupreadAttr, openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "otherread"], kind := .virtual otherreadContent,
        attr := otherreadAttr, openPolicy := .mode, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "deny"], kind := .virtual denyContent, attr := denyAttr,
        openPolicy := .allow, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "denyacc"], kind := .virtual denyaccContent,
        attr := denyaccAttr, openPolicy := .allow, writable := true }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "allow"], kind := .virtual allowContent, attr := allowAttr,
        openPolicy := .allow, writable := true }
    let s11 := Fuse.Mem.putBaseEntry s10
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s11 scopeA ["data"] metaRec
  let linkRequest (unique nodeid oldnodeid : UInt64) (cu cg : UInt32)
      (name : ByteArray) : Request :=
    { header := memHeader unique nodeid cu cg,
      body := RequestBody.link { oldnodeid := oldnodeid } name }
  let setRequest (unique nodeid : UInt64) (cu cg : UInt32) (name value : ByteArray) :
      Request :=
    xattrSetRequest unique nodeid cu cg
      { size := UInt32.ofNat value.size, flags := 0, setxattrFlags := 0,
        padding := 0 } name value
  let initRun := driveInit (initRequest 1)
  let l2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let l3 := driveRequest l2.session l2.mem (lookupRequest 3 2 uid gid "f")
  let l4 := driveRequest l3.session l3.mem (lookupRequest 4 2 uid gid "empty")
  let l5 := driveRequest l4.session l4.mem (lookupRequest 5 2 uid gid "g")
  let l6 := driveRequest l5.session l5.mem
    (linkRequest 6 2 5 uid gid "g2".toUTF8)
  let l7 := driveRequest l6.session l6.mem (lookupRequest 7 2 uid gid "ownerread")
  let l8 := driveRequest l7.session l7.mem (lookupRequest 8 2 uid gid "groupread")
  let l9 := driveRequest l8.session l8.mem (lookupRequest 9 2 uid gid "otherread")
  let l10 := driveRequest l9.session l9.mem (lookupRequest 10 2 uid gid "deny")
  let l11 := driveRequest l10.session l10.mem (lookupRequest 11 2 uid gid "denyacc")
  let l12 := driveRequest l11.session l11.mem (lookupRequest 12 2 uid gid "allow")
  let l13 := driveRequest l12.session l12.mem
    (lookupRequest 13 2 uid gid ".metadata.json")
  let l14 := driveRequest l13.session l13.mem (lookupRequest 14 2 uid gid "removed")
  let l15 := driveRequest l14.session l14.mem
    (unlinkRequest 15 2 uid gid "removed".toUTF8)
  let a255 : ByteArray := ByteArray.mk (Array.replicate 255 (UInt8.ofNat 97))
  let ffName : ByteArray := bytesOf [255]
  let s20 := driveRequest l15.session l15.mem
    (setRequest 20 3 uid gid a255 (bytesOf [5]))
  let s21 := driveRequest s20.session s20.mem
    (setRequest 21 3 uid gid "user.z".toUTF8 (bytesOf [1]))
  let s22 := driveRequest s21.session s21.mem
    (setRequest 22 3 uid gid "user.a".toUTF8 (bytesOf [2]))
  let s23 := driveRequest s22.session s22.mem
    (setRequest 23 3 uid gid "user.ab".toUTF8 (bytesOf [3]))
  let s24 := driveRequest s23.session s23.mem
    (setRequest 24 3 uid gid "user.e".toUTF8 emptyBytes)
  let s25 := driveRequest s24.session s24.mem
    (setRequest 25 3 uid gid ffName (bytesOf [4]))
  let s26 := driveRequest s25.session s25.mem
    (setRequest 26 5 uid gid "user.g".toUTF8 (bytesOf [5]))
  let s27 := driveRequest s26.session s26.mem
    (setRequest 27 6 uid gid "user.val".toUTF8 (bytesOf [11]))
  let s28 := driveRequest s27.session s27.mem
    (setRequest 28 7 groupUid gid "user.val".toUTF8 (bytesOf [22]))
  let s29 := driveRequest s28.session s28.mem
    (setRequest 29 8 groupUid otherGid "user.val".toUTF8 (bytesOf [33]))
  let s30 := driveRequest s29.session s29.mem
    (setRequest 30 9 uid gid "user.val".toUTF8 (bytesOf [44]))
  let s31 := driveRequest s30.session s30.mem
    (setRequest 31 10 uid gid "user.val".toUTF8 (bytesOf [55]))
  let s32 := driveRequest s31.session s31.mem
    (setRequest 32 11 uid gid "user.val".toUTF8 (bytesOf [66]))
  let stateDenied :=
    Fuse.Mem.putPolicy
      (Fuse.Mem.putPolicy s32.mem ["data", "deny"] (.deny .perm))
      ["data", "denyacc"] (.deny .acces)
  let sortedNames : List ByteArray :=
    [a255, "user.a".toUTF8, "user.ab".toUTF8, "user.e".toUTF8, "user.z".toUTF8,
      ffName]
  let sortedNamesB : List ByteArray :=
    [a255, "user.a".toUTF8, "user.ab".toUTF8, "user.e".toUTF8, "user.snap".toUTF8,
      "user.z".toUTF8, ffName]
  let expectedPayload : ByteArray := concatNulTerminated sortedNames
  let expectedPayloadB : ByteArray := concatNulTerminated sortedNamesB
  let valPayload : ByteArray := concatNulTerminated ["user.val".toUTF8]
  let r40 := driveRequest s32.session stateDenied (xattrListRequest 40 3 uid gid 0)
  let r41 := driveRequest r40.session stateDenied (xattrListRequest 41 3 uid gid 286)
  let r42 := driveRequest r41.session stateDenied (xattrListRequest 42 3 uid gid 287)
  let r43 := driveRequest r42.session stateDenied (xattrListRequest 43 3 uid gid 295)
  let r44 := driveRequest r43.session stateDenied (xattrListRequest 44 4 uid gid 0)
  let r45 := driveRequest r44.session stateDenied (xattrListRequest 45 4 uid gid 8)
  let r46 := driveRequest r45.session stateDenied (lookupRequest 46 2 uid gid "g2")
  let r47 := driveRequest r46.session stateDenied (xattrListRequest 47 5 uid gid 0)
  let r48 := driveRequest r47.session stateDenied (xattrListRequest 48 5 uid gid 7)
  let r49 := driveRequest r48.session stateDenied (xattrListRequest 49 6 uid gid 0)
  let r50 := driveRequest r49.session stateDenied (xattrListRequest 50 6 uid gid 9)
  let r51 := driveRequest r50.session stateDenied
    (xattrListRequest 51 6 groupUid gid 0)
  let r52 := driveRequest r51.session stateDenied
    (xattrListRequest 52 6 groupUid otherGid 0)
  let r53 := driveRequest r52.session stateDenied
    (xattrListRequest 53 7 groupUid gid 0)
  let r54 := driveRequest r53.session stateDenied
    (xattrListRequest 54 7 uid gid 0)
  let r55 := driveRequest r54.session stateDenied
    (xattrListRequest 55 7 groupUid otherGid 0)
  let r56 := driveRequest r55.session stateDenied
    (xattrListRequest 56 8 groupUid otherGid 0)
  let r57 := driveRequest r56.session stateDenied
    (xattrListRequest 57 8 uid gid 0)
  let r58 := driveRequest r57.session stateDenied
    (xattrListRequest 58 8 groupUid gid 0)
  let r59 := driveRequest r58.session stateDenied
    (xattrListRequest 59 9 uid gid 0)
  let r60 := driveRequest r59.session stateDenied
    (xattrListRequest 60 10 uid gid 0)
  let r61 := driveRequest r60.session stateDenied
    (xattrListRequest 61 11 groupUid otherGid 0)
  let r62 := driveRequest r61.session stateDenied
    (xattrListRequest 62 12 uid gid 0)
  let r63 := driveRequest r62.session stateDenied
    (xattrListRequest 63 12 uid gid 8)
  let stateMetaDeny := Fuse.Mem.putPolicy stateDenied ["data", ".metadata.json"]
    (.deny .perm)
  let r64 := driveRequest r63.session stateMetaDeny
    (xattrListRequest 64 12 uid gid 0)
  let r65 := driveRequest r64.session stateDenied
    (xattrListRequest 65 999 uid gid 0)
  let r66 := driveRequest r65.session stateDenied
    (xattrListRequest 66 13 uid gid 0)
  let snapA := Fuse.Provider.Snapshot.ofState r66.mem.provider scopeA 3
  let stateSnap := Fuse.Mem.installSnapshot r66.mem snapA
  let r70 := driveRequest r66.session stateSnap
    (setRequest 70 3 uid gid "user.snap".toUTF8 (bytesOf [1]))
  let r71 := driveRequest r70.session r70.mem
    (xattrListRequest 71 3 uid gid 0)
  let r72 := driveRequest r71.session r70.mem
    (xattrListRequest 72 3 uid gid 287)
  let r73 := driveRequest r72.session r70.mem
    (xattrListRequest 73 3 scopeB.uid scopeB.gid 0)
  let r74 := driveRequest r73.session r70.mem
    (xattrListRequest 74 3 scopeB.uid scopeB.gid 297)
  let cases : List CheckCase :=
    [ checkEq "MEM16 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf l2.result)
    , checkEq "MEM16 setup g nodeid binds 5" (5 : UInt64) (entryNodeIdOf l5.result)
    , checkEq "MEM16 setup nextNodeId binds 14" (14 : NodeId) l15.mem.nextNodeId ]
    ++ initRun.checks ++ l2.checks ++ l3.checks ++ l4.checks ++ l5.checks
    ++ l6.checks ++ l7.checks ++ l8.checks ++ l9.checks ++ l10.checks
    ++ l11.checks ++ l12.checks ++ l13.checks ++ l14.checks ++ l15.checks
    ++ s20.checks ++ okEmptyChecks "MEM16 setup set 255-byte name" s20.result
    ++ s21.checks ++ okEmptyChecks "MEM16 setup set user.z" s21.result
    ++ s22.checks ++ okEmptyChecks "MEM16 setup set user.a" s22.result
    ++ s23.checks ++ okEmptyChecks "MEM16 setup set user.ab" s23.result
    ++ s24.checks ++ okEmptyChecks "MEM16 setup set user.e" s24.result
    ++ s25.checks ++ okEmptyChecks "MEM16 setup set non-UTF-8 name" s25.result
    ++ s26.checks ++ okEmptyChecks "MEM16 setup set group user.g" s26.result
    ++ s27.checks ++ okEmptyChecks "MEM16 setup set ownerread user.val" s27.result
    ++ s28.checks ++ okEmptyChecks "MEM16 setup set groupread user.val" s28.result
    ++ s29.checks ++ okEmptyChecks "MEM16 setup set otherread user.val" s29.result
    ++ s30.checks ++ okEmptyChecks "MEM16 setup set deny user.val" s30.result
    ++ s31.checks ++ okEmptyChecks "MEM16 setup set denyacc user.val" s31.result
    ++ s32.checks ++ okEmptyChecks "MEM16 setup set allow user.val" s32.result
    ++ [ checkEq "MEM16 setup clock binds 14" (14 : UInt64) s32.mem.clock ]
    ++ r40.checks
    ++ okXattrSizeChecks "MEM16 step 1 list size total" 287 r40.result
    ++ outHeaderChecks "MEM16 step 1 list size total" 40
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r40.result
    ++ [ checkEq "MEM16 step 1 list leaves state unchanged" stateDenied r40.mem ]
    ++ r41.checks
    ++ errorReplyChecks "MEM16 step 2 list buffer too small" .range r41.result
    ++ outHeaderChecks "MEM16 step 2 list buffer too small" 41 Fuse.outHeaderSize
        r41.result
    ++ [ checkEq "MEM16 step 2 refusal leaves state unchanged" stateDenied r41.mem ]
    ++ r42.checks
    ++ okDataChecks "MEM16 step 3 list sorted payload" r42.result (fun payload =>
        [ checkBytesEq "MEM16 step 3 list payload binds sorted names"
            expectedPayload payload
        , checkEq "MEM16 step 3 list payload splits into sorted names"
            (sortedNames.map (fun b => b.toList)) (splitNulBytes payload)
        , checkEq "MEM16 step 3 payload length binds names and NULs" (287 : Nat)
            payload.size ])
    ++ outHeaderChecks "MEM16 step 3 list sorted payload" 42
        (Fuse.outHeaderSize + 287) r42.result
    ++ [ checkEq "MEM16 step 3 list leaves state unchanged" stateDenied r42.mem ]
    ++ r43.checks
    ++ okDataChecks "MEM16 step 4 list larger buffer" r43.result (fun payload =>
        [ checkBytesEq "MEM16 step 4 list larger buffer no padding"
            expectedPayload payload ])
    ++ outHeaderChecks "MEM16 step 4 list larger buffer" 43
        (Fuse.outHeaderSize + 287) r43.result
    ++ [ checkEq "MEM16 step 4 list leaves state unchanged" stateDenied r43.mem ]
    ++ r44.checks
    ++ okXattrSizeChecks "MEM16 step 5 empty entry list size query" 0 r44.result
    ++ outHeaderChecks "MEM16 step 5 empty entry list size query" 44
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r44.result
    ++ r45.checks
    ++ okDataChecks "MEM16 step 6 empty entry list payload" r45.result (fun bytes =>
        [ checkBytesEq "MEM16 step 6 empty entry list payload bind empty"
            emptyBytes bytes ])
    ++ outHeaderChecks "MEM16 step 6 empty entry list payload" 45 Fuse.outHeaderSize
        r45.result
    ++ [ checkEq "MEM16 step 6 list leaves state unchanged" stateDenied r45.mem ]
    ++ r46.checks
    ++ okEntryChecks "MEM16 step 7 lookup g2 shares node" r46.result (fun entry =>
        [ checkEq "MEM16 step 7 lookup g2 nodeid binds 5" (5 : UInt64) entry.nodeid ])
    ++ outHeaderChecks "MEM16 step 7 lookup g2 shares node" 46
        (Fuse.outHeaderSize + Fuse.entryOutSize) r46.result
    ++ [ checkEq "MEM16 step 7 lookup leaves state unchanged" stateDenied r46.mem
       , checkEq "MEM16 step 7 g path binds shared node" (some (5 : NodeId))
           (Fuse.Mem.nodeId? r46.mem ["data", "g"])
       , checkEq "MEM16 step 7 g2 path binds shared node" (some (5 : NodeId))
           (Fuse.Mem.nodeId? r46.mem ["data", "g2"]) ]
    ++ r47.checks
    ++ okXattrSizeChecks "MEM16 step 8 linked pair list size query" 7 r47.result
    ++ outHeaderChecks "MEM16 step 8 linked pair list size query" 47
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r47.result
    ++ r48.checks
    ++ okDataChecks "MEM16 step 9 linked pair list payload" r48.result (fun payload =>
        [ checkBytesEq "MEM16 step 9 linked pair list binds user.g and NUL"
            ("user.g".toUTF8.append nul) payload ])
    ++ outHeaderChecks "MEM16 step 9 linked pair list payload" 48
        (Fuse.outHeaderSize + 7) r48.result
    ++ [ checkEq "MEM16 step 9 list leaves state unchanged" stateDenied r48.mem ]
    ++ r49.checks
    ++ okXattrSizeChecks "MEM16 step 10 ownerread owner list size query" 9 r49.result
    ++ outHeaderChecks "MEM16 step 10 ownerread owner list size query" 49
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r49.result
    ++ r50.checks
    ++ okDataChecks "MEM16 step 11 ownerread owner list payload" r50.result
        (fun payload =>
          [ checkBytesEq "MEM16 step 11 ownerread owner payload binds user.val"
              valPayload payload ])
    ++ outHeaderChecks "MEM16 step 11 ownerread owner list payload" 50
        (Fuse.outHeaderSize + 9) r50.result
    ++ [ checkEq "MEM16 step 11 list leaves state unchanged" stateDenied r50.mem ]
    ++ r51.checks
    ++ errorReplyChecks "MEM16 step 12 ownerread group refuses acces" .acces r51.result
    ++ outHeaderChecks "MEM16 step 12 ownerread group refuses acces" 51
        Fuse.outHeaderSize r51.result
    ++ [ checkEq "MEM16 step 12 refusal leaves state unchanged" stateDenied r51.mem ]
    ++ r52.checks
    ++ errorReplyChecks "MEM16 step 13 ownerread other refuses acces" .acces r52.result
    ++ outHeaderChecks "MEM16 step 13 ownerread other refuses acces" 52
        Fuse.outHeaderSize r52.result
    ++ [ checkEq "MEM16 step 13 refusal leaves state unchanged" stateDenied r52.mem ]
    ++ r53.checks
    ++ okXattrSizeChecks "MEM16 step 14 groupread group list size query" 9
        r53.result
    ++ outHeaderChecks "MEM16 step 14 groupread group list size query" 53
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r53.result
    ++ r54.checks
    ++ errorReplyChecks "MEM16 step 15 groupread owner refuses acces" .acces r54.result
    ++ outHeaderChecks "MEM16 step 15 groupread owner refuses acces" 54
        Fuse.outHeaderSize r54.result
    ++ [ checkEq "MEM16 step 15 refusal leaves state unchanged" stateDenied r54.mem ]
    ++ r55.checks
    ++ errorReplyChecks "MEM16 step 16 groupread other refuses acces" .acces r55.result
    ++ outHeaderChecks "MEM16 step 16 groupread other refuses acces" 55
        Fuse.outHeaderSize r55.result
    ++ [ checkEq "MEM16 step 16 refusal leaves state unchanged" stateDenied r55.mem ]
    ++ r56.checks
    ++ okXattrSizeChecks "MEM16 step 17 otherread other list size query" 9
        r56.result
    ++ outHeaderChecks "MEM16 step 17 otherread other list size query" 56
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r56.result
    ++ r57.checks
    ++ errorReplyChecks "MEM16 step 18 otherread owner refuses acces" .acces r57.result
    ++ outHeaderChecks "MEM16 step 18 otherread owner refuses acces" 57
        Fuse.outHeaderSize r57.result
    ++ [ checkEq "MEM16 step 18 refusal leaves state unchanged" stateDenied r57.mem ]
    ++ r58.checks
    ++ errorReplyChecks "MEM16 step 19 otherread group refuses acces" .acces r58.result
    ++ outHeaderChecks "MEM16 step 19 otherread group refuses acces" 58
        Fuse.outHeaderSize r58.result
    ++ [ checkEq "MEM16 step 19 refusal leaves state unchanged" stateDenied r58.mem ]
    ++ r59.checks
    ++ errorReplyChecks "MEM16 step 20 deny refuses perm" .perm r59.result
    ++ outHeaderChecks "MEM16 step 20 deny refuses perm" 59 Fuse.outHeaderSize
        r59.result
    ++ [ checkEq "MEM16 step 20 refusal leaves state unchanged" stateDenied r59.mem ]
    ++ r60.checks
    ++ errorReplyChecks "MEM16 step 21 denyacc refuses acces" .acces r60.result
    ++ outHeaderChecks "MEM16 step 21 denyacc refuses acces" 60 Fuse.outHeaderSize
        r60.result
    ++ [ checkEq "MEM16 step 21 refusal leaves state unchanged" stateDenied r60.mem ]
    ++ r61.checks
    ++ okXattrSizeChecks "MEM16 step 22 allow other list size query" 9 r61.result
    ++ outHeaderChecks "MEM16 step 22 allow other list size query" 61
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r61.result
    ++ r62.checks
    ++ okXattrSizeChecks "MEM16 step 23 metadata list size query" 0 r62.result
    ++ outHeaderChecks "MEM16 step 23 metadata list size query" 62
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r62.result
    ++ r63.checks
    ++ okDataChecks "MEM16 step 24 metadata list payload" r63.result (fun bytes =>
        [ checkBytesEq "MEM16 step 24 metadata list payload binds empty"
            emptyBytes bytes ])
    ++ outHeaderChecks "MEM16 step 24 metadata list payload" 63 Fuse.outHeaderSize
        r63.result
    ++ [ checkEq "MEM16 step 24 list leaves state unchanged" stateDenied r63.mem ]
    ++ r64.checks
    ++ errorReplyChecks "MEM16 step 25 metadata policy deny perm" .perm r64.result
    ++ outHeaderChecks "MEM16 step 25 metadata policy deny perm" 64 Fuse.outHeaderSize
        r64.result
    ++ [ checkEq "MEM16 step 25 refusal leaves state unchanged" stateMetaDeny r64.mem ]
    ++ r65.checks
    ++ errorReplyChecks "MEM16 step 26 unbound nodeid noent" .noent r65.result
    ++ outHeaderChecks "MEM16 step 26 unbound nodeid noent" 65 Fuse.outHeaderSize
        r65.result
    ++ [ checkEq "MEM16 step 26 refusal leaves state unchanged" stateDenied r65.mem ]
    ++ r66.checks
    ++ errorReplyChecks "MEM16 step 27 removed binding noent" .noent r66.result
    ++ outHeaderChecks "MEM16 step 27 removed binding noent" 66 Fuse.outHeaderSize
        r66.result
    ++ [ checkEq "MEM16 step 27 refusal leaves state unchanged" stateDenied r66.mem ]
    ++ [ checkEq "MEM16 snapshot A installed generation 3" (some (3 : UInt64))
           ((Fuse.Mem.snapshotFor? stateSnap scopeA).map
             (fun snapshot => snapshot.generation))
       , checkEq "MEM16 snapshot A binds ofState value" (some snapA)
           (Fuse.Mem.snapshotFor? stateSnap scopeA) ]
    ++ r70.checks
    ++ okEmptyChecks "MEM16 step 28 live set user.snap" r70.result
    ++ outHeaderChecks "MEM16 step 28 live set user.snap" 70 Fuse.outHeaderSize
        r70.result
    ++ [ checkEq "MEM16 step 28 clock binds 15" (15 : UInt64) r70.mem.clock
       , checkEq "MEM16 step 28 snapshots unchanged" stateSnap.snapshots
           r70.mem.snapshots ]
    ++ xattrStoredChecks "MEM16 step 28 f" r70.mem ["data", "f"]
        (NodeKind.virtual fContent) { fAttr with ctime := 15, ctimeNsec := 0 }
        OpenPolicy.mode true
    ++ r71.checks
    ++ okXattrSizeChecks "MEM16 step 29 snapshot scope A list excludes snap" 287
        r71.result
    ++ outHeaderChecks "MEM16 step 29 snapshot scope A list excludes snap" 71
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r71.result
    ++ [ checkEq "MEM16 step 29 list leaves state unchanged" r70.mem r71.mem ]
    ++ r72.checks
    ++ okDataChecks "MEM16 step 30 snapshot scope A payload" r72.result (fun payload =>
        [ checkBytesEq "MEM16 step 30 snapshot scope A payload excludes snap"
            expectedPayload payload
        , checkEq "MEM16 step 30 scope A payload splits into pre-existing names"
            (sortedNames.map (fun b => b.toList)) (splitNulBytes payload) ])
    ++ outHeaderChecks "MEM16 step 30 snapshot scope A payload" 72
        (Fuse.outHeaderSize + 287) r72.result
    ++ [ checkEq "MEM16 step 30 list leaves state unchanged" r70.mem r72.mem ]
    ++ r73.checks
    ++ okXattrSizeChecks "MEM16 step 31 live scope B list includes snap" 297
        r73.result
    ++ outHeaderChecks "MEM16 step 31 live scope B list includes snap" 73
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) r73.result
    ++ [ checkEq "MEM16 step 31 list leaves state unchanged" r70.mem r73.mem ]
    ++ r74.checks
    ++ okDataChecks "MEM16 step 32 live scope B payload" r74.result (fun payload =>
        [ checkBytesEq "MEM16 step 32 live scope B payload includes snap"
            expectedPayloadB payload
        , checkEq "MEM16 step 32 scope B payload splits into sorted names"
            (sortedNamesB.map (fun b => b.toList)) (splitNulBytes payload) ])
    ++ outHeaderChecks "MEM16 step 32 live scope B payload" 74
        (Fuse.outHeaderSize + 297) r74.result
    ++ [ checkEq "MEM16 step 32 list leaves state unchanged" r70.mem r74.mem
       , checkEq "MEM16 step 32 snapshot A preserved" (some snapA)
           (Fuse.Mem.snapshotFor? r74.mem scopeA) ]
  { name := "MEM16", cases := cases }

-- Extended request helpers

def fsyncdirRequest (unique fh : UInt64) (uid gid flags : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .fsyncdir { fh := fh, fsyncFlags := flags, padding := 0 } }

def readdirplusRequest (unique fh offset : UInt64) (size : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := RequestBody.readdirplus
      { fh := fh, offset := offset, size := size, readFlags := 0, lockOwner := 0,
        flags := 0, padding := 0 } }

def lseekRequest (unique fh offset : UInt64) (whence : UInt32)
    (uid gid : UInt32) : Request :=
  { header := memHeader unique 0 uid gid,
    body := .lseek { fh := fh, offset := offset, whence := whence, padding := 0 } }

def statxRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (s : StatxIn) : Request :=
  { header := memHeader unique nodeid uid gid, body := .statx s }

def symlinkRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (name target : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := RequestBody.symlink name target }

def linkRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
    (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := RequestBody.link { oldnodeid := oldnodeid } name }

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

def sxTimeOf (sec : UInt64) (nsec : UInt32) : SxTime :=
  { sec := Int64.ofUInt64 sec, nsec := nsec, reserved := 0 }

def statxBasicOut (ino : UInt64) (nlink : UInt32) (uid gid : UInt32)
    (mode : UInt16) (size : UInt64) (atime mtime ctime : SxTime) : StatxOut :=
  { attrValid := 0, attrValidNsec := 0, flags := 0, spare := (0, 0),
    stat :=
      { mask := 0x7ff, blksize := 4096, attributes := 0, nlink := nlink,
        uid := uid, gid := gid, mode := mode, spare0 := 0, ino := ino, size := size,
        blocks := 0, attributesMask := 0, atime := atime,
        btime := { sec := 0, nsec := 0, reserved := 0 }, ctime := ctime,
        mtime := mtime, rdevMajor := 0, rdevMinor := 0, devMajor := 0,
        devMinor := 0 } }

def okStatxChecks (label : String) (expected : StatxOut)
    (result : Except Errno Reply) : List CheckCase :=
  match result with
  | .ok reply =>
    [ checkEq s!"{label} reply binds exact statx" (Reply.statx expected) reply ]
  | .error errno =>
    [ failCase s!"{label} statx reply"
        s!"expected statx with ino {expected.stat.ino}, observed error {repr errno}" ]

def mkDirentPlus (nodeId : UInt64) (attr : Attr) (off : UInt64)
    (direntType : UInt32) (name : ByteArray) : DirentPlus :=
  { entry :=
      { nodeid := nodeId, generation := 0, entryValid := 0, attrValid := 0,
        entryValidNsec := 0, attrValidNsec := 0, attr := attr },
    ino := nodeId, off := off, direntType := direntType, name := name }

-- MEM17 -----------------------------------------------------------------------------------------

def mem17Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 11, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fileContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "file"], kind := .virtual fileContent, attr := fileAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "file")
  let run4 := driveRequest run3.session run3.mem (opendirRequest 4 2 uid gid)
  let run5 := driveRequest run4.session run4.mem (openRequest 5 3 uid gid)
  let stateReady := run5.mem
  let f10 := driveRequest run5.session stateReady (fsyncdirRequest 10 1 uid gid 0)
  let f11 := driveRequest run5.session stateReady (fsyncdirRequest 11 1 uid gid 1)
  let f12 := driveRequest run5.session stateReady (fsyncdirRequest 12 1 uid gid 2)
  let f13 := driveRequest run5.session stateReady (fsyncdirRequest 13 1 uid gid 0x10)
  let f14 := driveRequest run5.session stateReady (fsyncdirRequest 14 1 uid gid 0x100)
  let f15 := driveRequest run5.session stateReady (fsyncdirRequest 15 99 uid gid 0)
  let f16 := driveRequest run5.session stateReady (fsyncdirRequest 16 99 uid gid 2)
  let r17 := driveRequest run5.session stateReady (releasedirRequest 17 1 uid gid)
  let stateReleased := r17.mem
  let f18 := driveRequest r17.session stateReleased (fsyncdirRequest 18 1 uid gid 0)
  let okFsyncChecks (label : String) (unique : UInt64) (run : KernelRun) : List CheckCase :=
    okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" stateReady run.mem ]
  let errFsyncChecks (label : String) (unique : UInt64) (expected : Errno)
      (run : KernelRun) : List CheckCase :=
    errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" stateReady run.mem ]
  let cases : List CheckCase :=
    [ checkEq "MEM17 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "MEM17 setup file nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "MEM17 setup directory handle binds fh 1 node 2"
        [{ fh := 1, nodeId := 2 }] run4.mem.dirHandles
    , checkEq "MEM17 setup nextDirFh binds 2" (2 : UInt64) run4.mem.nextDirFh
    , checkEq "MEM17 setup file handle binds fh 1 node 3"
        (some { fh := 1, nodeId := 3, payload := .virtual fileContent })
        (run5.mem.handles.findHandle? 1)
    , checkEq "MEM17 setup file handle nextFh binds 2" (2 : UInt64)
        run5.mem.handles.nextFh
    , checkEq "MEM17 setup clock remains 0" (0 : UInt64) stateReady.clock
    , checkEq "MEM17 inval errno encodes -22" (-22 : Int32) Errno.inval.toInt32
    , checkEq "MEM17 badf errno encodes -9" (-9 : Int32) Errno.badf.toInt32 ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ f10.checks ++ okFsyncChecks "MEM17 fsyncdir flags 0" 10 f10
    ++ f11.checks ++ okFsyncChecks "MEM17 fsyncdir flags 1" 11 f11
    ++ f12.checks ++ errFsyncChecks "MEM17 fsyncdir flags 2" 12 .inval f12
    ++ f13.checks ++ errFsyncChecks "MEM17 fsyncdir flags 0x10" 13 .inval f13
    ++ f14.checks ++ errFsyncChecks "MEM17 fsyncdir flags 0x100" 14 .inval f14
    ++ f15.checks ++ errFsyncChecks "MEM17 fsyncdir unknown handle" 15 .badf f15
    ++ f16.checks
    ++ errFsyncChecks "MEM17 fsyncdir unknown handle invalid flags" 16 .badf f16
    ++ r17.checks ++ okEmptyChecks "MEM17 releasedir" r17.result
    ++ outHeaderChecks "MEM17 releasedir" 17 Fuse.outHeaderSize r17.result
    ++ [ checkEq "MEM17 releasedir clears directory handles"
          ([] : List Fuse.Mem.DirHandle) stateReleased.dirHandles
       , checkEq "MEM17 releasedir keeps file handle fh 1"
          (some { fh := 1, nodeId := 3, payload := .virtual fileContent })
          (stateReleased.handles.findHandle? 1)
       , checkEq "MEM17 releasedir nextDirFh binds 2" (2 : UInt64)
          stateReleased.nextDirFh ]
    ++ f18.checks ++ errorReplyChecks "MEM17 fsyncdir file handle" .badf f18.result
    ++ outHeaderChecks "MEM17 fsyncdir file handle" 18 Fuse.outHeaderSize f18.result
    ++ [ checkEq "MEM17 fsyncdir file handle whole state unchanged"
          stateReleased f18.mem
       , checkEq "MEM17 fsyncdir file handle still present"
          (some { fh := 1, nodeId := 3, payload := .virtual fileContent })
          (f18.mem.handles.findHandle? 1) ]
  { name := "MEM17", cases := cases }

-- MEM18 -----------------------------------------------------------------------------------------

def mem18Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let subAttr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let fileAttr : NodeAttr :=
    { ino := 12, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fileContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "sub"], kind := .directory, attr := subAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "file"], kind := .virtual fileContent, attr := fileAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "file")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "sub")
  let run5 := driveRequest run4.session run4.mem (openRequest 5 3 uid gid)
  let run6 := driveRequest run5.session run5.mem (opendirRequest 6 2 uid gid)
  let setupState := run6.mem
  let placeholderAttr (nodeId : UInt64) : Attr :=
    { ino := nodeId, size := 0, blocks := 0, atime := 0, mtime := 0, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x8000, nlink := 0,
      uid := 0, gid := 0, rdev := 0, blksize := 4096, flags := 0 }
  let fileWireAttr : Attr :=
    { ino := 3, size := 3, blocks := 0, atime := 0, mtime := 10, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let subWireAttr : Attr :=
    { ino := 4, size := 0, blocks := 0, atime := 0, mtime := 2, ctime := 0,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x41ED, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let metaPlaceholder : DirentPlus :=
    mkDirentPlus 5 (placeholderAttr 5) 1 8 ".metadata.json".toUTF8
  let fileRecord : DirentPlus := mkDirentPlus 3 fileWireAttr 2 8 "file".toUTF8
  let subRecord : DirentPlus := mkDirentPlus 4 subWireAttr 3 4 "sub".toUTF8
  let expectedPlus : List DirentPlus := [metaPlaceholder, fileRecord, subRecord]
  let expectedDirents : List Dirent :=
    [ { ino := 5, off := 1, direntType := 8, name := ".metadata.json".toUTF8 }
    , { ino := 3, off := 2, direntType := 8, name := "file".toUTF8 }
    , { ino := 4, off := 3, direntType := 4, name := "sub".toUTF8 } ]
  let plusHeaderLen (records : List DirentPlus) : Nat :=
    Fuse.outHeaderSize +
      records.foldl (fun acc record => acc + Fuse.direntPlusSize record.name.size) 0
  let r10 := driveRequest run6.session setupState (readdirplusRequest 10 1 0 4096 uid gid)
  let rd30 := driveRequest run6.session setupState (readdirRequest 30 1 0 4096 uid gid)
  let r11 := driveRequest run6.session setupState (readdirplusRequest 11 1 0 168 uid gid)
  let r12 := driveRequest run6.session setupState (readdirplusRequest 12 1 0 167 uid gid)
  let r13 := driveRequest run6.session setupState (readdirplusRequest 13 1 0 328 uid gid)
  let r14 := driveRequest run6.session setupState (readdirplusRequest 14 1 0 327 uid gid)
  let r15 := driveRequest run6.session setupState (readdirplusRequest 15 1 0 0 uid gid)
  let r16 := driveRequest run6.session setupState (readdirplusRequest 16 1 2 4096 uid gid)
  let r17 := driveRequest run6.session setupState (readdirplusRequest 17 1 3 4096 uid gid)
  let r18 := driveRequest run6.session setupState (readdirplusRequest 18 1 5 4096 uid gid)
  let r19 := driveRequest run6.session setupState (readdirplusRequest 19 1 6 4096 uid gid)
  let r20 := driveRequest run6.session setupState (readdirplusRequest 20 99 0 4096 uid gid)
  let r21 := driveRequest run6.session setupState (readdirplusRequest 21 1 0 488 uid gid)
  let r22 := driveRequest run6.session setupState (readdirplusRequest 22 1 0 487 uid gid)
  let modifiedFile : Entry :=
    { path := ["data", "file"],
      kind := .virtual { version := 2, data := bytesOf [1, 2, 3, 4, 5] },
      attr := { fileAttr with size := 5 }, openPolicy := .mode, writable := true }
  let stateModified := Fuse.Mem.putBaseEntry setupState modifiedFile
  let r23 := driveRequest run6.session stateModified
    (readdirplusRequest 23 1 0 4096 uid gid)
  let r24 := driveRequest run6.session stateModified (releasedirRequest 24 1 uid gid)
  let stateReleased := r24.mem
  let r25 := driveRequest r24.session stateReleased
    (readdirplusRequest 25 1 0 4096 uid gid)
  let r26 := driveRequest r24.session stateReleased (opendirRequest 26 2 uid gid)
  let stateNewOpen := r26.mem
  let fileWireAttr5 : Attr := { fileWireAttr with size := 5 }
  let expectedPlusNew : List DirentPlus :=
    [ metaPlaceholder, mkDirentPlus 3 fileWireAttr5 2 8 "file".toUTF8, subRecord ]
  let r27 := driveRequest r26.session stateNewOpen
    (readdirplusRequest 27 2 0 4096 uid gid)
  let metaAttr : NodeAttr :=
    { ino := 13, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 3, mtimeNsec := 0 }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let metaState0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "meta"], kind := .directory, attr := metaAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s2 scopeA ["data", "meta"] metaRec
  let initMeta := driveInit (initRequest 1)
  let meta2 := driveRequest initMeta.session metaState0 (lookupRequest 2 1 uid gid "data")
  let meta3 := driveRequest meta2.session meta2.mem (lookupRequest 3 2 uid gid "meta")
  let meta4 := driveRequest meta3.session meta3.mem (opendirRequest 4 3 uid gid)
  let meta5 := driveRequest meta4.session meta4.mem
    (readdirplusRequest 5 1 0 4096 uid gid)
  let renderedMeta : ByteArray := Metadata.renderJson metaRec
  let metaWireAttr : Attr :=
    { ino := 4, size := UInt64.ofNat renderedMeta.size, blocks := 0, atime := 0,
      mtime := 4, ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0,
      mode := 0x8124, nlink := 1, uid := 1000, gid := 2000, rdev := 0,
      blksize := 4096, flags := 0 }
  let expectedMetaPlus : List DirentPlus :=
    [ mkDirentPlus 4 metaWireAttr 1 8 ".metadata.json".toUTF8 ]
  let h1Attr : NodeAttr :=
    { ino := 20, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 5, mtimeNsec := 0 }
  let h1Content : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let symState0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s1
      { path := ["data", "h1"], kind := .virtual h1Content, attr := h1Attr,
        openPolicy := .mode, writable := true }
  let initSym := driveInit (initRequest 1)
  let sym2 := driveRequest initSym.session symState0 (lookupRequest 2 1 uid gid "data")
  let sym3 := driveRequest sym2.session sym2.mem (lookupRequest 3 2 uid gid "h1")
  let sym4 := driveRequest sym3.session sym3.mem
    (symlinkRequest 4 2 uid gid "sym".toUTF8 "t1".toUTF8)
  let sym5 := driveRequest sym4.session sym4.mem
    (linkRequest 5 2 3 uid gid "h2".toUTF8)
  let sym6 := driveRequest sym5.session sym5.mem (opendirRequest 6 2 uid gid)
  let sym7 := driveRequest sym6.session sym6.mem
    (readdirplusRequest 7 1 0 4096 uid gid)
  let symPlaceholder : DirentPlus :=
    mkDirentPlus 5 (placeholderAttr 5) 1 8 ".metadata.json".toUTF8
  let hWireAttr : Attr :=
    { ino := 3, size := 2, blocks := 0, atime := 0, mtime := 5, ctime := 2,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0x81A4, nlink := 2,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let symWireAttr : Attr :=
    { ino := 4, size := 2, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let h1Record : DirentPlus := mkDirentPlus 3 hWireAttr 2 8 "h1".toUTF8
  let h2Record : DirentPlus := mkDirentPlus 3 hWireAttr 3 8 "h2".toUTF8
  let symRecord : DirentPlus := mkDirentPlus 4 symWireAttr 4 10 "sym".toUTF8
  let expectedSymPlus : List DirentPlus :=
    [symPlaceholder, h1Record, h2Record, symRecord]
  let cases : List CheckCase :=
    [ checkEq "MEM18 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "MEM18 setup file nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "MEM18 setup sub nodeid binds 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "MEM18 setup file handle binds fh 1 node 3"
        (some { fh := 1, nodeId := 3, payload := .virtual fileContent })
        (run5.mem.handles.findHandle? 1)
    , checkEq "MEM18 setup directory handle binds fh 1 node 2"
        [{ fh := 1, nodeId := 2 }] run6.mem.dirHandles
    , checkEq "MEM18 setup nextDirFh binds 2" (2 : UInt64) run6.mem.nextDirFh
    , checkEq "MEM18 setup nextNodeId binds 6" (6 : NodeId) setupState.nextNodeId ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks
    ++ r10.checks
    ++ okReaddirplusChecks "MEM18 readdirplus data" r10.result (fun entries =>
        [ checkEq "MEM18 readdirplus entries bind exact" expectedPlus entries ])
    ++ outHeaderChecks "MEM18 readdirplus data" 10 (plusHeaderLen expectedPlus)
        r10.result
    ++ [ checkEq "MEM18 readdirplus leaves state unchanged" setupState r10.mem ]
    ++ (match replyReaddirplus? r10.result with
        | some entries =>
          entries.map (fun record =>
            checkBool s!"MEM18 record ino binds entry nodeid and attr ino {record.off}"
              (record.ino == record.entry.nodeid && record.ino == record.entry.attr.ino))
        | none =>
          [ failCase "MEM18 readdirplus entry identity"
              "expected readdirplus entries, observed none" ])
    ++ rd30.checks
    ++ okDirectoryChecks "MEM18 readdir data" rd30.result (fun entries =>
        [ checkEq "MEM18 readdir entries bind exact" expectedDirents entries ])
    ++ outHeaderChecks "MEM18 readdir data" 30
        (Fuse.outHeaderSize +
          expectedDirents.foldl (fun acc d => acc + Fuse.direntSize d.name.size) 0)
        rd30.result
    ++ [ checkEq "MEM18 readdir leaves state unchanged" setupState rd30.mem
       , checkEq "MEM18 readdir and readdirplus bind same dirent fields"
          ((replyDirectory? rd30.result).getD [] |>.map
            (fun d => (d.ino, d.off, d.direntType, d.name.toList)))
          ((replyReaddirplus? r10.result).getD [] |>.map
            (fun p => (p.ino, p.off, p.direntType, p.name.toList))) ]
    ++ r11.checks
    ++ okReaddirplusChecks "MEM18 readdirplus exact first record" r11.result (fun entries =>
        [ checkEq "MEM18 size 168 returns metadata only" [metaPlaceholder] entries ])
    ++ outHeaderChecks "MEM18 readdirplus exact first record" 11
        (plusHeaderLen [metaPlaceholder]) r11.result
    ++ [ checkEq "MEM18 readdirplus exact first record state unchanged"
          setupState r11.mem ]
    ++ r12.checks
    ++ okReaddirplusChecks "MEM18 readdirplus one byte short" r12.result (fun entries =>
        [ checkEq "MEM18 size 167 returns empty" ([] : List DirentPlus) entries ])
    ++ outHeaderChecks "MEM18 readdirplus one byte short" 12 Fuse.outHeaderSize
        r12.result
    ++ [ checkEq "MEM18 readdirplus one byte short state unchanged" setupState r12.mem ]
    ++ r13.checks
    ++ okReaddirplusChecks "MEM18 readdirplus exact two records" r13.result (fun entries =>
        [ checkEq "MEM18 size 328 returns metadata and file"
            [metaPlaceholder, fileRecord] entries ])
    ++ outHeaderChecks "MEM18 readdirplus exact two records" 13
        (plusHeaderLen [metaPlaceholder, fileRecord]) r13.result
    ++ [ checkEq "MEM18 readdirplus exact two records state unchanged"
          setupState r13.mem ]
    ++ r14.checks
    ++ okReaddirplusChecks "MEM18 readdirplus second boundary short" r14.result
        (fun entries =>
          [ checkEq "MEM18 size 327 stops before file" [metaPlaceholder] entries ])
    ++ outHeaderChecks "MEM18 readdirplus second boundary short" 14
        (plusHeaderLen [metaPlaceholder]) r14.result
    ++ [ checkEq "MEM18 readdirplus second boundary short state unchanged"
          setupState r14.mem ]
    ++ r15.checks
    ++ okReaddirplusChecks "MEM18 readdirplus zero size" r15.result (fun entries =>
        [ checkEq "MEM18 size 0 returns empty" ([] : List DirentPlus) entries ])
    ++ outHeaderChecks "MEM18 readdirplus zero size" 15 Fuse.outHeaderSize
        r15.result
    ++ [ checkEq "MEM18 readdirplus zero size state unchanged" setupState r15.mem ]
    ++ r16.checks
    ++ okReaddirplusChecks "MEM18 readdirplus offset 2" r16.result (fun entries =>
        [ checkEq "MEM18 offset 2 drops first two entries" [subRecord] entries ])
    ++ outHeaderChecks "MEM18 readdirplus offset 2" 16 (plusHeaderLen [subRecord])
        r16.result
    ++ [ checkEq "MEM18 readdirplus offset 2 state unchanged" setupState r16.mem ]
    ++ r17.checks
    ++ okReaddirplusChecks "MEM18 readdirplus offset 3" r17.result (fun entries =>
        [ checkEq "MEM18 offset 3 returns empty" ([] : List DirentPlus) entries ])
    ++ outHeaderChecks "MEM18 readdirplus offset 3" 17 Fuse.outHeaderSize r17.result
    ++ [ checkEq "MEM18 readdirplus offset 3 state unchanged" setupState r17.mem ]
    ++ r18.checks
    ++ okReaddirplusChecks "MEM18 readdirplus offset 5" r18.result (fun entries =>
        [ checkEq "MEM18 offset 5 returns empty" ([] : List DirentPlus) entries ])
    ++ outHeaderChecks "MEM18 readdirplus offset 5" 18 Fuse.outHeaderSize r18.result
    ++ [ checkEq "MEM18 readdirplus offset 5 state unchanged" setupState r18.mem ]
    ++ r19.checks
    ++ okReaddirplusChecks "MEM18 readdirplus offset 6" r19.result (fun entries =>
        [ checkEq "MEM18 offset 6 returns empty" ([] : List DirentPlus) entries ])
    ++ outHeaderChecks "MEM18 readdirplus offset 6" 19 Fuse.outHeaderSize r19.result
    ++ [ checkEq "MEM18 readdirplus offset 6 state unchanged" setupState r19.mem ]
    ++ r20.checks
    ++ errorReplyChecks "MEM18 readdirplus unknown fh" .badf r20.result
    ++ outHeaderChecks "MEM18 readdirplus unknown fh" 20 Fuse.outHeaderSize r20.result
    ++ [ checkEq "MEM18 readdirplus unknown fh state unchanged" setupState r20.mem ]
    ++ r21.checks
    ++ okReaddirplusChecks "MEM18 readdirplus exact three records" r21.result
        (fun entries =>
          [ checkEq "MEM18 size 488 returns all records" expectedPlus entries ])
    ++ outHeaderChecks "MEM18 readdirplus exact three records" 21
        (plusHeaderLen expectedPlus) r21.result
    ++ [ checkEq "MEM18 readdirplus exact three records state unchanged"
          setupState r21.mem ]
    ++ r22.checks
    ++ okReaddirplusChecks "MEM18 readdirplus three records boundary short" r22.result
        (fun entries =>
          [ checkEq "MEM18 size 487 returns first two records"
              [metaPlaceholder, fileRecord] entries ])
    ++ outHeaderChecks "MEM18 readdirplus three records boundary short" 22
        (plusHeaderLen [metaPlaceholder, fileRecord]) r22.result
    ++ [ checkEq "MEM18 readdirplus three records boundary short state unchanged"
          setupState r22.mem ]
    ++ r23.checks
    ++ okReaddirplusChecks "MEM18 readdirplus pinned stream" r23.result (fun entries =>
        [ checkEq "MEM18 old handle keeps old size 3 attrs" expectedPlus entries ])
    ++ outHeaderChecks "MEM18 readdirplus pinned stream" 23 (plusHeaderLen expectedPlus)
        r23.result
    ++ [ checkEq "MEM18 readdirplus pinned stream leaves state unchanged"
          stateModified r23.mem ]
    ++ r24.checks ++ okEmptyChecks "MEM18 releasedir" r24.result
    ++ outHeaderChecks "MEM18 releasedir" 24 Fuse.outHeaderSize r24.result
    ++ [ checkEq "MEM18 releasedir clears directory handles"
          ([] : List Fuse.Mem.DirHandle) stateReleased.dirHandles
       , checkEq "MEM18 releasedir keeps file handle fh 1"
          (some { fh := 1, nodeId := 3, payload := .virtual fileContent })
          (stateReleased.handles.findHandle? 1) ]
    ++ r25.checks
    ++ errorReplyChecks "MEM18 readdirplus released handle" .badf r25.result
    ++ outHeaderChecks "MEM18 readdirplus released handle" 25 Fuse.outHeaderSize
        r25.result
    ++ [ checkEq "MEM18 readdirplus released handle state unchanged"
          stateReleased r25.mem ]
    ++ r26.checks
    ++ okOpenChecks "MEM18 new opendir" r26.result (fun out =>
        [ checkEq "MEM18 new opendir fh binds 2" (2 : UInt64) out.fh ])
    ++ outHeaderChecks "MEM18 new opendir" 26 (Fuse.outHeaderSize + Fuse.openOutSize)
        r26.result
    ++ [ checkEq "MEM18 new opendir directory handle binds fh 2 node 2"
          [{ fh := 2, nodeId := 2 }] stateNewOpen.dirHandles
       , checkEq "MEM18 new opendir nextDirFh binds 3" (3 : UInt64)
          stateNewOpen.nextDirFh
       , checkEq "MEM18 new opendir bindings unchanged" setupState.nodes
          stateNewOpen.nodes
       , checkEq "MEM18 new opendir nextNodeId remains 6" (6 : NodeId)
          stateNewOpen.nextNodeId ]
    ++ r27.checks
    ++ okReaddirplusChecks "MEM18 readdirplus new stream" r27.result (fun entries =>
        [ checkEq "MEM18 new stream sees size 5 attrs" expectedPlusNew entries ])
    ++ outHeaderChecks "MEM18 readdirplus new stream" 27 (plusHeaderLen expectedPlusNew)
        r27.result
    ++ [ checkEq "MEM18 readdirplus new stream leaves state unchanged"
          stateNewOpen r27.mem
       , checkEq "MEM18 new stream static pinned old handle still old" expectedPlus
          ((replyReaddirplus? r23.result).getD []) ]
    ++ meta2.checks ++ meta3.checks ++ meta4.checks
    ++ [ checkEq "MEM18 metadata opendir binds metadata child node 4"
          (some (4 : NodeId)) (Fuse.Mem.nodeId? meta4.mem ["data", "meta", ".metadata.json"])
       , checkEq "MEM18 metadata opendir binds dir handle fh 1"
          [{ fh := 1, nodeId := 3 }] meta4.mem.dirHandles
       , checkEq "MEM18 metadata opendir nextNodeId binds 5" (5 : NodeId)
          meta4.mem.nextNodeId ]
    ++ meta5.checks
    ++ okReaddirplusChecks "MEM18 readdirplus metadata" meta5.result (fun entries =>
        [ checkEq "MEM18 metadata resolved record binds exact" expectedMetaPlus entries ])
    ++ outHeaderChecks "MEM18 readdirplus metadata" 5
        (plusHeaderLen expectedMetaPlus) meta5.result
    ++ [ checkEq "MEM18 readdirplus metadata leaves state unchanged" meta4.mem meta5.mem
       , checkEq "MEM18 metadata record size binds rendered json"
          (UInt64.ofNat renderedMeta.size) metaWireAttr.size ]
    ++ sym2.checks ++ sym3.checks ++ sym4.checks ++ sym5.checks ++ sym6.checks
    ++ [ checkEq "MEM18 symlink fixture symlink node binds 4"
          (some (4 : NodeId)) (Fuse.Mem.nodeId? sym6.mem ["data", "sym"])
       , checkEq "MEM18 symlink fixture hard link shares node 3"
          (some (3 : NodeId)) (Fuse.Mem.nodeId? sym6.mem ["data", "h2"])
       , checkEq "MEM18 symlink fixture nextNodeId binds 6" (6 : NodeId)
          sym6.mem.nextNodeId ]
    ++ sym7.checks
    ++ okReaddirplusChecks "MEM18 readdirplus symlink fixture" sym7.result (fun entries =>
        [ checkEq "MEM18 symlink fixture records bind exact" expectedSymPlus entries ])
    ++ outHeaderChecks "MEM18 readdirplus symlink fixture" 7
        (plusHeaderLen expectedSymPlus) sym7.result
    ++ [ checkEq "MEM18 readdirplus symlink fixture state unchanged"
          sym6.mem sym7.mem ]
  { name := "MEM18", cases := cases }

-- MEM19 -----------------------------------------------------------------------------------------

def mem19Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 5, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3, 4, 5] }
  let bAttr : NodeAttr :=
    { ino := 21, size := 10, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let roAttr : NodeAttr :=
    { ino := 22, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let roContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let wAttr : NodeAttr :=
    { ino := 23, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let wContent : VirtualContent := { version := 1, data := bytesOf [6] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "b"], kind := .backing 42, attr := bAttr,
        openPolicy := .mode, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .virtual roContent, attr := roAttr,
        openPolicy := .mode, writable := false }
    Fuse.Mem.putBaseEntry s4
      { path := ["data", "w"], kind := .virtual wContent, attr := wAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "b")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "ro")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "w")
  let openF := driveRequest run6.session run6.mem (openRequest 7 3 uid gid)
  let openFw := driveRequest openF.session openF.mem (openFlagsRequest 8 3 0x1 uid gid)
  let openB := driveRequest openFw.session openFw.mem (openRequest 9 4 uid gid)
  let openRo := driveRequest openB.session openB.mem (openRequest 10 5 uid gid)
  let openW := driveRequest openRo.session openRo.mem (openFlagsRequest 11 6 0x1 uid gid)
  let baseSess := openW.session
  let baseState := openW.mem
  let neg1 : UInt64 := 0xFFFF_FFFF_FFFF_FFFF
  let neg5 : UInt64 := 0xFFFF_FFFF_FFFF_FFFB
  let neg6 : UInt64 := 0xFFFF_FFFF_FFFF_FFFA
  let int64MaxOffset : UInt64 := 0x7FFF_FFFF_FFFF_FFFF
  let lseekOk (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (fh offset : UInt64) (whence : UInt32) (expected : UInt64) : List CheckCase :=
    let run := driveRequest baseSess state (lseekRequest unique fh offset whence uid gid)
    run.checks ++ okLseekChecks label expected run.result
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.lseekOutSize) run.result
    ++ [ checkEq s!"{label} whole state unchanged" state run.mem ]
  let lseekErr (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (fh offset : UInt64) (whence : UInt32) (expected : Errno) : List CheckCase :=
    let run := driveRequest baseSess state (lseekRequest unique fh offset whence uid gid)
    run.checks ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" state run.mem ]
  let writeRun := driveRequest baseSess baseState
    (writeRequest 40 2 5 2 (bytesOf [6, 7]) uid gid)
  let postWriteState := writeRun.mem
  let expectedWrittenContent : VirtualContent :=
    { version := 2, data := bytesOf [1, 2, 3, 4, 5, 6, 7] }
  let expectedWrittenAttr : NodeAttr :=
    { ino := 20, size := 7, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 0, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let stateW := Fuse.Mem.putBaseEntry postWriteState
    { path := ["data", "w"], kind := .virtual wContent, attr := wAttr,
      openPolicy := .mode, writable := false }
  let unlinkRun := driveRequest baseSess postWriteState
    (unlinkRequest 50 2 uid gid "f".toUTF8)
  let stateUnlinked := unlinkRun.mem
  let cases : List CheckCase :=
    [ checkEq "MEM19 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "MEM19 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "MEM19 setup b nodeid binds 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "MEM19 setup ro nodeid binds 5" (5 : UInt64) (entryNodeIdOf run5.result)
    , checkEq "MEM19 setup w nodeid binds 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "MEM19 setup nextNodeId binds 7" (7 : NodeId) openW.mem.nextNodeId
    , checkEq "MEM19 setup handle 1 binds snapshot"
        (some { fh := 1, nodeId := 3, payload := .virtual fContent })
        (baseState.handles.findHandle? 1)
    , checkEq "MEM19 setup handle 2 binds writable"
        (some { fh := 2, nodeId := 3, payload := .writableVirtual false })
        (baseState.handles.findHandle? 2)
    , checkEq "MEM19 setup handle 3 binds passthrough"
        (some { fh := 3, nodeId := 4, payload := .passthrough 42 })
        (baseState.handles.findHandle? 3)
    , checkEq "MEM19 setup handle 4 binds snapshot"
        (some { fh := 4, nodeId := 5, payload := .virtual roContent })
        (baseState.handles.findHandle? 4)
    , checkEq "MEM19 setup handle 5 binds writable"
        (some { fh := 5, nodeId := 6, payload := .writableVirtual false })
        (baseState.handles.findHandle? 5)
    , checkEq "MEM19 setup nextFh binds 6" (6 : UInt64) baseState.handles.nextFh
    , checkEq "MEM19 setup clock binds 0" (0 : UInt64) baseState.clock
    , checkEq "MEM19 badf errno encodes -9" (-9 : Int32) Errno.badf.toInt32
    , checkEq "MEM19 nosys errno encodes -38" (-38 : Int32) Errno.nosys.toInt32
    , checkEq "MEM19 inval errno encodes -22" (-22 : Int32) Errno.inval.toInt32
    , checkEq "MEM19 overflow errno encodes -75" (-75 : Int32) Errno.overflow.toInt32
    , checkEq "MEM19 nodata errno encodes -61" (-61 : Int32) Errno.nodata.toInt32 ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ openF.checks ++ openFw.checks ++ openB.checks ++ openRo.checks
    ++ openW.checks
    ++ lseekOk "MEM19 seek set 0" 100 baseState 1 0 0 0
    ++ lseekOk "MEM19 seek set 3" 101 baseState 1 3 0 3
    ++ lseekOk "MEM19 seek set 5" 102 baseState 1 5 0 5
    ++ lseekOk "MEM19 seek set 6" 103 baseState 1 6 0 6
    ++ lseekErr "MEM19 seek set negative" 104 baseState 1 neg1 0 .inval
    ++ lseekOk "MEM19 seek cur 0" 105 baseState 1 0 1 0
    ++ lseekOk "MEM19 seek cur 2" 106 baseState 1 2 1 2
    ++ lseekErr "MEM19 seek cur negative" 107 baseState 1 neg1 1 .inval
    ++ lseekOk "MEM19 seek end 0" 108 baseState 1 0 2 5
    ++ lseekOk "MEM19 seek end minus 1" 109 baseState 1 neg1 2 4
    ++ lseekOk "MEM19 seek end minus 5" 110 baseState 1 neg5 2 0
    ++ lseekErr "MEM19 seek end minus 6" 111 baseState 1 neg6 2 .inval
    ++ lseekErr "MEM19 seek end overflow" 112 baseState 1 int64MaxOffset 2 .overflow
    ++ lseekOk "MEM19 seek data 0" 113 baseState 1 0 3 0
    ++ lseekOk "MEM19 seek data 4" 114 baseState 1 4 3 4
    ++ lseekErr "MEM19 seek data at size" 115 baseState 1 5 3 .nodata
    ++ lseekErr "MEM19 seek data past size" 116 baseState 1 6 3 .nodata
    ++ lseekErr "MEM19 seek data negative" 117 baseState 1 neg1 3 .inval
    ++ lseekOk "MEM19 seek hole 0" 118 baseState 1 0 4 5
    ++ lseekOk "MEM19 seek hole at size" 119 baseState 1 5 4 5
    ++ lseekErr "MEM19 seek hole past size" 120 baseState 1 6 4 .nodata
    ++ lseekErr "MEM19 seek hole negative" 121 baseState 1 neg1 4 .inval
    ++ lseekErr "MEM19 seek whence 5" 122 baseState 1 0 5 .inval
    ++ lseekErr "MEM19 seek whence 99" 123 baseState 1 0 99 .inval
    ++ lseekOk "MEM19 seek fh 4 end 0" 124 baseState 4 0 2 2
    ++ lseekOk "MEM19 seek fh 4 data 1" 125 baseState 4 1 3 1
    ++ lseekErr "MEM19 seek fh 4 data at end" 126 baseState 4 2 3 .nodata
    ++ lseekOk "MEM19 seek fh 4 hole at end" 127 baseState 4 2 4 2
    ++ lseekOk "MEM19 seek live end 0 before write" 90 baseState 2 0 2 5
    ++ lseekOk "MEM19 seek live hole 0 before write" 91 baseState 2 0 4 5
    ++ writeRun.checks
    ++ (match writeRun.result with
        | .ok reply =>
          [ checkEq "MEM19 write reply binds two bytes"
              (Reply.write { size := 2, padding := 0 }) reply ]
        | .error errno =>
          [ failCase "MEM19 write reply"
              s!"expected ok write reply, observed error {repr errno}" ])
    ++ outHeaderChecks "MEM19 write" 40 (Fuse.outHeaderSize + Fuse.writeOutSize)
        writeRun.result
    ++ [ checkEq "MEM19 write clock binds 1" (1 : UInt64) postWriteState.clock ]
    ++ (match Fuse.Provider.findEntry? postWriteState.provider ["data", "f"] with
        | some entry =>
          [ checkEq "MEM19 write entry kind binds content"
              (NodeKind.virtual expectedWrittenContent) entry.kind
          , checkEq "MEM19 write entry attr binds size and times"
              expectedWrittenAttr entry.attr
          , checkEq "MEM19 write entry writable binds true" true entry.writable ]
        | none =>
          [ failCase "MEM19 write entry"
              "expected stored entry at [data,f], observed none" ])
    ++ lseekOk "MEM19 seek live end 0" 128 postWriteState 2 0 2 7
    ++ lseekOk "MEM19 seek live data 6" 129 postWriteState 2 6 3 6
    ++ lseekOk "MEM19 seek live hole 5" 130 postWriteState 2 5 4 7
    ++ lseekOk "MEM19 seek snapshot end 0 after write" 131 postWriteState 1 0 2 5
    ++ lseekErr "MEM19 seek passthrough whence 0" 132 postWriteState 3 0 0 .nosys
    ++ lseekErr "MEM19 seek passthrough invalid whence" 133 postWriteState 3 0 99 .nosys
    ++ lseekErr "MEM19 seek unknown handle invalid whence" 134 postWriteState 99 0 99 .badf
    ++ lseekErr "MEM19 seek non-writable replacement" 135 stateW 5 0 2 .badf
    ++ unlinkRun.checks ++ okEmptyChecks "MEM19 unlink f" unlinkRun.result
    ++ outHeaderChecks "MEM19 unlink f" 50 Fuse.outHeaderSize unlinkRun.result
    ++ [ checkEq "MEM19 unlink removes stored entry"
          (none : Option Entry)
          (Fuse.Provider.findEntry? stateUnlinked.provider ["data", "f"])
       , checkEq "MEM19 unlink retains node binding" (some (3 : NodeId))
          (Fuse.Mem.nodeId? stateUnlinked ["data", "f"])
       , checkEq "MEM19 unlink clock remains 1" (1 : UInt64)
          stateUnlinked.clock ]
    ++ lseekErr "MEM19 seek writable unlinked" 136 stateUnlinked 2 0 2 .badf
    ++ lseekOk "MEM19 seek snapshot after unlink" 137 stateUnlinked 1 0 2 5
  { name := "MEM19", cases := cases }

-- MEM20 -----------------------------------------------------------------------------------------

def mem20Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 7, atime := 3, atimeNsec := 4, ctime := 5,
      ctimeNsec := 6 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let gAttr : NodeAttr :=
    { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let gContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let goneAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let goneContent : VirtualContent := { version := 1, data := bytesOf [2] }
  let metaRec : Metadata := { version := 4, entries := [("k", "v")] }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "gone"], kind := .virtual goneContent, attr := goneAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putMetadata s4 scopeA ["data"] metaRec
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "g")
  let run5 := driveRequest run4.session run4.mem
    (lookupRequest 5 2 uid gid ".metadata.json")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "gone")
  let openF := driveRequest run6.session run6.mem (openRequest 7 3 uid gid)
  let openG := driveRequest openF.session openF.mem (openRequest 8 4 uid gid)
  let unlinkGone := driveRequest openG.session openG.mem
    (unlinkRequest 9 2 uid gid "gone".toUTF8)
  let mainSess := unlinkGone.session
  let mainState := unlinkGone.mem
  let dirOut : StatxOut :=
    statxBasicOut 2 2 1000 2000 0x41ED 0 (sxTimeOf 0 0) (sxTimeOf 1 0)
      (sxTimeOf 0 0)
  let fOut : StatxOut :=
    statxBasicOut 3 1 1000 2000 0x81A4 3 (sxTimeOf 3 4) (sxTimeOf 10 7)
      (sxTimeOf 5 6)
  let metaOut : StatxOut :=
    statxBasicOut 5 1 1000 2000 0x8124
      (UInt64.ofNat (Metadata.renderJson metaRec).size)
      (sxTimeOf 0 0) (sxTimeOf 4 0) (sxTimeOf 0 0)
  let statxOk (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (nodeid fh : UInt64) (flags sxFlags sxMask : UInt32)
      (expected : StatxOut) : List CheckCase :=
    let run := driveRequest mainSess state
      (statxRequest unique nodeid uid gid
        { getattrFlags := flags, reserved := 0, fh := fh, sxFlags := sxFlags,
          sxMask := sxMask })
    run.checks ++ okStatxChecks label expected run.result
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.statxOutSize) run.result
    ++ [ checkEq s!"{label} whole state unchanged" state run.mem ]
  let statxErr (label : String) (unique : UInt64) (state : Fuse.Mem.State)
      (nodeid fh : UInt64) (flags sxFlags sxMask : UInt32)
      (expected : Errno) : List CheckCase :=
    let run := driveRequest mainSess state
      (statxRequest unique nodeid uid gid
        { getattrFlags := flags, reserved := 0, fh := fh, sxFlags := sxFlags,
          sxMask := sxMask })
    run.checks ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" state run.mem ]
  let symRun := driveRequest mainSess mainState
    (symlinkRequest 200 2 uid gid "sym".toUTF8 "t1".toUTF8)
  let symAttr : Attr :=
    { ino := 7, size := 2, blocks := 0, atime := 1, mtime := 1, ctime := 1,
      atimensec := 0, mtimensec := 0, ctimensec := 0, mode := 0xA1FF, nlink := 1,
      uid := 1000, gid := 2000, rdev := 0, blksize := 4096, flags := 0 }
  let symEntryOut : EntryOut :=
    { nodeid := 7, generation := 0, entryValid := 0, attrValid := 0,
      entryValidNsec := 0, attrValidNsec := 0, attr := symAttr }
  let symStoredAttr : NodeAttr :=
    { ino := 7, size := 2, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0, atime := 1, atimeNsec := 0, ctime := 1,
      ctimeNsec := 0 }
  let symOut : StatxOut :=
    statxBasicOut 7 1 1000 2000 0xA1FF 2 (sxTimeOf 1 0) (sxTimeOf 1 0)
      (sxTimeOf 1 0)
  let symStatx := driveRequest symRun.session symRun.mem
    (statxRequest 201 7 uid gid
      { getattrFlags := 0, reserved := 0, fh := 0, sxFlags := 0, sxMask := 0 })
  let cases : List CheckCase :=
    [ checkEq "MEM20 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
    , checkEq "MEM20 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
    , checkEq "MEM20 setup g nodeid binds 4" (4 : UInt64) (entryNodeIdOf run4.result)
    , checkEq "MEM20 setup metadata nodeid binds 5" (5 : UInt64)
        (entryNodeIdOf run5.result)
    , checkEq "MEM20 setup gone nodeid binds 6" (6 : UInt64) (entryNodeIdOf run6.result)
    , checkEq "MEM20 setup metadata binding binds 5" (some (5 : NodeId))
        (Fuse.Mem.nodeId? run5.mem ["data", ".metadata.json"])
    , checkEq "MEM20 setup f handle binds fh 1 node 3"
        (some { fh := 1, nodeId := 3, payload := .virtual fContent })
        (openF.mem.handles.findHandle? 1)
    , checkEq "MEM20 setup g handle binds fh 2 node 4"
        (some { fh := 2, nodeId := 4, payload := .virtual gContent })
        (openG.mem.handles.findHandle? 2)
    , checkEq "MEM20 setup unlink removes gone entry"
        (none : Option Entry)
        (Fuse.Provider.findEntry? mainState.provider ["data", "gone"])
    , checkEq "MEM20 setup unlink retains gone binding" (some (6 : NodeId))
        (Fuse.Mem.nodeId? mainState ["data", "gone"])
    , checkEq "MEM20 setup nextFh binds 3" (3 : UInt64) mainState.handles.nextFh
    , checkEq "MEM20 setup nextNodeId binds 7" (7 : NodeId) mainState.nextNodeId
    , checkEq "MEM20 setup clock binds 0" (0 : UInt64) mainState.clock
    , checkEq "MEM20 badf errno encodes -9" (-9 : Int32) Errno.badf.toInt32
    , checkEq "MEM20 noent errno encodes -2" (-2 : Int32) Errno.noent.toInt32
    , checkEq "MEM20 inval errno encodes -22" (-22 : Int32) Errno.inval.toInt32 ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ openF.checks ++ openG.checks
    ++ unlinkGone.checks ++ okEmptyChecks "MEM20 unlink gone" unlinkGone.result
    ++ outHeaderChecks "MEM20 unlink gone" 9 Fuse.outHeaderSize unlinkGone.result
    ++ statxOk "MEM20 statx directory" 100 mainState 2 0 0 0 0 dirOut
    ++ statxOk "MEM20 statx file" 101 mainState 3 0 0 0 0 fOut
    ++ statxOk "MEM20 statx metadata" 102 mainState 5 0 0 0 0 metaOut
    ++ statxOk "MEM20 statx sx flags mask 1" 103 mainState 3 0 0 0x100 1 fOut
    ++ statxOk "MEM20 statx sx flags mask 7ff" 104 mainState 3 0 0 0 0x7ff fOut
    ++ statxOk "MEM20 statx sx flags mask ffffffff" 105 mainState 3 0 0 0
        0xffffffff fOut
    ++ statxErr "MEM20 statx flags 2" 106 mainState 999 0 2 0 0 .inval
    ++ statxErr "MEM20 statx flags 3" 107 mainState 999 0 3 0 0 .inval
    ++ statxErr "MEM20 statx flags 0x80000000" 108 mainState 999 0 0x80000000
        0 0 .inval
    ++ statxOk "MEM20 statx fh ignored without flag" 109 mainState 3 99 0 0 0 fOut
    ++ statxOk "MEM20 statx fh zero with flag skips check" 110 mainState 3 0 1 0 0
        fOut
    ++ statxOk "MEM20 statx matching fh" 111 mainState 3 1 1 0 0 fOut
    ++ statxErr "MEM20 statx unknown fh" 112 mainState 3 99 1 0 0 .badf
    ++ statxErr "MEM20 statx mismatched fh" 113 mainState 3 2 1 0 0 .inval
    ++ statxErr "MEM20 statx fh on other node" 114 mainState 2 1 1 0 0 .inval
    ++ statxErr "MEM20 statx unbound node" 115 mainState 999 0 0 0 0 .noent
    ++ statxErr "MEM20 statx removed binding" 116 mainState 6 0 0 0 0 .noent
    ++ symRun.checks
    ++ okEntryChecks "MEM20 symlink setup" symRun.result (fun entry =>
        [ checkEq "MEM20 symlink entryOut binds exact" symEntryOut entry ])
    ++ outHeaderChecks "MEM20 symlink setup" 200
        (Fuse.outHeaderSize + Fuse.entryOutSize) symRun.result
    ++ [ checkEq "MEM20 symlink clock binds 1" (1 : UInt64) symRun.mem.clock
       , checkEq "MEM20 symlink nextNodeId binds 8" (8 : NodeId)
           symRun.mem.nextNodeId
       , checkEq "MEM20 symlink nodeId binds 7" (some (7 : NodeId))
           (Fuse.Mem.nodeId? symRun.mem ["data", "sym"])
       , checkEq "MEM20 symlink nodePath binds path" (some ["data", "sym"])
           (Fuse.Mem.nodePath? symRun.mem 7) ]
    ++ (match Fuse.Provider.findEntry? symRun.mem.provider ["data", "sym"] with
        | some entry =>
          [ checkEq "MEM20 symlink stored path" ["data", "sym"] entry.path
          , checkEq "MEM20 symlink stored kind"
              (NodeKind.virtual { version := 1, data := ByteArray.mk #[] })
              entry.kind
          , checkEq "MEM20 symlink stored attr" symStoredAttr entry.attr
          , checkEq "MEM20 symlink stored openPolicy" OpenPolicy.mode entry.openPolicy
          , checkEq "MEM20 symlink stored writable" false entry.writable ]
        | none =>
          [ failCase "MEM20 symlink stored entry"
              "expected entry at [data,sym], observed none" ])
    ++ symStatx.checks
    ++ okStatxChecks "MEM20 statx symlink" symOut symStatx.result
    ++ outHeaderChecks "MEM20 statx symlink" 201
        (Fuse.outHeaderSize + Fuse.statxOutSize) symStatx.result
    ++ [ checkEq "MEM20 statx symlink leaves state unchanged"
          symRun.mem symStatx.mem ]
  { name := "MEM20", cases := cases }

-- Fallocate and copy request helpers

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

def linkExtRequest (unique nodeid oldnodeid : UInt64) (uid gid : UInt32)
    (name : ByteArray) : Request :=
  { header := memHeader unique nodeid uid gid,
    body := RequestBody.link { oldnodeid := oldnodeid } name }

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

-- WM24 -----------------------------------------------------------------------------------------

def wm24Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let maxU64 : UInt64 := 18446744073709551615
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 5, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3, 4, 5] }
  let gAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let gContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "g")
  let run5 := driveRequest run4.session run4.mem
    (linkExtRequest 5 2 4 uid gid "g2".toUTF8)
  let run6 := driveRequest run5.session run5.mem (openFlagsRequest 6 3 0x1 uid gid)
  let run7 := driveRequest run6.session run6.mem (openFlagsRequest 7 3 0x0 uid gid)
  let run8 := driveRequest run7.session run7.mem (openFlagsRequest 8 4 0x1 uid gid)
  let r10 := driveRequest run8.session run8.mem
    (fallocateRequest 10 1 5 3 0 uid gid)
  let r11 := driveRequest r10.session r10.mem (readRequest 11 1 0 16 uid gid)
  let r12 := driveRequest r11.session r11.mem (readRequest 12 2 0 16 uid gid)
  let r13 := driveRequest r12.session r12.mem
    (fallocateRequest 13 1 2 2 0 uid gid)
  let r14 := driveRequest r13.session r13.mem
    (fallocateRequest 14 1 8 4 1 uid gid)
  let r15 := driveRequest r14.session r14.mem
    (fallocateRequest 15 1 2 2 3 uid gid)
  let r16 := driveRequest r15.session r15.mem
    (fallocateRequest 16 1 8 4 3 uid gid)
  let r17 := driveRequest r16.session r16.mem
    (fallocateRequest 17 1 7 10 3 uid gid)
  let r18 := driveRequest r17.session r17.mem
    (fallocateRequest 18 1 0 2 16 uid gid)
  let r19 := driveRequest r18.session r18.mem
    (fallocateRequest 19 1 7 3 16 uid gid)
  let r20 := driveRequest r19.session r19.mem
    (fallocateRequest 20 1 8 4 17 uid gid)
  let r21 := driveRequest r20.session r20.mem
    (fallocateRequest 21 1 10 5 17 uid gid)
  let r22 := driveRequest r21.session r21.mem
    (fallocateRequest 22 1 maxU64 2 0 uid gid)
  let r23 := driveRequest r22.session r22.mem
    (fallocateRequest 23 1 maxU64 2 1 uid gid)
  let r24 := driveRequest r23.session r23.mem
    (fallocateRequest 24 1 maxU64 0 0 uid gid)
  let r25 := driveRequest r24.session r24.mem
    (fallocateRequest 25 1 8 0 0 uid gid)
  let r26 := driveRequest r25.session r25.mem
    (writeRequest 26 1 10 2 (bytesOf [7, 8]) uid gid)
  let r27 := driveRequest r26.session r26.mem (readRequest 27 1 0 16 uid gid)
  let r28 := driveRequest r27.session r27.mem (readRequest 28 2 0 16 uid gid)
  let r29 := driveRequest r28.session r28.mem
    (fallocateRequest 29 3 2 2 0 uid gid)
  let r30 := driveRequest r29.session r29.mem
    (fallocateRequest 30 3 0 1 3 uid gid)
  let r31 := driveRequest r30.session r30.mem (openFlagsRequest 31 4 0x0 uid gid)
  let r32 := driveRequest r31.session r31.mem (readRequest 32 4 0 16 uid gid)
  let r33 := driveRequest r32.session r32.mem
    (fallocateRequest 33 2 0 1 0 uid gid)
  let r34 := driveRequest r33.session r33.mem (readRequest 34 2 0 16 uid gid)
  let fContent8 : VirtualContent := { version := 2, data := bytesOf [1, 2, 3, 4, 5, 0, 0, 0] }
  let fContentPunched : VirtualContent :=
    { version := 3, data := bytesOf [1, 2, 0, 0, 5, 0, 0, 0] }
  let fContentPunchedAgain : VirtualContent :=
    { version := 4, data := bytesOf [1, 2, 0, 0, 5, 0, 0, 0] }
  let fContentZeroed : VirtualContent :=
    { version := 5, data := bytesOf [0, 0, 0, 0, 5, 0, 0, 0] }
  let fContentExtended : VirtualContent :=
    { version := 6, data := bytesOf [0, 0, 0, 0, 5, 0, 0, 0, 0, 0] }
  let fContentZeroKeep : VirtualContent :=
    { version := 7, data := bytesOf [0, 0, 0, 0, 5, 0, 0, 0, 0, 0] }
  let fContentWritten : VirtualContent :=
    { version := 8, data := bytesOf [0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 7, 8] }
  let gContentAlloc : VirtualContent := { version := 2, data := bytesOf [1, 2, 0, 0] }
  let gContentPunch : VirtualContent := { version := 3, data := bytesOf [0, 2, 0, 0] }
  let gLinkedAttr : NodeAttr := { gAttr with nlink := 2, ctime := 1 }
  let cases : List CheckCase :=
    r10.checks
    ++ okEmptyChecks "WM24 allocate fh 1 extends content" r10.result
    ++ outHeaderChecks "WM24 allocate fh 1 extends content" 10 Fuse.outHeaderSize
        r10.result
    ++ [ checkEq "WM24 allocate fh 1 clock binds 2" (2 : UInt64) r10.mem.clock ]
    ++ storedEntryChecks "WM24 allocate fh 1" r10.mem ["data", "f"]
        (NodeKind.virtual fContent8) { fAttr with size := 8, mtime := 2, ctime := 2 }
        OpenPolicy.mode true
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks
    ++ [ checkEq "WM24 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
       , checkEq "WM24 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
       , checkEq "WM24 setup g nodeid binds 4" (4 : UInt64) (entryNodeIdOf run4.result)
       , checkEq "WM24 setup link returns entry on shared node 4"
           (some (4 : UInt64)) (replyEntry? run5.result |>.map (fun entry => entry.nodeid))
       , checkEq "WM24 setup nlink binds 2" (2 : UInt32)
           (Fuse.Provider.findEntry? run5.mem.provider ["data", "g2"] |>.map
             (fun entry => entry.attr.nlink) |>.getD 0)
       , checkEq "WM24 setup clock binds 1" (1 : UInt64) run5.mem.clock
       , checkEq "WM24 setup g2 binding binds 4" (some (4 : NodeId))
           (Fuse.Mem.nodeId? run5.mem ["data", "g2"])
       , checkEq "WM24 setup fh 1 binds writable f"
           (some { fh := 1, nodeId := 3, payload := .writableVirtual false })
           (run6.mem.handles.findHandle? 1)
       , checkEq "WM24 setup fh 2 binds pinned f snapshot"
           (some { fh := 2, nodeId := 3, payload := .virtual fContent })
           (run7.mem.handles.findHandle? 2)
       , checkEq "WM24 setup fh 3 binds writable g"
           (some { fh := 3, nodeId := 4, payload := .writableVirtual false })
           (run8.mem.handles.findHandle? 3)
       , checkEq "WM24 setup nextFh binds 4" (4 : UInt64) run8.mem.handles.nextFh
       , checkEq "WM24 setup nextNodeId binds 5" (5 : NodeId) run8.mem.nextNodeId ]
    ++ storedEntryChecks "WM24 setup linked g" run8.mem ["data", "g"]
        (NodeKind.virtual gContent) gLinkedAttr OpenPolicy.mode true
    ++ storedEntryChecks "WM24 setup linked g2" run8.mem ["data", "g2"]
        (NodeKind.virtual gContent) gLinkedAttr OpenPolicy.mode true
    ++ r11.checks
    ++ okDataChecks "WM24 read live fh 1" r11.result (fun bytes =>
        [ checkBytesEq "WM24 read live fh 1 binds allocated bytes"
            (bytesOf [1, 2, 3, 4, 5, 0, 0, 0]) bytes ])
    ++ outHeaderChecks "WM24 read live fh 1" 11 (Fuse.outHeaderSize + 8) r11.result
    ++ [ checkEq "WM24 read live fh 1 leaves state unchanged" r10.mem r11.mem ]
    ++ r12.checks
    ++ okDataChecks "WM24 read pinned fh 2" r12.result (fun bytes =>
        [ checkBytesEq "WM24 read pinned fh 2 binds old bytes"
            (bytesOf [1, 2, 3, 4, 5]) bytes ])
    ++ outHeaderChecks "WM24 read pinned fh 2" 12 (Fuse.outHeaderSize + 5) r12.result
    ++ [ checkEq "WM24 read pinned fh 2 leaves state unchanged" r11.mem r12.mem ]
    ++ r13.checks
    ++ okEmptyChecks "WM24 allocate within size is no-op" r13.result
    ++ outHeaderChecks "WM24 allocate within size is no-op" 13 Fuse.outHeaderSize
        r13.result
    ++ [ checkEq "WM24 allocate within size leaves state unchanged" r12.mem r13.mem ]
    ++ r14.checks
    ++ okEmptyChecks "WM24 keep-size is no-op" r14.result
    ++ outHeaderChecks "WM24 keep-size is no-op" 14 Fuse.outHeaderSize r14.result
    ++ [ checkEq "WM24 keep-size leaves state unchanged" r13.mem r14.mem ]
    ++ r15.checks
    ++ okEmptyChecks "WM24 punch-hole zeroes range" r15.result
    ++ outHeaderChecks "WM24 punch-hole zeroes range" 15 Fuse.outHeaderSize r15.result
    ++ [ checkEq "WM24 punch-hole clock binds 3" (3 : UInt64) r15.mem.clock ]
    ++ storedEntryChecks "WM24 punch-hole" r15.mem ["data", "f"]
        (NodeKind.virtual fContentPunched) { fAttr with size := 8, mtime := 3, ctime := 3 }
        OpenPolicy.mode true
    ++ r16.checks
    ++ okEmptyChecks "WM24 punch-hole at EOF is no-op" r16.result
    ++ outHeaderChecks "WM24 punch-hole at EOF is no-op" 16 Fuse.outHeaderSize
        r16.result
    ++ [ checkEq "WM24 punch-hole at EOF leaves state unchanged" r15.mem r16.mem ]
    ++ r17.checks
    ++ okEmptyChecks "WM24 overlapping punch-hole bumps version" r17.result
    ++ outHeaderChecks "WM24 overlapping punch-hole bumps version" 17
        Fuse.outHeaderSize r17.result
    ++ [ checkEq "WM24 overlapping punch-hole clock binds 4" (4 : UInt64)
          r17.mem.clock ]
    ++ storedEntryChecks "WM24 overlapping punch-hole" r17.mem ["data", "f"]
        (NodeKind.virtual fContentPunchedAgain)
        { fAttr with size := 8, mtime := 4, ctime := 4 } OpenPolicy.mode true
    ++ r18.checks
    ++ okEmptyChecks "WM24 zero-range zeroes range" r18.result
    ++ outHeaderChecks "WM24 zero-range zeroes range" 18 Fuse.outHeaderSize r18.result
    ++ [ checkEq "WM24 zero-range clock binds 5" (5 : UInt64) r18.mem.clock ]
    ++ storedEntryChecks "WM24 zero-range" r18.mem ["data", "f"]
        (NodeKind.virtual fContentZeroed) { fAttr with size := 8, mtime := 5, ctime := 5 }
        OpenPolicy.mode true
    ++ r19.checks
    ++ okEmptyChecks "WM24 zero-range extends content" r19.result
    ++ outHeaderChecks "WM24 zero-range extends content" 19 Fuse.outHeaderSize
        r19.result
    ++ [ checkEq "WM24 zero-range extends clock binds 6" (6 : UInt64) r19.mem.clock ]
    ++ storedEntryChecks "WM24 zero-range extended" r19.mem ["data", "f"]
        (NodeKind.virtual fContentExtended) { fAttr with size := 10, mtime := 6, ctime := 6 }
        OpenPolicy.mode true
    ++ r20.checks
    ++ okEmptyChecks "WM24 zero-range keep-size zeroes in-size" r20.result
    ++ outHeaderChecks "WM24 zero-range keep-size zeroes in-size" 20
        Fuse.outHeaderSize r20.result
    ++ [ checkEq "WM24 zero-range keep-size clock binds 7" (7 : UInt64)
          r20.mem.clock ]
    ++ storedEntryChecks "WM24 zero-range keep-size" r20.mem ["data", "f"]
        (NodeKind.virtual fContentZeroKeep)
        { fAttr with size := 10, mtime := 7, ctime := 7 } OpenPolicy.mode true
    ++ r21.checks
    ++ okEmptyChecks "WM24 zero-range keep-size at EOF is no-op" r21.result
    ++ outHeaderChecks "WM24 zero-range keep-size at EOF is no-op" 21
        Fuse.outHeaderSize r21.result
    ++ [ checkEq "WM24 zero-range keep-size at EOF leaves state unchanged"
          r20.mem r21.mem ]
    ++ r22.checks
    ++ errorReplyChecks "WM24 allocate overflow refuses fbig" .fbig r22.result
    ++ outHeaderChecks "WM24 allocate overflow refuses fbig" 22 Fuse.outHeaderSize
        r22.result
    ++ [ checkEq "WM24 allocate overflow leaves state unchanged" r21.mem r22.mem ]
    ++ r23.checks
    ++ errorReplyChecks "WM24 keep-size overflow refuses fbig" .fbig r23.result
    ++ outHeaderChecks "WM24 keep-size overflow refuses fbig" 23 Fuse.outHeaderSize
        r23.result
    ++ [ checkEq "WM24 keep-size overflow leaves state unchanged" r22.mem r23.mem ]
    ++ r24.checks
    ++ okEmptyChecks "WM24 zero length at max offset is no-op" r24.result
    ++ outHeaderChecks "WM24 zero length at max offset is no-op" 24 Fuse.outHeaderSize
        r24.result
    ++ [ checkEq "WM24 zero length at max offset leaves state unchanged"
          r23.mem r24.mem ]
    ++ r25.checks
    ++ okEmptyChecks "WM24 zero length within size is no-op" r25.result
    ++ outHeaderChecks "WM24 zero length within size is no-op" 25 Fuse.outHeaderSize
        r25.result
    ++ [ checkEq "WM24 zero length within size leaves state unchanged"
          r24.mem r25.mem ]
    ++ r26.checks
    ++ okWriteChecks "WM24 write fh 1 past end" 2 r26.result
    ++ outHeaderChecks "WM24 write fh 1 past end" 26
        (Fuse.outHeaderSize + Fuse.writeOutSize) r26.result
    ++ [ checkEq "WM24 write fh 1 clock binds 8" (8 : UInt64) r26.mem.clock ]
    ++ storedEntryChecks "WM24 write fh 1" r26.mem ["data", "f"]
        (NodeKind.virtual fContentWritten)
        { fAttr with size := 12, mtime := 8, ctime := 8 } OpenPolicy.mode true
    ++ r27.checks
    ++ okDataChecks "WM24 read fh 1 after write" r27.result (fun bytes =>
        [ checkBytesEq "WM24 read fh 1 after write binds written bytes"
            (bytesOf [0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 7, 8]) bytes ])
    ++ outHeaderChecks "WM24 read fh 1 after write" 27
        (Fuse.outHeaderSize + 12) r27.result
    ++ [ checkEq "WM24 read fh 1 after write leaves state unchanged" r26.mem r27.mem ]
    ++ r28.checks
    ++ okDataChecks "WM24 read pinned fh 2 after write" r28.result (fun bytes =>
        [ checkBytesEq "WM24 read pinned fh 2 after write still old bytes"
            (bytesOf [1, 2, 3, 4, 5]) bytes ])
    ++ outHeaderChecks "WM24 read pinned fh 2 after write" 28
        (Fuse.outHeaderSize + 5) r28.result
    ++ [ checkEq "WM24 read pinned fh 2 after write leaves state unchanged"
          r27.mem r28.mem ]
    ++ r29.checks
    ++ okEmptyChecks "WM24 allocate group member fh 3" r29.result
    ++ outHeaderChecks "WM24 allocate group member fh 3" 29 Fuse.outHeaderSize
        r29.result
    ++ [ checkEq "WM24 allocate group member clock binds 9" (9 : UInt64)
          r29.mem.clock ]
    ++ storedEntryChecks "WM24 allocate group member g" r29.mem ["data", "g"]
        (NodeKind.virtual gContentAlloc)
        { gAttr with nlink := 2, size := 4, mtime := 9, ctime := 9 }
        OpenPolicy.mode true
    ++ storedEntryChecks "WM24 allocate group member g2" r29.mem ["data", "g2"]
        (NodeKind.virtual gContentAlloc)
        { gAttr with nlink := 2, size := 4, mtime := 9, ctime := 9 }
        OpenPolicy.mode true
    ++ r30.checks
    ++ okEmptyChecks "WM24 punch group member fh 3" r30.result
    ++ outHeaderChecks "WM24 punch group member fh 3" 30 Fuse.outHeaderSize
        r30.result
    ++ [ checkEq "WM24 punch group member clock binds 10" (10 : UInt64)
          r30.mem.clock ]
    ++ storedEntryChecks "WM24 punch group member g" r30.mem ["data", "g"]
        (NodeKind.virtual gContentPunch)
        { gAttr with nlink := 2, size := 4, mtime := 10, ctime := 10 }
        OpenPolicy.mode true
    ++ storedEntryChecks "WM24 punch group member g2" r30.mem ["data", "g2"]
        (NodeKind.virtual gContentPunch)
        { gAttr with nlink := 2, size := 4, mtime := 10, ctime := 10 }
        OpenPolicy.mode true
    ++ r31.checks
    ++ okOpenChecks "WM24 fresh read open shared node" r31.result (fun out =>
        [ checkEq "WM24 fresh read open shared node fh binds 4" (4 : UInt64) out.fh ])
    ++ outHeaderChecks "WM24 fresh read open shared node" 31
        (Fuse.outHeaderSize + Fuse.openOutSize) r31.result
    ++ [ checkEq "WM24 fresh read open shared node handle binds snapshot"
          (some { fh := 4, nodeId := 4, payload := .virtual gContentPunch })
          (r31.mem.handles.findHandle? 4)
       , checkEq "WM24 fresh read open shared node nextFh binds 5" (5 : UInt64)
          r31.mem.handles.nextFh ]
    ++ r32.checks
    ++ okDataChecks "WM24 read fresh group handle" r32.result (fun bytes =>
        [ checkBytesEq "WM24 read fresh group handle binds punched bytes"
            (bytesOf [0, 2, 0, 0]) bytes ])
    ++ outHeaderChecks "WM24 read fresh group handle" 32
        (Fuse.outHeaderSize + 4) r32.result
    ++ [ checkEq "WM24 read fresh group handle leaves state unchanged" r31.mem
          r32.mem ]
    ++ r33.checks
    ++ errorReplyChecks "WM24 snapshot handle fallocate refuses badf" .badf r33.result
    ++ outHeaderChecks "WM24 snapshot handle fallocate refuses badf" 33
        Fuse.outHeaderSize r33.result
    ++ [ checkEq "WM24 snapshot handle fallocate leaves state unchanged"
          r32.mem r33.mem ]
    ++ r34.checks
    ++ okDataChecks "WM24 read pinned fh 2 at end" r34.result (fun bytes =>
        [ checkBytesEq "WM24 read pinned fh 2 at end still old bytes"
            (bytesOf [1, 2, 3, 4, 5]) bytes ])
    ++ outHeaderChecks "WM24 read pinned fh 2 at end" 34
        (Fuse.outHeaderSize + 5) r34.result
    ++ [ checkEq "WM24 read pinned fh 2 at end leaves state unchanged" r33.mem
          r34.mem ]
  { name := "WM24", cases := cases }

-- WM25 -----------------------------------------------------------------------------------------

def wm25Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let maxU64 : UInt64 := 18446744073709551615
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let bAttr : NodeAttr :=
    { ino := 21, size := 50, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let targetAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let targetContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let targetRoAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let polAttr : NodeAttr :=
    { ino := 23, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let polContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let ownerwAttr : NodeAttr :=
    { ino := 24, size := 1, mode := 0o200, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let ownerwContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let groupwAttr : NodeAttr :=
    { ino := 25, size := 1, mode := 0o020, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let groupwContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let otherwAttr : NodeAttr :=
    { ino := 26, size := 1, mode := 0o002, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let otherwContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let removedAttr : NodeAttr :=
    { ino := 27, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let backtAttr : NodeAttr :=
    { ino := 28, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let backtContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let backAttr : NodeAttr :=
    { ino := 28, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let dirtAttr : NodeAttr :=
    { ino := 29, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 19, mtimeNsec := 0 }
  let dirtContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let dirtDirAttr : NodeAttr :=
    { ino := 29, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 19, mtimeNsec := 0 }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "f"], kind := .virtual fContent, attr := fAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "b"], kind := .backing 9, attr := bAttr,
        openPolicy := .mode, writable := false }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "target"], kind := .virtual targetContent, attr := targetAttr,
        openPolicy := .mode, writable := true }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "pol"], kind := .virtual polContent, attr := polAttr,
        openPolicy := .allow, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "ownerw"], kind := .virtual ownerwContent, attr := ownerwAttr,
        openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "groupw"], kind := .virtual groupwContent, attr := groupwAttr,
        openPolicy := .mode, writable := true }
    let s8 := Fuse.Mem.putBaseEntry s7
      { path := ["data", "otherw"], kind := .virtual otherwContent, attr := otherwAttr,
        openPolicy := .mode, writable := true }
    let s9 := Fuse.Mem.putBaseEntry s8
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    let s10 := Fuse.Mem.putBaseEntry s9
      { path := ["data", "backt"], kind := .virtual backtContent, attr := backtAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s10
      { path := ["data", "dirt"], kind := .virtual dirtContent, attr := dirtAttr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "f")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "b")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "target")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "pol")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "ownerw")
  let run8 := driveRequest run7.session run7.mem (lookupRequest 8 2 uid gid "groupw")
  let run9 := driveRequest run8.session run8.mem (lookupRequest 9 2 uid gid "otherw")
  let run10 := driveRequest run9.session run9.mem (lookupRequest 10 2 uid gid "removed")
  let run11 := driveRequest run10.session run10.mem (lookupRequest 11 2 uid gid "backt")
  let run12 := driveRequest run11.session run11.mem (lookupRequest 12 2 uid gid "dirt")
  let op20 := driveRequest run12.session run12.mem (openFlagsRequest 20 3 0x1 uid gid)
  let op21 := driveRequest op20.session op20.mem (openFlagsRequest 21 3 0x0 uid gid)
  let op22 := driveRequest op21.session op21.mem (openFlagsRequest 22 4 0x0 uid gid)
  let op23 := driveRequest op22.session op22.mem (openFlagsRequest 23 5 0x1 uid gid)
  let op24 := driveRequest op23.session op23.mem (openFlagsRequest 24 6 0x1 uid gid)
  let op25 := driveRequest op24.session op24.mem (openFlagsRequest 25 7 0x1 uid gid)
  let op26 := driveRequest op25.session op25.mem
    (openFlagsRequest 26 8 0x1 groupUid gid)
  let op27 := driveRequest op26.session op26.mem
    (openFlagsRequest 27 9 0x1 groupUid otherGid)
  let op28 := driveRequest op27.session op27.mem (openFlagsRequest 28 10 0x1 uid gid)
  let op29 := driveRequest op28.session op28.mem (openFlagsRequest 29 11 0x1 uid gid)
  let op30 := driveRequest op29.session op29.mem (openFlagsRequest 30 12 0x1 uid gid)
  let unlinkRemoved := driveRequest op30.session op30.mem
    (unlinkRequest 31 2 uid gid "removed".toUTF8)
  let setupState : Fuse.Mem.State :=
    let s1 := Fuse.Mem.putBaseEntry unlinkRemoved.mem
      { path := ["data", "target"], kind := .virtual targetContent, attr := targetRoAttr,
        openPolicy := .allow, writable := false }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "backt"], kind := .backing 9, attr := backAttr,
        openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s2
      { path := ["data", "dirt"], kind := .directory, attr := dirtDirAttr,
        openPolicy := .mode, writable := true }
  let refusalChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    run.checks
    ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let emptyNoopChecks (label : String) (unique : UInt64)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    run.checks
    ++ okEmptyChecks label run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let sess := unlinkRemoved.session
  let r40 := driveRequest sess setupState (fallocateRequest 40 1 2 2 0 uid gid)
  let s1 := r40.mem
  let s1DenyPerm := Fuse.Mem.putPolicy s1 ["data", "pol"] (.deny .perm)
  let s1DenyAcces := Fuse.Mem.putPolicy s1 ["data", "pol"] (.deny .acces)
  let r41 := driveRequest sess s1 (fallocateRequest 41 99 0 1 0x2 uid gid)
  let r42 := driveRequest sess s1 (fallocateRequest 42 3 0 1 0x2 uid gid)
  let r43 := driveRequest sess s1 (fallocateRequest 43 2 0 1 0x2 uid gid)
  let r44 := driveRequest sess s1DenyPerm
    (fallocateRequest 44 5 0 1 0x2 uid gid)
  let r45 := driveRequest sess s1DenyPerm
    (fallocateRequest 45 5 0 1 0x8 uid gid)
  let r46 := driveRequest sess s1DenyPerm
    (fallocateRequest 46 5 0 1 0x20 uid gid)
  let r47 := driveRequest sess s1DenyPerm
    (fallocateRequest 47 5 0 1 0x40 uid gid)
  let r48 := driveRequest sess s1DenyPerm
    (fallocateRequest 48 5 0 1 0x80 uid gid)
  let r49 := driveRequest sess s1DenyPerm
    (fallocateRequest 49 5 0 1 0x80000000 uid gid)
  let r50 := driveRequest sess s1DenyPerm
    (fallocateRequest 50 5 0 1 0x12 uid gid)
  let r51 := driveRequest sess s1DenyPerm
    (fallocateRequest 51 5 0 1 0x13 uid gid)
  let r52 := driveRequest sess s1 (fallocateRequest 52 4 0 1 0x2 uid gid)
  let r53 := driveRequest sess s1DenyPerm
    (fallocateRequest 53 5 0 0 0x2 uid gid)
  let r54 := driveRequest sess s1DenyPerm
    (fallocateRequest 54 5 0 0 0x8 uid gid)
  let r55 := driveRequest sess s1 (fallocateRequest 55 4 0 1 0 uid gid)
  let r56 := driveRequest sess s1 (fallocateRequest 56 9 0 1 0 uid gid)
  let r57 := driveRequest sess s1 (fallocateRequest 57 10 0 1 0 uid gid)
  let r58 := driveRequest sess s1 (fallocateRequest 58 11 0 1 0 uid gid)
  let r59 := driveRequest sess s1DenyPerm
    (fallocateRequest 59 5 0 1 0 uid gid)
  let r60 := driveRequest sess s1DenyAcces
    (fallocateRequest 60 5 0 1 0 uid gid)
  let r61 := driveRequest sess s1 (fallocateRequest 61 6 0 2 0 uid gid)
  let s2 := r61.mem
  let r62 := driveRequest sess s2 (fallocateRequest 62 6 0 1 0 groupUid gid)
  let r63 := driveRequest sess s2 (fallocateRequest 63 6 0 1 0 groupUid otherGid)
  let r64 := driveRequest sess s2 (fallocateRequest 64 7 0 2 0 groupUid gid)
  let s3 := r64.mem
  let r65 := driveRequest sess s3 (fallocateRequest 65 7 0 1 0 uid gid)
  let r66 := driveRequest sess s3 (fallocateRequest 66 7 0 1 0 groupUid otherGid)
  let r67 := driveRequest sess s3 (fallocateRequest 67 8 0 2 0 groupUid otherGid)
  let s4 := r67.mem
  let s4Allow := Fuse.Mem.putPolicy s4 ["data", "pol"] (.allow)
  let r68 := driveRequest sess s4 (fallocateRequest 68 8 0 1 0 uid gid)
  let r69 := driveRequest sess s4 (fallocateRequest 69 8 0 1 0 groupUid gid)
  let r70 := driveRequest sess s4Allow (fallocateRequest 70 5 0 2 0 uid gid)
  let s5 := r70.mem
  let r71 := driveRequest sess s5 (fallocateRequest 71 1 maxU64 2 0 uid gid)
  let r72 := driveRequest sess s5 (fallocateRequest 72 1 maxU64 2 1 uid gid)
  let r73 := driveRequest sess s5 (fallocateRequest 73 1 maxU64 2 3 uid gid)
  let r74 := driveRequest sess s5 (fallocateRequest 74 1 maxU64 0 0 uid gid)
  let cases : List CheckCase :=
    r40.checks
    ++ okEmptyChecks "WM25 first allocate fh 1" r40.result
    ++ outHeaderChecks "WM25 first allocate fh 1" 40 Fuse.outHeaderSize r40.result
    ++ [ checkEq "WM25 first allocate clock binds 1" (1 : UInt64) r40.mem.clock ]
    ++ storedEntryChecks "WM25 first allocate f" r40.mem ["data", "f"]
        (NodeKind.virtual { version := 2, data := bytesOf [1, 2, 3, 0] })
        { fAttr with size := 4, mtime := 1, ctime := 1 } OpenPolicy.mode true
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks ++ run10.checks
    ++ run11.checks ++ run12.checks ++ op20.checks ++ op21.checks ++ op22.checks
    ++ op23.checks ++ op24.checks ++ op25.checks ++ op26.checks ++ op27.checks
    ++ op28.checks ++ op29.checks ++ op30.checks ++ unlinkRemoved.checks
    ++ [ checkEq "WM25 setup data nodeid binds 2" (2 : UInt64) (entryNodeIdOf run2.result)
       , checkEq "WM25 setup f nodeid binds 3" (3 : UInt64) (entryNodeIdOf run3.result)
       , checkEq "WM25 setup target nodeid binds 5" (5 : UInt64)
           (entryNodeIdOf run5.result)
       , checkEq "WM25 setup fh 1 binds writable f"
           (some { fh := 1, nodeId := 3, payload := .writableVirtual false })
           (op20.mem.handles.findHandle? 1)
       , checkEq "WM25 setup fh 2 binds pinned f snapshot"
           (some { fh := 2, nodeId := 3, payload := .virtual fContent })
           (op21.mem.handles.findHandle? 2)
       , checkEq "WM25 setup fh 3 binds passthrough b"
           (some { fh := 3, nodeId := 4, payload := .passthrough 9 })
           (op22.mem.handles.findHandle? 3)
       , checkEq "WM25 setup fh 4 binds writable target"
           (some { fh := 4, nodeId := 5, payload := .writableVirtual false })
           (op23.mem.handles.findHandle? 4)
       , checkEq "WM25 setup fh 5 binds writable pol"
           (some { fh := 5, nodeId := 6, payload := .writableVirtual false })
           (op24.mem.handles.findHandle? 5)
       , checkEq "WM25 setup fh 6 binds writable ownerw"
           (some { fh := 6, nodeId := 7, payload := .writableVirtual false })
           (op25.mem.handles.findHandle? 6)
       , checkEq "WM25 setup fh 7 binds writable groupw"
           (some { fh := 7, nodeId := 8, payload := .writableVirtual false })
           (op26.mem.handles.findHandle? 7)
       , checkEq "WM25 setup fh 8 binds writable otherw"
           (some { fh := 8, nodeId := 9, payload := .writableVirtual false })
           (op27.mem.handles.findHandle? 8)
       , checkEq "WM25 setup fh 9 binds writable removed"
           (some { fh := 9, nodeId := 10, payload := .writableVirtual false })
           (op28.mem.handles.findHandle? 9)
       , checkEq "WM25 setup fh 10 binds writable backt"
           (some { fh := 10, nodeId := 11, payload := .writableVirtual false })
           (op29.mem.handles.findHandle? 10)
       , checkEq "WM25 setup fh 11 binds writable dirt"
           (some { fh := 11, nodeId := 12, payload := .writableVirtual false })
           (op30.mem.handles.findHandle? 11)
       , checkEq "WM25 setup nextFh binds 12" (12 : UInt64) op30.mem.handles.nextFh
       , checkEq "WM25 setup nextNodeId binds 13" (13 : NodeId) op30.mem.nextNodeId
       , checkEq "WM25 setup removed unlink returns empty"
           (some Reply.empty) (match unlinkRemoved.result with
             | .ok reply => some reply | .error _ => none)
       , checkEq "WM25 setup removed entry absent" (none : Option Entry)
           (Fuse.Provider.findEntry? unlinkRemoved.mem.provider ["data", "removed"])
       , checkEq "WM25 setup removed binding retained" (some (10 : NodeId))
           (Fuse.Mem.nodeId? unlinkRemoved.mem ["data", "removed"])
       , checkEq "WM25 setup clock binds 0" (0 : UInt64) unlinkRemoved.mem.clock ]
    ++ refusalChecks "WM25 unknown handle before mode" 41 .badf s1 r41
    ++ refusalChecks "WM25 passthrough handle before mode" 42 .nosys s1 r42
    ++ refusalChecks "WM25 snapshot handle before mode" 43 .badf s1 r43
    ++ refusalChecks "WM25 deny policy mode inval before auth" 44 .inval
        s1DenyPerm r44
    ++ refusalChecks "WM25 mode 0x8 notsupp" 45 .notsupp s1DenyPerm r45
    ++ refusalChecks "WM25 mode 0x20 notsupp" 46 .notsupp s1DenyPerm r46
    ++ refusalChecks "WM25 mode 0x40 notsupp" 47 .notsupp s1DenyPerm r47
    ++ refusalChecks "WM25 mode 0x80 notsupp" 48 .notsupp s1DenyPerm r48
    ++ refusalChecks "WM25 mode 0x80000000 notsupp" 49 .notsupp s1DenyPerm r49
    ++ refusalChecks "WM25 punch without keep-size inval" 50 .inval s1DenyPerm r50
    ++ refusalChecks "WM25 punch with zero-range notsupp" 51 .notsupp
        s1DenyPerm r51
    ++ refusalChecks "WM25 mode inval before target writability" 52 .inval s1 r52
    ++ refusalChecks "WM25 mode inval before zero length" 53 .inval s1DenyPerm r53
    ++ refusalChecks "WM25 mode notsupp before zero length" 54 .notsupp
        s1DenyPerm r54
    ++ refusalChecks "WM25 non-writable target rofs" 55 .rofs s1 r55
    ++ refusalChecks "WM25 removed binding badf" 56 .badf s1 r56
    ++ refusalChecks "WM25 backing replacement rofs" 57 .rofs s1 r57
    ++ refusalChecks "WM25 directory replacement rofs" 58 .rofs s1 r58
    ++ refusalChecks "WM25 deny perm policy refuses perm" 59 .perm
        s1DenyPerm r59
    ++ refusalChecks "WM25 deny acces policy refuses acces" 60 .acces
        s1DenyAcces r60
    ++ r61.checks
    ++ okEmptyChecks "WM25 ownerw as owner accepted" r61.result
    ++ outHeaderChecks "WM25 ownerw as owner accepted" 61 Fuse.outHeaderSize
        r61.result
    ++ [ checkEq "WM25 ownerw as owner clock binds 2" (2 : UInt64) r61.mem.clock ]
    ++ storedEntryChecks "WM25 ownerw as owner" r61.mem ["data", "ownerw"]
        (NodeKind.virtual { version := 2, data := bytesOf [1, 0] })
        { ownerwAttr with size := 2, mtime := 2, ctime := 2 } OpenPolicy.mode true
    ++ refusalChecks "WM25 ownerw as group refuses acces" 62 .acces s2 r62
    ++ refusalChecks "WM25 ownerw as other refuses acces" 63 .acces s2 r63
    ++ r64.checks
    ++ okEmptyChecks "WM25 groupw as group accepted" r64.result
    ++ outHeaderChecks "WM25 groupw as group accepted" 64 Fuse.outHeaderSize
        r64.result
    ++ [ checkEq "WM25 groupw as group clock binds 3" (3 : UInt64) r64.mem.clock ]
    ++ storedEntryChecks "WM25 groupw as group" r64.mem ["data", "groupw"]
        (NodeKind.virtual { version := 2, data := bytesOf [1, 0] })
        { groupwAttr with size := 2, mtime := 3, ctime := 3 } OpenPolicy.mode true
    ++ refusalChecks "WM25 groupw as owner refuses acces" 65 .acces s3 r65
    ++ refusalChecks "WM25 groupw as other refuses acces" 66 .acces s3 r66
    ++ r67.checks
    ++ okEmptyChecks "WM25 otherw as other accepted" r67.result
    ++ outHeaderChecks "WM25 otherw as other accepted" 67 Fuse.outHeaderSize
        r67.result
    ++ [ checkEq "WM25 otherw as other clock binds 4" (4 : UInt64) r67.mem.clock ]
    ++ storedEntryChecks "WM25 otherw as other" r67.mem ["data", "otherw"]
        (NodeKind.virtual { version := 2, data := bytesOf [1, 0] })
        { otherwAttr with size := 2, mtime := 4, ctime := 4 } OpenPolicy.mode true
    ++ refusalChecks "WM25 otherw as owner refuses acces" 68 .acces s4 r68
    ++ refusalChecks "WM25 otherw as group refuses acces" 69 .acces s4 r69
    ++ r70.checks
    ++ okEmptyChecks "WM25 pol allow accepted" r70.result
    ++ outHeaderChecks "WM25 pol allow accepted" 70 Fuse.outHeaderSize r70.result
    ++ [ checkEq "WM25 pol allow clock binds 5" (5 : UInt64) r70.mem.clock ]
    ++ storedEntryChecks "WM25 pol allow" r70.mem ["data", "pol"]
        (NodeKind.virtual { version := 2, data := bytesOf [1, 0] })
        { polAttr with size := 2, mtime := 5, ctime := 5 } OpenPolicy.allow true
    ++ refusalChecks "WM25 overflow mode 0 refuses fbig" 71 .fbig s5 r71
    ++ refusalChecks "WM25 overflow mode 1 refuses fbig" 72 .fbig s5 r72
    ++ refusalChecks "WM25 overflow mode 3 refuses fbig" 73 .fbig s5 r73
    ++ emptyNoopChecks "WM25 zero length at max offset accepted no-op" 74 s5 r74
  { name := "WM25", cases := cases }

-- WM26 -----------------------------------------------------------------------------------------

def wm26Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let maxU64 : UInt64 := 18446744073709551615
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let srcAttr : NodeAttr :=
    { ino := 20, size := 5, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let srcContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30, 40, 50] }
  let dstAttr : NodeAttr :=
    { ino := 21, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let dstContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3] }
  let overlapAttr : NodeAttr :=
    { ino := 22, size := 5, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let overlapContent : VirtualContent := { version := 1, data := bytesOf [1, 2, 3, 4, 5] }
  let g1Attr : NodeAttr :=
    { ino := 23, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let g1Content : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "src"], kind := .virtual srcContent, attr := srcAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "dst"], kind := .virtual dstContent, attr := dstAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "overlap"], kind := .virtual overlapContent,
        attr := overlapAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s4
      { path := ["data", "g1"], kind := .virtual g1Content, attr := g1Attr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "src")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "dst")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "overlap")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "g1")
  let linkRun := driveRequest run6.session run6.mem
    (linkExtRequest 7 2 6 uid gid "g2".toUTF8)
  let op8 := driveRequest linkRun.session linkRun.mem (openFlagsRequest 8 3 0x0 uid gid)
  let op9 := driveRequest op8.session op8.mem (openFlagsRequest 9 4 0x1 uid gid)
  let op10 := driveRequest op9.session op9.mem (openFlagsRequest 10 3 0x1 uid gid)
  let op11 := driveRequest op10.session op10.mem (openFlagsRequest 11 4 0x0 uid gid)
  let op12 := driveRequest op11.session op11.mem (openFlagsRequest 12 5 0x1 uid gid)
  let op13 := driveRequest op12.session op12.mem (openFlagsRequest 13 6 0x1 uid gid)
  let r20 := driveRequest op13.session op13.mem
    (copyFileRangeRequest 20 1 1 4 2 2 3 0 uid gid)
  let r21 := driveRequest r20.session r20.mem (readRequest 21 2 0 16 uid gid)
  let r22 := driveRequest r21.session r21.mem (readRequest 22 4 0 16 uid gid)
  let r23 := driveRequest r22.session r22.mem (openFlagsRequest 23 4 0x0 uid gid)
  let r24 := driveRequest r23.session r23.mem (readRequest 24 7 0 16 uid gid)
  let r25 := driveRequest r24.session r24.mem
    (copyFileRangeRequest 25 3 0 4 2 0 2 0 uid gid)
  let r26 := driveRequest r25.session r25.mem
    (copyFileRangeRequest 26 1 5 4 2 0 3 0 uid gid)
  let r27 := driveRequest r26.session r26.mem
    (copyFileRangeRequest 27 1 10 4 2 0 3 0 uid gid)
  let r28 := driveRequest r27.session r27.mem
    (copyFileRangeRequest 28 1 0 4 2 0 0 0 uid gid)
  let r29 := driveRequest r28.session r28.mem
    (copyFileRangeRequest 29 1 5 4 2 maxU64 1 0 uid gid)
  let r30 := driveRequest r29.session r29.mem
    (copyFileRangeRequest 30 1 0 4 2 maxU64 2 0 uid gid)
  let r31 := driveRequest r30.session r30.mem
    (copyFileRangeRequest 31 1 0 4 2 8 2 0 uid gid)
  let r32 := driveRequest r31.session r31.mem (readRequest 32 2 0 16 uid gid)
  let r33 := driveRequest r32.session r32.mem
    (writeRequest 33 3 0 1 (bytesOf [99]) uid gid)
  let r34 := driveRequest r33.session r33.mem
    (copyFileRangeRequest 34 3 0 4 2 0 1 0 uid gid)
  let r35 := driveRequest r34.session r34.mem
    (copyFileRangeRequest 35 5 1 5 5 0 4 0 uid gid)
  let r36 := driveRequest r35.session r35.mem (readRequest 36 5 0 16 uid gid)
  let r37 := driveRequest r36.session r36.mem
    (copyFileRangeRequest 37 1 0 6 6 1 2 0 uid gid)
  let r38 := driveRequest r37.session r37.mem (openFlagsRequest 38 6 0x0 uid gid)
  let r39 := driveRequest r38.session r38.mem (readRequest 39 8 0 16 uid gid)
  let dstContent2 : VirtualContent :=
    { version := 2, data := bytesOf [1, 2, 20, 30, 40] }
  let dstContent3 : VirtualContent :=
    { version := 3, data := bytesOf [10, 20, 20, 30, 40] }
  let dstContent4 : VirtualContent :=
    { version := 4, data := bytesOf [10, 20, 20, 30, 40, 0, 0, 0, 10, 20] }
  let dstContent5 : VirtualContent :=
    { version := 5, data := bytesOf [99, 20, 20, 30, 40, 0, 0, 0, 10, 20] }
  let overlapContent2 : VirtualContent :=
    { version := 2, data := bytesOf [2, 3, 4, 5, 5] }
  let gContent2 : VirtualContent := { version := 2, data := bytesOf [1, 10, 20] }
  let cases : List CheckCase :=
    r20.checks
    ++ okWriteChecks "WM26 snapshot source copy" 3 r20.result
    ++ outHeaderChecks "WM26 snapshot source copy" 20
        (Fuse.outHeaderSize + Fuse.writeOutSize) r20.result
    ++ [ checkEq "WM26 snapshot source copy clock binds 2" (2 : UInt64)
          r20.mem.clock ]
    ++ storedEntryChecks "WM26 snapshot source copy" r20.mem ["data", "dst"]
        (NodeKind.virtual dstContent2)
        { dstAttr with size := 5, mtime := 2, ctime := 2 } OpenPolicy.mode true
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ linkRun.checks ++ op8.checks ++ op9.checks ++ op10.checks
    ++ op11.checks ++ op12.checks ++ op13.checks
    ++ [ checkEq "WM26 setup data nodeid binds 2" (2 : UInt64)
          (entryNodeIdOf run2.result)
       , checkEq "WM26 setup src nodeid binds 3" (3 : UInt64)
          (entryNodeIdOf run3.result)
       , checkEq "WM26 setup dst nodeid binds 4" (4 : UInt64)
          (entryNodeIdOf run4.result)
       , checkEq "WM26 setup overlap nodeid binds 5" (5 : UInt64)
          (entryNodeIdOf run5.result)
       , checkEq "WM26 setup g1 nodeid binds 6" (6 : UInt64)
          (entryNodeIdOf run6.result)
       , checkEq "WM26 setup link returns entry on shared node 6"
          (some (6 : UInt64)) (replyEntry? linkRun.result |>.map (fun entry => entry.nodeid))
       , checkEq "WM26 setup clock binds 1" (1 : UInt64) linkRun.mem.clock
       , checkEq "WM26 setup g2 binding binds 6" (some (6 : NodeId))
          (Fuse.Mem.nodeId? linkRun.mem ["data", "g2"])
       , checkEq "WM26 setup fh 1 binds pinned src snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual srcContent })
          (op8.mem.handles.findHandle? 1)
       , checkEq "WM26 setup fh 2 binds writable dst"
          (some { fh := 2, nodeId := 4, payload := .writableVirtual false })
          (op9.mem.handles.findHandle? 2)
       , checkEq "WM26 setup fh 3 binds writable src"
          (some { fh := 3, nodeId := 3, payload := .writableVirtual false })
          (op10.mem.handles.findHandle? 3)
       , checkEq "WM26 setup fh 4 binds pinned dst snapshot"
          (some { fh := 4, nodeId := 4, payload := .virtual dstContent })
          (op11.mem.handles.findHandle? 4)
       , checkEq "WM26 setup fh 5 binds writable overlap"
          (some { fh := 5, nodeId := 5, payload := .writableVirtual false })
          (op12.mem.handles.findHandle? 5)
       , checkEq "WM26 setup fh 6 binds writable g1"
          (some { fh := 6, nodeId := 6, payload := .writableVirtual false })
          (op13.mem.handles.findHandle? 6)
       , checkEq "WM26 setup nextFh binds 7" (7 : UInt64) op13.mem.handles.nextFh
       , checkEq "WM26 setup nextNodeId binds 7" (7 : NodeId) op13.mem.nextNodeId ]
    ++ storedEntryChecks "WM26 setup linked g1" op13.mem ["data", "g1"]
        (NodeKind.virtual g1Content) { g1Attr with nlink := 2, ctime := 1 }
        OpenPolicy.mode true
    ++ storedEntryChecks "WM26 setup linked g2" op13.mem ["data", "g2"]
        (NodeKind.virtual g1Content) { g1Attr with nlink := 2, ctime := 1 }
        OpenPolicy.mode true
    ++ r21.checks
    ++ okDataChecks "WM26 read dst after snapshot copy" r21.result (fun bytes =>
        [ checkBytesEq "WM26 read dst after snapshot copy binds copied bytes"
            (bytesOf [1, 2, 20, 30, 40]) bytes ])
    ++ outHeaderChecks "WM26 read dst after snapshot copy" 21
        (Fuse.outHeaderSize + 5) r21.result
    ++ [ checkEq "WM26 read dst after snapshot copy leaves state unchanged"
          r20.mem r21.mem ]
    ++ r22.checks
    ++ okDataChecks "WM26 read pinned dst snapshot" r22.result (fun bytes =>
        [ checkBytesEq "WM26 read pinned dst snapshot binds old bytes"
            (bytesOf [1, 2, 3]) bytes ])
    ++ outHeaderChecks "WM26 read pinned dst snapshot" 22
        (Fuse.outHeaderSize + 3) r22.result
    ++ [ checkEq "WM26 read pinned dst snapshot leaves state unchanged"
          r21.mem r22.mem ]
    ++ r23.checks
    ++ okOpenChecks "WM26 fresh read open dst" r23.result (fun out =>
        [ checkEq "WM26 fresh read open dst fh binds 7" (7 : UInt64) out.fh ])
    ++ outHeaderChecks "WM26 fresh read open dst" 23
        (Fuse.outHeaderSize + Fuse.openOutSize) r23.result
    ++ [ checkEq "WM26 fresh read open dst handle binds new content"
          (some { fh := 7, nodeId := 4, payload := .virtual dstContent2 })
          (r23.mem.handles.findHandle? 7)
       , checkEq "WM26 fresh read open dst nextFh binds 8" (8 : UInt64)
          r23.mem.handles.nextFh ]
    ++ r24.checks
    ++ okDataChecks "WM26 read fresh dst handle" r24.result (fun bytes =>
        [ checkBytesEq "WM26 read fresh dst handle binds copied bytes"
            (bytesOf [1, 2, 20, 30, 40]) bytes ])
    ++ outHeaderChecks "WM26 read fresh dst handle" 24
        (Fuse.outHeaderSize + 5) r24.result
    ++ [ checkEq "WM26 read fresh dst handle leaves state unchanged" r23.mem
          r24.mem ]
    ++ r25.checks
    ++ okWriteChecks "WM26 live source copy" 2 r25.result
    ++ outHeaderChecks "WM26 live source copy" 25
        (Fuse.outHeaderSize + Fuse.writeOutSize) r25.result
    ++ [ checkEq "WM26 live source copy clock binds 3" (3 : UInt64) r25.mem.clock ]
    ++ storedEntryChecks "WM26 live source copy dst" r25.mem ["data", "dst"]
        (NodeKind.virtual dstContent3)
        { dstAttr with size := 5, mtime := 3, ctime := 3 } OpenPolicy.mode true
    ++ storedEntryChecks "WM26 live source copy source unchanged"
        r25.mem ["data", "src"] (NodeKind.virtual srcContent) srcAttr
        OpenPolicy.mode true
    ++ r26.checks
    ++ okWriteChecks "WM26 copy at EOF is zero write" 0 r26.result
    ++ outHeaderChecks "WM26 copy at EOF is zero write" 26
        (Fuse.outHeaderSize + Fuse.writeOutSize) r26.result
    ++ [ checkEq "WM26 copy at EOF leaves state unchanged" r25.mem r26.mem ]
    ++ r27.checks
    ++ okWriteChecks "WM26 copy past EOF is zero write" 0 r27.result
    ++ outHeaderChecks "WM26 copy past EOF is zero write" 27
        (Fuse.outHeaderSize + Fuse.writeOutSize) r27.result
    ++ [ checkEq "WM26 copy past EOF leaves state unchanged" r26.mem r27.mem ]
    ++ r28.checks
    ++ okWriteChecks "WM26 copy zero length is zero write" 0 r28.result
    ++ outHeaderChecks "WM26 copy zero length is zero write" 28
        (Fuse.outHeaderSize + Fuse.writeOutSize) r28.result
    ++ [ checkEq "WM26 copy zero length leaves state unchanged" r27.mem r28.mem ]
    ++ r29.checks
    ++ okWriteChecks "WM26 EOF copy precedes overflow" 0 r29.result
    ++ outHeaderChecks "WM26 EOF copy precedes overflow" 29
        (Fuse.outHeaderSize + Fuse.writeOutSize) r29.result
    ++ [ checkEq "WM26 EOF copy precedes overflow leaves state unchanged"
          r28.mem r29.mem ]
    ++ r30.checks
    ++ errorReplyChecks "WM26 destination overflow refuses fbig" .fbig r30.result
    ++ outHeaderChecks "WM26 destination overflow refuses fbig" 30
        Fuse.outHeaderSize r30.result
    ++ [ checkEq "WM26 destination overflow leaves state unchanged" r29.mem
          r30.mem ]
    ++ r31.checks
    ++ okWriteChecks "WM26 gap extension copy" 2 r31.result
    ++ outHeaderChecks "WM26 gap extension copy" 31
        (Fuse.outHeaderSize + Fuse.writeOutSize) r31.result
    ++ [ checkEq "WM26 gap extension copy clock binds 4" (4 : UInt64)
          r31.mem.clock ]
    ++ storedEntryChecks "WM26 gap extension copy dst" r31.mem ["data", "dst"]
        (NodeKind.virtual dstContent4)
        { dstAttr with size := 10, mtime := 4, ctime := 4 } OpenPolicy.mode true
    ++ r32.checks
    ++ okDataChecks "WM26 read extended dst" r32.result (fun bytes =>
        [ checkBytesEq "WM26 read extended dst binds ten bytes"
            (bytesOf [10, 20, 20, 30, 40, 0, 0, 0, 10, 20]) bytes ])
    ++ outHeaderChecks "WM26 read extended dst" 32 (Fuse.outHeaderSize + 10)
        r32.result
    ++ [ checkEq "WM26 read extended dst leaves state unchanged" r31.mem r32.mem ]
    ++ r33.checks
    ++ okWriteChecks "WM26 write live source" 1 r33.result
    ++ outHeaderChecks "WM26 write live source" 33
        (Fuse.outHeaderSize + Fuse.writeOutSize) r33.result
    ++ [ checkEq "WM26 write live source clock binds 5" (5 : UInt64) r33.mem.clock ]
    ++ storedEntryChecks "WM26 write live source" r33.mem ["data", "src"]
        (NodeKind.virtual { version := 2, data := bytesOf [99, 20, 30, 40, 50] })
        { srcAttr with mtime := 5, ctime := 5 } OpenPolicy.mode true
    ++ r34.checks
    ++ okWriteChecks "WM26 copy fresh live source byte" 1 r34.result
    ++ outHeaderChecks "WM26 copy fresh live source byte" 34
        (Fuse.outHeaderSize + Fuse.writeOutSize) r34.result
    ++ [ checkEq "WM26 copy fresh live source byte clock binds 6" (6 : UInt64)
          r34.mem.clock ]
    ++ storedEntryChecks "WM26 copy fresh live source byte dst" r34.mem
        ["data", "dst"] (NodeKind.virtual dstContent5)
        { dstAttr with size := 10, mtime := 6, ctime := 6 } OpenPolicy.mode true
    ++ r35.checks
    ++ okWriteChecks "WM26 same-handle overlap copy" 4 r35.result
    ++ outHeaderChecks "WM26 same-handle overlap copy" 35
        (Fuse.outHeaderSize + Fuse.writeOutSize) r35.result
    ++ [ checkEq "WM26 same-handle overlap copy clock binds 7" (7 : UInt64)
          r35.mem.clock ]
    ++ storedEntryChecks "WM26 same-handle overlap copy" r35.mem
        ["data", "overlap"] (NodeKind.virtual overlapContent2)
        { overlapAttr with mtime := 7, ctime := 7 } OpenPolicy.mode true
    ++ r36.checks
    ++ okDataChecks "WM26 read overlap result" r36.result (fun bytes =>
        [ checkBytesEq "WM26 read overlap result binds captured bytes"
            (bytesOf [2, 3, 4, 5, 5]) bytes ])
    ++ outHeaderChecks "WM26 read overlap result" 36 (Fuse.outHeaderSize + 5)
        r36.result
    ++ [ checkEq "WM26 read overlap result leaves state unchanged" r35.mem
          r36.mem ]
    ++ r37.checks
    ++ okWriteChecks "WM26 hard-link destination copy" 2 r37.result
    ++ outHeaderChecks "WM26 hard-link destination copy" 37
        (Fuse.outHeaderSize + Fuse.writeOutSize) r37.result
    ++ [ checkEq "WM26 hard-link destination copy clock binds 8" (8 : UInt64)
          r37.mem.clock ]
    ++ storedEntryChecks "WM26 hard-link destination g1" r37.mem ["data", "g1"]
        (NodeKind.virtual gContent2)
        { g1Attr with nlink := 2, size := 3, mtime := 8, ctime := 8 }
        OpenPolicy.mode true
    ++ storedEntryChecks "WM26 hard-link destination g2" r37.mem ["data", "g2"]
        (NodeKind.virtual gContent2)
        { g1Attr with nlink := 2, size := 3, mtime := 8, ctime := 8 }
        OpenPolicy.mode true
    ++ r38.checks
    ++ okOpenChecks "WM26 fresh read open shared g node" r38.result (fun out =>
        [ checkEq "WM26 fresh read open shared g node fh binds 8" (8 : UInt64)
            out.fh ])
    ++ outHeaderChecks "WM26 fresh read open shared g node" 38
        (Fuse.outHeaderSize + Fuse.openOutSize) r38.result
    ++ [ checkEq "WM26 fresh read open shared g node handle binds content"
          (some { fh := 8, nodeId := 6, payload := .virtual gContent2 })
          (r38.mem.handles.findHandle? 8)
       , checkEq "WM26 fresh read open shared g node nextFh binds 9" (9 : UInt64)
          r38.mem.handles.nextFh ]
    ++ r39.checks
    ++ okDataChecks "WM26 read shared g node" r39.result (fun bytes =>
        [ checkBytesEq "WM26 read shared g node binds copied bytes"
            (bytesOf [1, 10, 20]) bytes ])
    ++ outHeaderChecks "WM26 read shared g node" 39 (Fuse.outHeaderSize + 3)
        r39.result
    ++ [ checkEq "WM26 read shared g node leaves state unchanged" r38.mem r39.mem ]
  { name := "WM26", cases := cases }

-- WM27 -----------------------------------------------------------------------------------------

def wm27Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let maxU64 : UInt64 := 18446744073709551615
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let srcAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let srcContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30] }
  let dstAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 11, mtimeNsec := 0 }
  let dstContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let roAttr : NodeAttr :=
    { ino := 22, size := 1, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 12, mtimeNsec := 0 }
  let roContent : VirtualContent := { version := 1, data := bytesOf [3] }
  let bAttr : NodeAttr :=
    { ino := 23, size := 40, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let targetAttr : NodeAttr :=
    { ino := 24, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let targetContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let targetRoAttr : NodeAttr :=
    { ino := 24, size := 1, mode := 0o777, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let targetDirAttr : NodeAttr :=
    { ino := 24, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let removedAttr : NodeAttr :=
    { ino := 25, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let removedContent : VirtualContent := { version := 1, data := bytesOf [1] }
  let src2Attr : NodeAttr :=
    { ino := 26, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let src2Content : VirtualContent := { version := 1, data := bytesOf [10, 20, 30] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "src"], kind := .virtual srcContent, attr := srcAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "dst"], kind := .virtual dstContent, attr := dstAttr,
        openPolicy := .mode, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "ro"], kind := .virtual roContent, attr := roAttr,
        openPolicy := .allow, writable := false }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "b"], kind := .backing 42, attr := bAttr,
        openPolicy := .mode, writable := false }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "target"], kind := .virtual targetContent,
        attr := targetAttr, openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "removed"], kind := .virtual removedContent,
        attr := removedAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s7
      { path := ["data", "src2"], kind := .virtual src2Content, attr := src2Attr,
        openPolicy := .mode, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "src")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "dst")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "b")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "target")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "removed")
  let run8 := driveRequest run7.session run7.mem (lookupRequest 8 2 uid gid "src2")
  let op9 := driveRequest run8.session run8.mem (openFlagsRequest 9 3 0x0 uid gid)
  let op10 := driveRequest op9.session op9.mem (openFlagsRequest 10 4 0x1 uid gid)
  let op11 := driveRequest op10.session op10.mem (openFlagsRequest 11 5 0x0 uid gid)
  let op12 := driveRequest op11.session op11.mem (openFlagsRequest 12 3 0x1 uid gid)
  let op13 := driveRequest op12.session op12.mem (openFlagsRequest 13 4 0x0 uid gid)
  let op14 := driveRequest op13.session op13.mem (openFlagsRequest 14 6 0x1 uid gid)
  let op15 := driveRequest op14.session op14.mem (openFlagsRequest 15 7 0x1 uid gid)
  let op16 := driveRequest op15.session op15.mem (openFlagsRequest 16 8 0x1 uid gid)
  let unlinkRun := driveRequest op16.session op16.mem
    (unlinkRequest 17 2 uid gid "removed".toUTF8)
  let stateS0 : Fuse.Mem.State := unlinkRun.mem
  let r20 := driveRequest unlinkRun.session stateS0
    (copyFileRangeRequest 20 1 0 4 2 0 1 0 uid gid)
  let stateS1 : Fuse.Mem.State := r20.mem
  let sess := r20.session
  let targetRoEntry : Provider.Entry :=
    { path := ["data", "target"], kind := .virtual targetContent, attr := targetRoAttr,
      openPolicy := .allow, writable := false }
  let targetBackEntry : Provider.Entry :=
    { path := ["data", "target"], kind := .backing 9,
      attr := { targetAttr with size := 40 }, openPolicy := .mode, writable := true }
  let targetDirEntry : Provider.Entry :=
    { path := ["data", "target"], kind := .directory, attr := targetDirAttr,
      openPolicy := .mode, writable := true }
  let src2RoEntry : Provider.Entry :=
    { path := ["data", "src2"], kind := .virtual src2Content,
      attr := { src2Attr with mode := 0o777 }, openPolicy := .allow, writable := false }
  let src2BackEntry : Provider.Entry :=
    { path := ["data", "src2"], kind := .backing 9,
      attr := { src2Attr with size := 40 }, openPolicy := .mode, writable := false }
  let sTargetRo := Fuse.Mem.putBaseEntry stateS1 targetRoEntry
  let sTargetBack := Fuse.Mem.putBaseEntry stateS1 targetBackEntry
  let sTargetDir := Fuse.Mem.putBaseEntry stateS1 targetDirEntry
  let sSrc2Ro := Fuse.Mem.putBaseEntry stateS1 src2RoEntry
  let sSrc2Back := Fuse.Mem.putBaseEntry stateS1 src2BackEntry
  let src2RemovedRun := driveRequest sess stateS1
    (unlinkRequest 18 2 uid gid "src2".toUTF8)
  let sSrc2Removed : Fuse.Mem.State := src2RemovedRun.mem
  let sCombined := Fuse.Mem.putBaseEntry sSrc2Removed targetRoEntry
  let refusalChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    run.checks
    ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let zeroWriteChecks (label : String) (unique : UInt64)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    run.checks
    ++ okWriteChecks label 0 run.result
    ++ outHeaderChecks label unique (Fuse.outHeaderSize + Fuse.writeOutSize)
        run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let r30 := driveRequest sess stateS1
    (copyFileRangeRequest 30 1 0 4 2 0 1 1 uid gid)
  let r31 := driveRequest sess stateS1
    (copyFileRangeRequest 31 1 0 4 2 0 1 2 uid gid)
  let r32 := driveRequest sess stateS1
    (copyFileRangeRequest 32 99 0 4 99 0 1 1 uid gid)
  let r33 := driveRequest sess stateS1
    (copyFileRangeRequest 33 99 0 4 2 0 1 0 uid gid)
  let r34 := driveRequest sess stateS1
    (copyFileRangeRequest 34 3 0 4 2 0 1 0 uid gid)
  let r35 := driveRequest sess sSrc2Ro
    (copyFileRangeRequest 35 8 0 4 2 0 1 0 uid gid)
  let r36 := driveRequest sess sSrc2Back
    (copyFileRangeRequest 36 8 0 4 2 0 1 0 uid gid)
  let r37 := driveRequest sess sSrc2Removed
    (copyFileRangeRequest 37 8 0 4 2 0 1 0 uid gid)
  let r38 := driveRequest sess stateS1
    (copyFileRangeRequest 38 1 0 4 99 0 1 0 uid gid)
  let r39 := driveRequest sess stateS1
    (copyFileRangeRequest 39 1 0 4 3 0 1 0 uid gid)
  let r40 := driveRequest sess stateS1
    (copyFileRangeRequest 40 1 0 4 5 0 1 0 uid gid)
  let r41 := driveRequest sess stateS1
    (copyFileRangeRequest 41 1 0 999 99 0 1 0 uid gid)
  let r42 := driveRequest sess stateS1
    (copyFileRangeRequest 42 1 0 999 3 0 1 0 uid gid)
  let r43 := driveRequest sess stateS1
    (copyFileRangeRequest 43 1 0 999 5 0 1 0 uid gid)
  let r44 := driveRequest sess stateS1
    (copyFileRangeRequest 44 1 0 999 2 0 1 0 uid gid)
  let r45 := driveRequest sess stateS1
    (copyFileRangeRequest 45 1 0 999 2 0 0 0 uid gid)
  let r46 := driveRequest sess sCombined
    (copyFileRangeRequest 46 8 0 6 6 0 1 0 uid gid)
  let r47 := driveRequest sess stateS1
    (copyFileRangeRequest 47 1 0 7 7 0 1 0 uid gid)
  let r48 := driveRequest sess sTargetRo
    (copyFileRangeRequest 48 1 0 6 6 0 1 0 uid gid)
  let r49 := driveRequest sess sTargetBack
    (copyFileRangeRequest 49 1 0 6 6 0 1 0 uid gid)
  let r50 := driveRequest sess sTargetDir
    (copyFileRangeRequest 50 1 0 6 6 0 1 0 uid gid)
  let r51 := driveRequest sess stateS1
    (copyFileRangeRequest 51 1 3 4 2 0 3 0 uid gid)
  let r52 := driveRequest sess stateS1
    (copyFileRangeRequest 52 1 0 4 2 0 0 0 uid gid)
  let r53 := driveRequest sess stateS1
    (copyFileRangeRequest 53 1 3 4 2 maxU64 1 0 uid gid)
  let r54 := driveRequest sess stateS1
    (copyFileRangeRequest 54 1 0 4 2 maxU64 1 0 uid gid)
  let cases : List CheckCase :=
    r20.checks
    ++ okWriteChecks "WM27 positive control copy" 1 r20.result
    ++ outHeaderChecks "WM27 positive control copy" 20
        (Fuse.outHeaderSize + Fuse.writeOutSize) r20.result
    ++ [ checkEq "WM27 positive control copy clock binds 1" (1 : UInt64)
          r20.mem.clock ]
    ++ storedEntryChecks "WM27 positive control copy" r20.mem ["data", "dst"]
        (NodeKind.virtual { version := 2, data := bytesOf [10, 2] })
        { dstAttr with mtime := 1, ctime := 1 } OpenPolicy.mode true
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ op9.checks ++ op10.checks
    ++ op11.checks ++ op12.checks ++ op13.checks ++ op14.checks ++ op15.checks
    ++ op16.checks ++ unlinkRun.checks
    ++ [ checkEq "WM27 setup data nodeid binds 2" (2 : UInt64)
          (entryNodeIdOf run2.result)
       , checkEq "WM27 setup src nodeid binds 3" (3 : UInt64)
          (entryNodeIdOf run3.result)
       , checkEq "WM27 setup dst nodeid binds 4" (4 : UInt64)
          (entryNodeIdOf run4.result)
       , checkEq "WM27 setup b nodeid binds 5" (5 : UInt64)
          (entryNodeIdOf run5.result)
       , checkEq "WM27 setup target nodeid binds 6" (6 : UInt64)
          (entryNodeIdOf run6.result)
       , checkEq "WM27 setup removed nodeid binds 7" (7 : UInt64)
          (entryNodeIdOf run7.result)
       , checkEq "WM27 setup src2 nodeid binds 8" (8 : UInt64)
          (entryNodeIdOf run8.result)
       , checkEq "WM27 setup fh 1 binds pinned src snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual srcContent })
          (op9.mem.handles.findHandle? 1)
       , checkEq "WM27 setup fh 2 binds writable dst"
          (some { fh := 2, nodeId := 4, payload := .writableVirtual false })
          (op10.mem.handles.findHandle? 2)
       , checkEq "WM27 setup fh 3 binds passthrough b"
          (some { fh := 3, nodeId := 5, payload := .passthrough 42 })
          (op11.mem.handles.findHandle? 3)
       , checkEq "WM27 setup fh 4 binds writable src"
          (some { fh := 4, nodeId := 3, payload := .writableVirtual false })
          (op12.mem.handles.findHandle? 4)
       , checkEq "WM27 setup fh 5 binds pinned dst snapshot"
          (some { fh := 5, nodeId := 4, payload := .virtual dstContent })
          (op13.mem.handles.findHandle? 5)
       , checkEq "WM27 setup fh 6 binds writable target"
          (some { fh := 6, nodeId := 6, payload := .writableVirtual false })
          (op14.mem.handles.findHandle? 6)
       , checkEq "WM27 setup fh 7 binds writable removed"
          (some { fh := 7, nodeId := 7, payload := .writableVirtual false })
          (op15.mem.handles.findHandle? 7)
       , checkEq "WM27 setup fh 8 binds writable src2"
          (some { fh := 8, nodeId := 8, payload := .writableVirtual false })
          (op16.mem.handles.findHandle? 8)
       , checkEq "WM27 setup nextFh binds 9" (9 : UInt64) op16.mem.handles.nextFh
       , checkEq "WM27 setup nextNodeId binds 9" (9 : NodeId) op16.mem.nextNodeId
       , checkEq "WM27 setup removed unlink returns empty"
          (some Reply.empty) (match unlinkRun.result with
            | .ok reply => some reply | .error _ => none)
       , checkEq "WM27 setup removed entry absent" (none : Option Entry)
          (Fuse.Provider.findEntry? unlinkRun.mem.provider ["data", "removed"])
       , checkEq "WM27 setup removed binding retained" (some (7 : NodeId))
          (Fuse.Mem.nodeId? unlinkRun.mem ["data", "removed"])
       , checkEq "WM27 setup clock binds 0" (0 : UInt64) unlinkRun.mem.clock ]
    ++ refusalChecks "WM27 flags 1 refuses inval" 30 .inval stateS1 r30
    ++ refusalChecks "WM27 flags 2 refuses inval" 31 .inval stateS1 r31
    ++ refusalChecks "WM27 flags inval precedes unknown handles" 32 .inval
        stateS1 r32
    ++ refusalChecks "WM27 unknown source handle badf" 33 .badf stateS1 r33
    ++ refusalChecks "WM27 passthrough source nosys" 34 .nosys stateS1 r34
    ++ refusalChecks "WM27 non-writable live source badf" 35 .badf sSrc2Ro r35
    ++ refusalChecks "WM27 backing live source badf" 36 .badf sSrc2Back r36
    ++ refusalChecks "WM27 removed live source badf" 37 .badf sSrc2Removed r37
    ++ refusalChecks "WM27 unknown destination handle badf" 38 .badf stateS1 r38
    ++ refusalChecks "WM27 passthrough destination nosys" 39 .nosys stateS1 r39
    ++ refusalChecks "WM27 snapshot destination badf" 40 .badf stateS1 r40
    ++ refusalChecks "WM27 unknown destination precedes nodeid" 41 .badf
        stateS1 r41
    ++ refusalChecks "WM27 passthrough destination precedes nodeid" 42 .nosys
        stateS1 r42
    ++ refusalChecks "WM27 snapshot destination precedes nodeid" 43 .badf
        stateS1 r43
    ++ refusalChecks "WM27 destination nodeid mismatch inval" 44 .inval
        stateS1 r44
    ++ refusalChecks "WM27 nodeid mismatch precedes zero length" 45 .inval
        stateS1 r45
    ++ refusalChecks "WM27 source data error precedes destination entry" 46 .badf
        sCombined r46
    ++ refusalChecks "WM27 removed destination badf" 47 .badf stateS1 r47
    ++ refusalChecks "WM27 non-writable destination rofs" 48 .rofs sTargetRo r48
    ++ refusalChecks "WM27 backing destination rofs" 49 .rofs sTargetBack r49
    ++ refusalChecks "WM27 directory destination rofs" 50 .rofs sTargetDir r50
    ++ zeroWriteChecks "WM27 source at EOF is zero write" 51 stateS1 r51
    ++ zeroWriteChecks "WM27 zero length is zero write" 52 stateS1 r52
    ++ zeroWriteChecks "WM27 EOF copy precedes overflow" 53 stateS1 r53
    ++ refusalChecks "WM27 destination overflow refuses fbig" 54 .fbig stateS1 r54
  { name := "WM27", cases := cases }

-- WM28 -----------------------------------------------------------------------------------------

def wm28Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let groupUid : UInt32 := 1500
  let otherGid : UInt32 := 3000
  let dataAttr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let srcAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
  let srcContent : VirtualContent := { version := 1, data := bytesOf [10, 20, 30] }
  let denyAttr : NodeAttr :=
    { ino := 21, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 13, mtimeNsec := 0 }
  let denyContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let denyaccAttr : NodeAttr :=
    { ino := 22, size := 2, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 14, mtimeNsec := 0 }
  let denyaccContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let ownerwAttr : NodeAttr :=
    { ino := 23, size := 2, mode := 0o200, nlink := 1, uid := 1000, gid := 2000,
      mtime := 15, mtimeNsec := 0 }
  let ownerwContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let groupwAttr : NodeAttr :=
    { ino := 24, size := 2, mode := 0o020, nlink := 1, uid := 1000, gid := 2000,
      mtime := 16, mtimeNsec := 0 }
  let groupwContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let otherwAttr : NodeAttr :=
    { ino := 25, size := 2, mode := 0o002, nlink := 1, uid := 1000, gid := 2000,
      mtime := 17, mtimeNsec := 0 }
  let otherwContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let allowAttr : NodeAttr :=
    { ino := 26, size := 2, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 18, mtimeNsec := 0 }
  let allowContent : VirtualContent := { version := 1, data := bytesOf [1, 2] }
  let state : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["data"], kind := .directory, attr := dataAttr,
        openPolicy := .mode, writable := true }
    let s2 := Fuse.Mem.putBaseEntry s1
      { path := ["data", "src"], kind := .virtual srcContent, attr := srcAttr,
        openPolicy := .mode, writable := true }
    let s3 := Fuse.Mem.putBaseEntry s2
      { path := ["data", "deny"], kind := .virtual denyContent, attr := denyAttr,
        openPolicy := .allow, writable := true }
    let s4 := Fuse.Mem.putBaseEntry s3
      { path := ["data", "denyacc"], kind := .virtual denyaccContent,
        attr := denyaccAttr, openPolicy := .allow, writable := true }
    let s5 := Fuse.Mem.putBaseEntry s4
      { path := ["data", "ownerw"], kind := .virtual ownerwContent,
        attr := ownerwAttr, openPolicy := .mode, writable := true }
    let s6 := Fuse.Mem.putBaseEntry s5
      { path := ["data", "groupw"], kind := .virtual groupwContent,
        attr := groupwAttr, openPolicy := .mode, writable := true }
    let s7 := Fuse.Mem.putBaseEntry s6
      { path := ["data", "otherw"], kind := .virtual otherwContent,
        attr := otherwAttr, openPolicy := .mode, writable := true }
    Fuse.Mem.putBaseEntry s7
      { path := ["data", "allow"], kind := .virtual allowContent, attr := allowAttr,
        openPolicy := .allow, writable := true }
  let initRun := driveInit (initRequest 1)
  let run2 := driveRequest initRun.session state (lookupRequest 2 1 uid gid "data")
  let run3 := driveRequest run2.session run2.mem (lookupRequest 3 2 uid gid "src")
  let run4 := driveRequest run3.session run3.mem (lookupRequest 4 2 uid gid "deny")
  let run5 := driveRequest run4.session run4.mem (lookupRequest 5 2 uid gid "denyacc")
  let run6 := driveRequest run5.session run5.mem (lookupRequest 6 2 uid gid "ownerw")
  let run7 := driveRequest run6.session run6.mem (lookupRequest 7 2 uid gid "groupw")
  let run8 := driveRequest run7.session run7.mem (lookupRequest 8 2 uid gid "otherw")
  let run9 := driveRequest run8.session run8.mem (lookupRequest 9 2 uid gid "allow")
  let op10 := driveRequest run9.session run9.mem (openFlagsRequest 10 3 0x0 uid gid)
  let op11 := driveRequest op10.session op10.mem (openFlagsRequest 11 4 0x1 uid gid)
  let op12 := driveRequest op11.session op11.mem (openFlagsRequest 12 5 0x1 uid gid)
  let op13 := driveRequest op12.session op12.mem (openFlagsRequest 13 6 0x1 uid gid)
  let op14 := driveRequest op13.session op13.mem
    (openFlagsRequest 14 7 0x1 groupUid gid)
  let op15 := driveRequest op14.session op14.mem
    (openFlagsRequest 15 8 0x1 groupUid otherGid)
  let op16 := driveRequest op15.session op15.mem (openFlagsRequest 16 9 0x1 uid gid)
  let stateS0 : Fuse.Mem.State := op16.mem
  let sess := op16.session
  let sDenyPerm := Fuse.Mem.putPolicy stateS0 ["data", "deny"] (.deny .perm)
  let sDenyAcces := Fuse.Mem.putPolicy stateS0 ["data", "denyacc"] (.deny .acces)
  let refusalChecks (label : String) (unique : UInt64) (expected : Errno)
      (prior : Fuse.Mem.State) (run : KernelRun) : List CheckCase :=
    run.checks
    ++ errorReplyChecks label expected run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} leaves state unchanged" prior run.mem ]
  let r20 := driveRequest sess sDenyPerm
    (copyFileRangeRequest 20 1 0 4 2 0 1 0 uid gid)
  let r21 := driveRequest sess sDenyPerm
    (copyFileRangeRequest 21 1 0 4 2 0 0 0 uid gid)
  let r22 := driveRequest sess sDenyPerm
    (copyFileRangeRequest 22 1 3 4 2 0 1 0 uid gid)
  let r23 := driveRequest sess sDenyAcces
    (copyFileRangeRequest 23 1 0 5 3 0 1 0 uid gid)
  let r24 := driveRequest sess sDenyAcces
    (copyFileRangeRequest 24 1 0 5 3 0 0 0 uid gid)
  let r25 := driveRequest sess sDenyAcces
    (copyFileRangeRequest 25 1 3 5 3 0 1 0 uid gid)
  let r30 := driveRequest sess stateS0
    (copyFileRangeRequest 30 1 0 6 4 0 1 0 uid gid)
  let s1 := r30.mem
  let r31 := driveRequest sess s1
    (copyFileRangeRequest 31 1 0 6 4 0 1 0 groupUid gid)
  let r32 := driveRequest sess s1
    (copyFileRangeRequest 32 1 0 6 4 0 1 0 groupUid otherGid)
  let r33 := driveRequest sess s1
    (copyFileRangeRequest 33 1 0 7 5 0 1 0 groupUid gid)
  let s2 := r33.mem
  let r34 := driveRequest sess s2
    (copyFileRangeRequest 34 1 0 7 5 0 1 0 uid gid)
  let r35 := driveRequest sess s2
    (copyFileRangeRequest 35 1 0 7 5 0 1 0 groupUid otherGid)
  let r36 := driveRequest sess s2
    (copyFileRangeRequest 36 1 0 8 6 0 1 0 groupUid otherGid)
  let s3 := r36.mem
  let r37 := driveRequest sess s3
    (copyFileRangeRequest 37 1 0 8 6 0 1 0 uid gid)
  let r38 := driveRequest sess s3
    (copyFileRangeRequest 38 1 0 8 6 0 1 0 groupUid gid)
  let r39 := driveRequest sess s3
    (copyFileRangeRequest 39 1 0 9 7 0 1 0 uid gid)
  let s4 := r39.mem
  let r40 := driveRequest sess s4
    (copyFileRangeRequest 40 1 0 9 7 0 1 0 groupUid gid)
  let s5 := r40.mem
  let r41 := driveRequest sess s5
    (copyFileRangeRequest 41 1 0 9 7 0 1 0 groupUid otherGid)
  let cases : List CheckCase :=
    r20.checks
    ++ errorReplyChecks "WM28 deny perm precedes copy" .perm r20.result
    ++ outHeaderChecks "WM28 deny perm precedes copy" 20 Fuse.outHeaderSize
        r20.result
    ++ [ checkEq "WM28 deny perm leaves state unchanged" sDenyPerm r20.mem ]
    ++ r21.checks
    ++ errorReplyChecks "WM28 deny perm precedes zero length" .perm r21.result
    ++ outHeaderChecks "WM28 deny perm precedes zero length" 21 Fuse.outHeaderSize
        r21.result
    ++ [ checkEq "WM28 deny perm zero length leaves state unchanged" sDenyPerm
          r21.mem ]
    ++ r22.checks
    ++ errorReplyChecks "WM28 deny perm precedes EOF" .perm r22.result
    ++ outHeaderChecks "WM28 deny perm precedes EOF" 22 Fuse.outHeaderSize
        r22.result
    ++ [ checkEq "WM28 deny perm EOF leaves state unchanged" sDenyPerm r22.mem ]
    ++ r23.checks
    ++ errorReplyChecks "WM28 deny acces precedes copy" .acces r23.result
    ++ outHeaderChecks "WM28 deny acces precedes copy" 23 Fuse.outHeaderSize
        r23.result
    ++ [ checkEq "WM28 deny acces leaves state unchanged" sDenyAcces r23.mem ]
    ++ r24.checks
    ++ errorReplyChecks "WM28 deny acces precedes zero length" .acces r24.result
    ++ outHeaderChecks "WM28 deny acces precedes zero length" 24 Fuse.outHeaderSize
        r24.result
    ++ [ checkEq "WM28 deny acces zero length leaves state unchanged"
          sDenyAcces r24.mem ]
    ++ r25.checks
    ++ errorReplyChecks "WM28 deny acces precedes EOF" .acces r25.result
    ++ outHeaderChecks "WM28 deny acces precedes EOF" 25 Fuse.outHeaderSize
        r25.result
    ++ [ checkEq "WM28 deny acces EOF leaves state unchanged" sDenyAcces r25.mem ]
    ++ initRun.checks ++ run2.checks ++ run3.checks ++ run4.checks ++ run5.checks
    ++ run6.checks ++ run7.checks ++ run8.checks ++ run9.checks ++ op10.checks
    ++ op11.checks ++ op12.checks ++ op13.checks ++ op14.checks ++ op15.checks
    ++ op16.checks
    ++ [ checkEq "WM28 setup data nodeid binds 2" (2 : UInt64)
          (entryNodeIdOf run2.result)
       , checkEq "WM28 setup src nodeid binds 3" (3 : UInt64)
          (entryNodeIdOf run3.result)
       , checkEq "WM28 setup deny nodeid binds 4" (4 : UInt64)
          (entryNodeIdOf run4.result)
       , checkEq "WM28 setup denyacc nodeid binds 5" (5 : UInt64)
          (entryNodeIdOf run5.result)
       , checkEq "WM28 setup ownerw nodeid binds 6" (6 : UInt64)
          (entryNodeIdOf run6.result)
       , checkEq "WM28 setup groupw nodeid binds 7" (7 : UInt64)
          (entryNodeIdOf run7.result)
       , checkEq "WM28 setup otherw nodeid binds 8" (8 : UInt64)
          (entryNodeIdOf run8.result)
       , checkEq "WM28 setup allow nodeid binds 9" (9 : UInt64)
          (entryNodeIdOf run9.result)
       , checkEq "WM28 setup fh 1 binds pinned src snapshot"
          (some { fh := 1, nodeId := 3, payload := .virtual srcContent })
          (op10.mem.handles.findHandle? 1)
       , checkEq "WM28 setup fh 2 binds writable deny"
          (some { fh := 2, nodeId := 4, payload := .writableVirtual false })
          (op11.mem.handles.findHandle? 2)
       , checkEq "WM28 setup fh 3 binds writable denyacc"
          (some { fh := 3, nodeId := 5, payload := .writableVirtual false })
          (op12.mem.handles.findHandle? 3)
       , checkEq "WM28 setup fh 4 binds writable ownerw"
          (some { fh := 4, nodeId := 6, payload := .writableVirtual false })
          (op13.mem.handles.findHandle? 4)
       , checkEq "WM28 setup fh 5 binds writable groupw"
          (some { fh := 5, nodeId := 7, payload := .writableVirtual false })
          (op14.mem.handles.findHandle? 5)
       , checkEq "WM28 setup fh 6 binds writable otherw"
          (some { fh := 6, nodeId := 8, payload := .writableVirtual false })
          (op15.mem.handles.findHandle? 6)
       , checkEq "WM28 setup fh 7 binds writable allow"
          (some { fh := 7, nodeId := 9, payload := .writableVirtual false })
          (op16.mem.handles.findHandle? 7)
       , checkEq "WM28 setup nextFh binds 8" (8 : UInt64) op16.mem.handles.nextFh
       , checkEq "WM28 setup nextNodeId binds 10" (10 : NodeId)
          op16.mem.nextNodeId
       , checkEq "WM28 setup clock binds 0" (0 : UInt64) op16.mem.clock ]
    ++ r30.checks
    ++ okWriteChecks "WM28 ownerw as owner accepted" 1 r30.result
    ++ outHeaderChecks "WM28 ownerw as owner accepted" 30
        (Fuse.outHeaderSize + Fuse.writeOutSize) r30.result
    ++ [ checkEq "WM28 ownerw as owner clock binds 1" (1 : UInt64) r30.mem.clock ]
    ++ storedEntryChecks "WM28 ownerw as owner" r30.mem ["data", "ownerw"]
        (NodeKind.virtual { version := 2, data := bytesOf [10, 2] })
        { ownerwAttr with mtime := 1, ctime := 1 } OpenPolicy.mode true
    ++ refusalChecks "WM28 ownerw as group refuses acces" 31 .acces s1 r31
    ++ refusalChecks "WM28 ownerw as other refuses acces" 32 .acces s1 r32
    ++ r33.checks
    ++ okWriteChecks "WM28 groupw as group accepted" 1 r33.result
    ++ outHeaderChecks "WM28 groupw as group accepted" 33
        (Fuse.outHeaderSize + Fuse.writeOutSize) r33.result
    ++ [ checkEq "WM28 groupw as group clock binds 2" (2 : UInt64) r33.mem.clock ]
    ++ storedEntryChecks "WM28 groupw as group" r33.mem ["data", "groupw"]
        (NodeKind.virtual { version := 2, data := bytesOf [10, 2] })
        { groupwAttr with mtime := 2, ctime := 2 } OpenPolicy.mode true
    ++ refusalChecks "WM28 groupw as owner refuses acces" 34 .acces s2 r34
    ++ refusalChecks "WM28 groupw as other refuses acces" 35 .acces s2 r35
    ++ r36.checks
    ++ okWriteChecks "WM28 otherw as other accepted" 1 r36.result
    ++ outHeaderChecks "WM28 otherw as other accepted" 36
        (Fuse.outHeaderSize + Fuse.writeOutSize) r36.result
    ++ [ checkEq "WM28 otherw as other clock binds 3" (3 : UInt64) r36.mem.clock ]
    ++ storedEntryChecks "WM28 otherw as other" r36.mem ["data", "otherw"]
        (NodeKind.virtual { version := 2, data := bytesOf [10, 2] })
        { otherwAttr with mtime := 3, ctime := 3 } OpenPolicy.mode true
    ++ refusalChecks "WM28 otherw as owner refuses acces" 37 .acces s3 r37
    ++ refusalChecks "WM28 otherw as group refuses acces" 38 .acces s3 r38
    ++ r39.checks
    ++ okWriteChecks "WM28 allow as owner accepted" 1 r39.result
    ++ outHeaderChecks "WM28 allow as owner accepted" 39
        (Fuse.outHeaderSize + Fuse.writeOutSize) r39.result
    ++ [ checkEq "WM28 allow as owner clock binds 4" (4 : UInt64) r39.mem.clock ]
    ++ storedEntryChecks "WM28 allow as owner" r39.mem ["data", "allow"]
        (NodeKind.virtual { version := 2, data := bytesOf [10, 2] })
        { allowAttr with mtime := 4, ctime := 4 } OpenPolicy.allow true
    ++ r40.checks
    ++ okWriteChecks "WM28 allow as group accepted" 1 r40.result
    ++ outHeaderChecks "WM28 allow as group accepted" 40
        (Fuse.outHeaderSize + Fuse.writeOutSize) r40.result
    ++ [ checkEq "WM28 allow as group clock binds 5" (5 : UInt64) r40.mem.clock ]
    ++ storedEntryChecks "WM28 allow as group" r40.mem ["data", "allow"]
        (NodeKind.virtual { version := 3, data := bytesOf [10, 2] })
        { allowAttr with mtime := 5, ctime := 5 } OpenPolicy.allow true
    ++ r41.checks
    ++ okWriteChecks "WM28 allow as other accepted" 1 r41.result
    ++ outHeaderChecks "WM28 allow as other accepted" 41
        (Fuse.outHeaderSize + Fuse.writeOutSize) r41.result
    ++ [ checkEq "WM28 allow as other clock binds 6" (6 : UInt64) r41.mem.clock ]
    ++ storedEntryChecks "WM28 allow as other" r41.mem ["data", "allow"]
        (NodeKind.virtual { version := 4, data := bytesOf [10, 2] })
        { allowAttr with mtime := 6, ctime := 6 } OpenPolicy.allow true
  { name := "WM28", cases := cases }

-- ALIAS1 ----------------------------------------------------------------------------------------

def alias1Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let canonContent : VirtualContent := { version := 4, data := bytesOf [1, 2, 3] }
  let canonXattrs : List (ByteArray × ByteArray) :=
    [("user.a".toUTF8, bytesOf [1]), ("user.b".toUTF8, bytesOf [2])]
  let canonAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 5, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 5, atime := 7, atimeNsec := 8, ctime := 11,
      ctimeNsec := 12 }
  let mkDir (path : Path) (ino mtime : UInt64) : Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let entryA : Entry :=
    { path := ["a", "f"], kind := .virtual canonContent, attr := canonAttr,
      openPolicy := .allow, contentVersion := 2, writable := false,
      symlinkTarget := none, xattrs := canonXattrs, linkGroup := none }
  let entryB : Entry :=
    { path := ["b", "g"], kind := .virtual { version := 1, data := bytesOf [9] },
      attr :=
        { ino := 21, size := 1, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 20, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let entryC : Entry :=
    { path := ["c", "h"], kind := .virtual { version := 1, data := bytesOf [9] },
      attr :=
        { ino := 22, size := 1, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 30, mtimeNsec := 0 },
      openPolicy := .deny .perm, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [("user.z".toUTF8, bytesOf [9])],
      linkGroup := none }
  let state0 : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 (mkDir ["a"] 10 1)
    let s2 := putBaseEntry s1 (mkDir ["b"] 11 2)
    let s3 := putBaseEntry s2 (mkDir ["c"] 12 3)
    let s4 := putBaseEntry s3 entryA
    let s5 := putBaseEntry s4 entryB
    putBaseEntry s5 entryC
  let stateRemap := addRemap state0 { source := ["link"], target := ["b"] }
  let cachedState : Fuse.Provider.State :=
    let s1 := markCached stateRemap scopeA ["a", "f"] 1
    let s2 := markCached s1 scopeA ["b", "g"] 1
    let s3 := markCached s2 scopeA ["a", "keep"] 1
    let s4 := markCached s3 scopeB ["b", "g"] 1
    markCached s4 scopeB ["z", "other"] 1
  let syncTo (canonical : Entry) (path : Path) (nlink : UInt32)
      (group : Option UInt64) : Entry :=
    let attr' := { canonical.attr with nlink := nlink }
    { canonical with path := path, attr := attr', linkGroup := group }
  let groupedResult :=
    Fuse.Provider.setAliasGroup cachedState 7
      [["a", "f"], ["link", "g"], ["a", "f"], ["link", "g"]]
  let groupedState : Fuse.Provider.State :=
    match groupedResult with
    | .ok state => state
    | .error _ => cachedState
  let isOk (result : Except Errno Fuse.Provider.State) : Bool :=
    match result with
    | .ok _ => true
    | .error _ => false
  let entryFieldsChecks (label : String) (state : Fuse.Provider.State) (path : Path)
      (expected : Entry) : List CheckCase :=
    match findEntry? state path with
    | some entry =>
      [ checkEq s!"{label} whole entry" expected entry
      , checkEq s!"{label} path" path entry.path
      , checkEq s!"{label} kind binds canonical content" expected.kind entry.kind
      , checkEq s!"{label} attr binds canonical attr with nlink" expected.attr entry.attr
      , checkEq s!"{label} nlink binds effective count" expected.attr.nlink entry.attr.nlink
      , checkEq s!"{label} openPolicy binds canonical" expected.openPolicy entry.openPolicy
      , checkEq s!"{label} contentVersion binds canonical" expected.contentVersion
          entry.contentVersion
      , checkEq s!"{label} writable binds canonical" expected.writable entry.writable
      , checkBool s!"{label} symlinkTarget binds canonical"
          (expected.symlinkTarget == entry.symlinkTarget)
      , checkBool s!"{label} xattrs binds canonical" (expected.xattrs == entry.xattrs)
      , checkEq s!"{label} linkGroup binds group" expected.linkGroup entry.linkGroup ]
    | none =>
      [ failCase s!"{label} stored entry"
          s!"expected entry at {repr path}, observed none" ]
  let resolveChecks (label : String) (state : Fuse.Provider.State) (logical : Path)
      (expected : Entry) : List CheckCase :=
    let expectedTarget : ResolvedTarget :=
      { kind := expected.kind, attr := expected.attr,
        openPolicy := expected.openPolicy, writable := expected.writable,
        symlinkTarget := expected.symlinkTarget, xattrs := expected.xattrs,
        linkGroup := expected.linkGroup }
    match resolve state scopeA logical with
    | .found target miss =>
      [ checkEq s!"{label} target whole" expectedTarget target
      , checkEq s!"{label} target linkGroup" expected.linkGroup target.linkGroup
      , checkEq s!"{label} target nlink" expected.attr.nlink target.attr.nlink
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let snap := Snapshot.ofState groupedState scopeA 1
  let snapshotChecks (label : String) (logical : Path) (expected : Entry) :
      List CheckCase :=
    let expectedTarget : ResolvedTarget :=
      { kind := expected.kind, attr := expected.attr,
        openPolicy := expected.openPolicy, writable := expected.writable,
        symlinkTarget := expected.symlinkTarget, xattrs := expected.xattrs,
        linkGroup := expected.linkGroup }
    let lookupCase :=
      match (Snapshot.lookup snap logical).1 with
      | some entry => [ checkEq s!"{label} snapshot lookup entry" expected entry ]
      | none =>
        [ failCase s!"{label} snapshot lookup" "expected entry, observed none" ]
    let resolveCase :=
      match (Snapshot.resolve snap logical).1 with
      | .found target miss =>
        [ checkEq s!"{label} snapshot resolve target" expectedTarget target
        , checkEq s!"{label} snapshot resolve miss" CacheMissAction.none miss ]
      | other =>
        [ failCase s!"{label} snapshot resolve"
            s!"expected found, observed {repr other}" ]
    lookupCase ++ resolveCase
  let affectedPaths : List Path := [["a", "f"], ["b", "g"]]
  let hasAffectedCache (state : Fuse.Provider.State) : Bool :=
    state.cache.any (fun cached =>
      affectedPaths.any (fun path => cached.path == path))
  let expectedA2 := syncTo entryA ["a", "f"] 2 (some 7)
  let expectedB2 := syncTo entryA ["b", "g"] 2 (some 7)
  let expectedA3 := syncTo entryA ["a", "f"] 3 (some 7)
  let expectedB3 := syncTo entryA ["b", "g"] 3 (some 7)
  let expectedC3 := syncTo entryA ["c", "h"] 3 (some 7)
  let expectedCDrop := syncTo entryA ["c", "h"] 1 none
  let cachedGrouped : Fuse.Provider.State :=
    let s1 := markCached groupedState scopeA ["a", "f"] 1
    let s2 := markCached s1 scopeA ["b", "g"] 1
    let s3 := markCached s2 scopeA ["c", "h"] 1
    markCached s3 scopeA ["a", "keep"] 1
  let grouped3Result :=
    Fuse.Provider.setAliasGroup cachedGrouped 7
      [["a", "f"], ["link", "g"], ["c", "h"]]
  let grouped3State : Fuse.Provider.State :=
    match grouped3Result with
    | .ok state => state
    | .error _ => cachedGrouped
  let affected3Paths : List Path := [["a", "f"], ["b", "g"], ["c", "h"]]
  let hasAffected3Cache (state : Fuse.Provider.State) : Bool :=
    state.cache.any (fun cached =>
      affected3Paths.any (fun path => cached.path == path))
  let cachedGrouped3 : Fuse.Provider.State :=
    let s1 := markCached grouped3State scopeA ["a", "f"] 1
    let s2 := markCached s1 scopeA ["b", "g"] 1
    let s3 := markCached s2 scopeA ["c", "h"] 1
    markCached s3 scopeA ["a", "keep"] 1
  let grouped2Result :=
    Fuse.Provider.setAliasGroup cachedGrouped3 7 [["a", "f"], ["link", "g"]]
  let grouped2State : Fuse.Provider.State :=
    match grouped2Result with
    | .ok state => state
    | .error _ => cachedGrouped3
  let cases : List CheckCase :=
    [ checkEq "ALIAS1 setup grouping returns ok" true (isOk groupedResult) ]
    ++ entryFieldsChecks "ALIAS1 grouped a/f" groupedState ["a", "f"] expectedA2
    ++ entryFieldsChecks "ALIAS1 grouped b/g" groupedState ["b", "g"] expectedB2
    ++ [ checkEq "ALIAS1 grouped a/f linkGroup binds 7" (some (some 7))
          ((findEntry? groupedState ["a", "f"]).map (fun entry => entry.linkGroup))
       , checkEq "ALIAS1 grouped b/g linkGroup binds 7" (some (some 7))
          ((findEntry? groupedState ["b", "g"]).map (fun entry => entry.linkGroup))
       , checkEq "ALIAS1 dedup repeated member nlink binds 2" (some 2)
          ((findEntry? groupedState ["b", "g"]).map
            (fun entry => entry.attr.nlink))
       , checkEq "ALIAS1 cache drops affected paths" false
          (hasAffectedCache groupedState)
       , checkEq "ALIAS1 cache keeps unrelated scope A" true
          (groupedState.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["a", "keep"]))
       , checkEq "ALIAS1 cache keeps unrelated scope B" true
          (groupedState.cache.any (fun cached =>
            cached.scope == scopeB && cached.path == ["z", "other"])) ]
    ++ resolveChecks "ALIAS1 resolve a/f" groupedState ["a", "f"] expectedA2
    ++ resolveChecks "ALIAS1 resolve b/g" groupedState ["b", "g"] expectedB2
    ++ resolveChecks "ALIAS1 resolve link/g" groupedState ["link", "g"] expectedB2
    ++ snapshotChecks "ALIAS1 snapshot a/f" ["a", "f"] expectedA2
    ++ snapshotChecks "ALIAS1 snapshot link/g" ["link", "g"] expectedB2
    ++ [ checkEq "ALIAS1 setup three-member grouping returns ok" true
          (isOk grouped3Result) ]
    ++ entryFieldsChecks "ALIAS1 grouped3 a/f" grouped3State ["a", "f"] expectedA3
    ++ entryFieldsChecks "ALIAS1 grouped3 b/g" grouped3State ["b", "g"] expectedB3
    ++ entryFieldsChecks "ALIAS1 grouped3 c/h" grouped3State ["c", "h"] expectedC3
    ++ [ checkEq "ALIAS1 grouped3 cache drops affected paths" false
          (hasAffected3Cache grouped3State)
       , checkEq "ALIAS1 grouped3 cache keeps unrelated scope A" true
          (grouped3State.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["a", "keep"]))
       , checkEq "ALIAS1 grouped3 cache keeps unrelated scope B" true
          (grouped3State.cache.any (fun cached =>
            cached.scope == scopeB && cached.path == ["z", "other"])) ]
    ++ [ checkEq "ALIAS1 setup two-member replacement returns ok" true
          (isOk grouped2Result) ]
    ++ entryFieldsChecks "ALIAS1 grouped2 a/f" grouped2State ["a", "f"] expectedA2
    ++ entryFieldsChecks "ALIAS1 grouped2 b/g" grouped2State ["b", "g"] expectedB2
    ++ entryFieldsChecks "ALIAS1 dropped c/h" grouped2State ["c", "h"] expectedCDrop
    ++ [ checkEq "ALIAS1 dropped c/h linkGroup none" (some none)
          ((findEntry? grouped2State ["c", "h"]).map (fun entry => entry.linkGroup))
       , checkEq "ALIAS1 dropped c/h nlink binds 1" (some 1)
          ((findEntry? grouped2State ["c", "h"]).map
            (fun entry => entry.attr.nlink))
       , checkEq "ALIAS1 grouped2 cache drops affected paths" false
          (hasAffected3Cache grouped2State)
       , checkEq "ALIAS1 grouped2 cache keeps unrelated scope A" true
          (grouped2State.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["a", "keep"]))
       , checkEq "ALIAS1 grouped2 cache keeps unrelated scope B" true
          (grouped2State.cache.any (fun cached =>
            cached.scope == scopeB && cached.path == ["z", "other"])) ]
  { name := "ALIAS1", cases := cases }

-- ALIAS2 ----------------------------------------------------------------------------------------

def alias2Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let mkDir (path : Path) (ino mtime : UInt64) : Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let mkFile (path : Path) (ino : UInt64) (data : List Nat) : Entry :=
    { path := path, kind := .virtual { version := 1, data := bytesOf data },
      attr :=
        { ino := ino, size := UInt64.ofNat data.length, mode := 0o644, nlink := 1,
          uid := 1000, gid := 2000, mtime := 10, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let dirD := mkDir ["d"] 12 3
  let fileDF := mkFile ["d", "f"] 22 [1, 2]
  let fileBG := mkFile ["b", "g"] 21 [7]
  let state0 : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 (mkDir ["a"] 10 1)
    let s2 := putBaseEntry s1 (mkDir ["b"] 11 2)
    let s3 := putBaseEntry s2 dirD
    let s4 := putBaseEntry s3 (mkFile ["a", "f"] 20 [3])
    let s5 := putBaseEntry s4 fileBG
    putBaseEntry s5 fileDF
  let cachedState0 := markCached state0 scopeA ["d", "f"] 1
  let isIsdirError (result : Except Errno Fuse.Provider.State) : Bool :=
    match result with
    | .error .isdir => true
    | _ => false
  let rejectDirResult :=
    Fuse.Provider.setAliasGroup cachedState0 7 [["d", "f"], ["d"]]
  let singleResult :=
    Fuse.Provider.setAliasGroup state0 7 [["b", "g"]]
  let groupedState : Fuse.Provider.State :=
    match singleResult with
    | .ok state => state
    | .error _ => state0
  let expectedSingle : Entry :=
    { fileBG with linkGroup := some 7, attr := { fileBG.attr with nlink := 1 } }
  let cachedGroup :=
    markCached (markCached groupedState scopeA ["b", "g"] 1) scopeA ["d", "f"] 1
  let replaceDirResult :=
    Fuse.Provider.setAliasGroup cachedGroup 7 [["b", "g"], ["d"]]
  let entryChecks (label : String) (state : Fuse.Provider.State) (path : Path)
      (expected : Entry) : List CheckCase :=
    match findEntry? state path with
    | some entry =>
      [ checkEq s!"{label} whole entry" expected entry
      , checkEq s!"{label} attr" expected.attr entry.attr
      , checkEq s!"{label} linkGroup" expected.linkGroup entry.linkGroup ]
    | none =>
      [ failCase s!"{label} stored entry"
          s!"expected entry at {repr path}, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "ALIAS2 directory member rejected isdir" true
        (isIsdirError rejectDirResult)
    , checkEq "ALIAS2 directory member returns no ok state" false
        (match rejectDirResult with | .ok _ => true | .error _ => false)
    , checkEq "ALIAS2 rejected state preserves d/f cache" true
        (cachedState0.cache.any (fun cached =>
          cached.scope == scopeA && cached.path == ["d", "f"])) ]
    ++ entryChecks "ALIAS2 rejected state d/f unchanged" cachedState0 ["d", "f"]
        fileDF
    ++ entryChecks "ALIAS2 rejected state d unchanged" cachedState0 ["d"] dirD
    ++ [ checkEq "ALIAS2 valid single member grouping ok" true
          (match singleResult with | .ok _ => true | .error _ => false) ]
    ++ entryChecks "ALIAS2 prior valid group b/g" cachedGroup ["b", "g"]
        expectedSingle
    ++ [ checkEq "ALIAS2 replacement with directory rejected isdir" true
          (isIsdirError replaceDirResult)
    , checkEq "ALIAS2 replacement returns no ok state" false
          (match replaceDirResult with | .ok _ => true | .error _ => false)
    , checkEq "ALIAS2 replacement preserves prior b/g cache" true
          (cachedGroup.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["b", "g"]))
    , checkEq "ALIAS2 replacement preserves d/f cache" true
          (cachedGroup.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["d", "f"])) ]
    ++ entryChecks "ALIAS2 replacement preserves prior group b/g" cachedGroup
        ["b", "g"] expectedSingle
    ++ entryChecks "ALIAS2 replacement leaves d/f ungrouped" cachedGroup ["d", "f"]
        fileDF
    ++ entryChecks "ALIAS2 replacement leaves directory unchanged" cachedGroup
        ["d"] dirD
  { name := "ALIAS2", cases := cases }

-- ALIAS3 ----------------------------------------------------------------------------------------

def alias3Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let d1Attr : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 7, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let d2Attr : NodeAttr :=
    { ino := 11, size := 0, mode := 0o755, nlink := 4, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let state0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0
      { path := ["d1"], kind := .directory, attr := d1Attr,
        openPolicy := .mode, writable := false, linkGroup := some 9 }
    Fuse.Mem.putBaseEntry s1
      { path := ["d2"], kind := .directory, attr := d2Attr,
        openPolicy := .mode, writable := false, linkGroup := some 9 }
  let providerRes1 := Fuse.Provider.resolve state0.provider scopeA ["d1"]
  let providerRes2 := Fuse.Provider.resolve state0.provider scopeA ["d2"]
  let snap := Fuse.Provider.Snapshot.ofState state0.provider scopeA 1
  let snapRes1 := (Fuse.Provider.Snapshot.resolve snap ["d1"]).1
  let snapRes2 := (Fuse.Provider.Snapshot.resolve snap ["d2"]).1
  let snapLookup1? := (Fuse.Provider.Snapshot.lookup snap ["d1"]).1
  let snapLookup2? := (Fuse.Provider.Snapshot.lookup snap ["d2"]).1
  let (memState1, memRes1) := Fuse.Mem.resolveNode state0 scopeA ["d1"]
  let (memState2, memRes2) := Fuse.Mem.resolveNode memState1 scopeA ["d2"]
  let nodeIdOf (result : Fuse.Mem.ResolveResult) : UInt64 :=
    match result with
    | .found node _ => node.id
    | _ => 0
  let initRun := driveInit (initRequest 1)
  let look1 := driveRequest initRun.session state0 (lookupRequest 2 1 uid gid "d1")
  let look2 := driveRequest look1.session look1.mem (lookupRequest 3 1 uid gid "d2")
  let openRoot := driveRequest look2.session look2.mem (opendirRequest 4 1 uid gid)
  let listRoot := driveRequest openRoot.session openRoot.mem
    (readdirplusRequest 5 1 0 4096 uid gid)
  let dirNodeChecks (label : String) (result : Fuse.Mem.ResolveResult)
      (expectedAttr : NodeAttr) : List CheckCase :=
    match result with
    | .found node miss =>
      [ checkEq s!"{label} node kind binds directory" NodeKind.directory node.kind
      , checkEq s!"{label} node attr binds authored directory attr" expectedAttr node.attr
      , checkEq s!"{label} miss binds none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let providerTargetChecks (label : String)
      (resolution : Fuse.Provider.Resolution) (expectedAttr : NodeAttr) :
      List CheckCase :=
    match resolution with
    | .found target miss =>
      [ checkEq s!"{label} target kind binds directory" NodeKind.directory target.kind
      , checkEq s!"{label} target attr binds authored directory attr" expectedAttr
          target.attr
      , checkEq s!"{label} target linkGroup suppressed none" (none : Option UInt64)
          target.linkGroup
      , checkEq s!"{label} miss binds none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let findPlus (name : String) (entries : List DirentPlus) : Option DirentPlus :=
    entries.find? (fun entry => entry.name == name.toUTF8)
  let d1Plus? :=
    match replyReaddirplus? listRoot.result with
    | some entries => findPlus "d1" entries
    | none => none
  let d2Plus? :=
    match replyReaddirplus? listRoot.result with
    | some entries => findPlus "d2" entries
    | none => none
  let plusNames (entries : List DirentPlus) : List (List UInt8) :=
    entries.map (fun entry => entry.name.toList)
  let d1Name := "d1".toUTF8.toList
  let d2Name := "d2".toUTF8.toList
  let cases : List CheckCase :=
    providerTargetChecks "ALIAS3 provider d1" providerRes1 d1Attr
    ++ providerTargetChecks "ALIAS3 provider d2" providerRes2 d2Attr
    ++ (match snapRes1 with
        | .found target _ =>
          [ checkEq "ALIAS3 snapshot d1 target linkGroup suppressed none"
              (none : Option UInt64) target.linkGroup
          , checkEq "ALIAS3 snapshot d1 target attr binds authored attr"
              d1Attr target.attr ]
        | other =>
          [ failCase "ALIAS3 snapshot d1 resolution"
              s!"expected found, observed {repr other}" ])
    ++ (match snapRes2 with
        | .found target _ =>
          [ checkEq "ALIAS3 snapshot d2 target linkGroup suppressed none"
              (none : Option UInt64) target.linkGroup
          , checkEq "ALIAS3 snapshot d2 target attr binds authored attr"
              d2Attr target.attr ]
        | other =>
          [ failCase "ALIAS3 snapshot d2 resolution"
              s!"expected found, observed {repr other}" ])
    ++ (match snapLookup1? with
        | some entry =>
          [ checkEq "ALIAS3 snapshot d1 lookup attr binds authored attr"
              d1Attr entry.attr ]
        | none =>
          [ failCase "ALIAS3 snapshot d1 lookup" "expected entry, observed none" ])
    ++ (match snapLookup2? with
        | some entry =>
          [ checkEq "ALIAS3 snapshot d2 lookup attr binds authored attr"
              d2Attr entry.attr ]
        | none =>
          [ failCase "ALIAS3 snapshot d2 lookup" "expected entry, observed none" ])
    ++ dirNodeChecks "ALIAS3 mem d1" memRes1 d1Attr
    ++ dirNodeChecks "ALIAS3 mem d2" memRes2 d2Attr
    ++ [ checkEq "ALIAS3 mem d1 and d2 node ids distinct and nonzero" true
          (nodeIdOf memRes1 != 0 && nodeIdOf memRes2 != 0 &&
            nodeIdOf memRes1 != nodeIdOf memRes2)
       , checkEq "ALIAS3 mem d1 binding binds d1 id" (some (nodeIdOf memRes1))
          (Fuse.Mem.nodeId? memState2 ["d1"])
       , checkEq "ALIAS3 mem d2 binding binds d2 id" (some (nodeIdOf memRes2))
          (Fuse.Mem.nodeId? memState2 ["d2"])
       , checkEq "ALIAS3 mem nodePath d1 id binds d1" (some ["d1"])
          (Fuse.Mem.nodePath? memState2 (nodeIdOf memRes1))
       , checkEq "ALIAS3 mem nodePath d2 id binds d2" (some ["d2"])
          (Fuse.Mem.nodePath? memState2 (nodeIdOf memRes2)) ]
    ++ initRun.checks ++ look1.checks ++ look2.checks
    ++ okEntryChecks "ALIAS3 lookup d1 entry" look1.result (fun entry =>
        [ checkEq "ALIAS3 lookup d1 attr nlink authored" (7 : UInt32)
            entry.attr.nlink ])
    ++ okEntryChecks "ALIAS3 lookup d2 entry" look2.result (fun entry =>
        [ checkEq "ALIAS3 lookup d2 attr nlink authored" (4 : UInt32)
            entry.attr.nlink ])
    ++ [ checkEq "ALIAS3 lookup d1 d2 nodeids distinct" true
          (entryNodeIdOf look1.result != 0 &&
            entryNodeIdOf look1.result != entryNodeIdOf look2.result) ]
    ++ openRoot.checks
    ++ okOpenChecks "ALIAS3 opendir root" openRoot.result (fun out =>
        [ checkEq "ALIAS3 opendir root fh binds 1" (1 : UInt64) out.fh ])
    ++ listRoot.checks
    ++ okReaddirplusChecks "ALIAS3 readdirplus root" listRoot.result (fun entries =>
        let d1Node? : Option UInt64 :=
          d1Plus?.map (fun entry => entry.entry.nodeid)
        let d2Node? : Option UInt64 :=
          d2Plus?.map (fun entry => entry.entry.nodeid)
        [ checkEq "ALIAS3 readdirplus names bind d1 and d2"
            ([d1Name, d2Name] : List (List UInt8))
            ((plusNames entries).filter (fun name =>
              name == d1Name || name == d2Name))
        , checkEq "ALIAS3 readdirplus d1 and d2 distinct nodeids" true
            (match d1Node?, d2Node? with
             | some a, some b => a != (0 : UInt64) && a != b
             | _, _ => false)
        , checkEq "ALIAS3 readdirplus d1 ino binds nodeid" true
            (match d1Plus? with
             | some entry => entry.ino == entry.entry.nodeid
             | none => false)
        , checkEq "ALIAS3 readdirplus d2 ino binds nodeid" true
            (match d2Plus? with
             | some entry => entry.ino == entry.entry.nodeid
             | none => false)
        , checkEq "ALIAS3 readdirplus d1 attr nlink authored" (some (7 : UInt32))
            (d1Plus?.map (fun entry => entry.entry.attr.nlink))
        , checkEq "ALIAS3 readdirplus d2 attr nlink authored" (some (4 : UInt32))
            (d2Plus?.map (fun entry => entry.entry.attr.nlink))
        , checkEq "ALIAS3 readdirplus leaves state unchanged" openRoot.mem
            listRoot.mem ])
  { name := "ALIAS3", cases := cases }

-- ALIAS5 ----------------------------------------------------------------------------------------

def alias5Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let mkDir (path : Path) (ino mtime : UInt64) : Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let canonContent : VirtualContent := { version := 2, data := bytesOf [1, 2, 3] }
  let canonAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 2, atime := 3, atimeNsec := 4, ctime := 5,
      ctimeNsec := 6 }
  let canonXattrs : List (ByteArray × ByteArray) :=
    [("user.a".toUTF8, bytesOf [1]), ("user.b".toUTF8, bytesOf [2])]
  let entryA : Entry :=
    { path := ["a", "f"], kind := .virtual canonContent, attr := canonAttr,
      openPolicy := .allow, contentVersion := 2, writable := false,
      symlinkTarget := none, xattrs := canonXattrs, linkGroup := none }
  let entryBHidden : Entry :=
    { path := ["b", "g"], kind := .virtual { version := 9, data := bytesOf [6] },
      attr :=
        { ino := 91, size := 1, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 90, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let entryBShadow : Entry :=
    { path := ["b", "g"], kind := .virtual { version := 3, data := bytesOf [4, 5] },
      attr :=
        { ino := 21, size := 2, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
          mtime := 20, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let entryC : Entry :=
    { path := ["c", "h"], kind := .virtual { version := 1, data := bytesOf [9] },
      attr :=
        { ino := 22, size := 1, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 30, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let state0 : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 (mkDir ["a"] 10 1)
    let s2 := putBaseEntry s1 (mkDir ["b"] 11 2)
    let s3 := putBaseEntry s2 (mkDir ["c"] 12 3)
    let s4 := putBaseEntry s3 entryA
    let s5 := putBaseEntry s4 entryBHidden
    let s6 := putBaseEntry s5 entryC
    putShadowEntry s6 entryBShadow
  let stateRemapped := addRemap state0 { source := ["link"], target := ["c"] }
  let syncTo (canonical : Entry) (path : Path) (nlink : UInt32)
      (group : Option UInt64) : Entry :=
    let attr' := { canonical.attr with nlink := nlink }
    { canonical with path := path, attr := attr', linkGroup := group }
  let groupResult :=
    Fuse.Provider.setAliasGroup stateRemapped 11
      [["a", "f"], ["b", "g"], ["link", "h"]]
  let groupedState : Fuse.Provider.State :=
    match groupResult with
    | .ok state => state
    | .error _ => stateRemapped
  let isOk (result : Except Errno Fuse.Provider.State) : Bool :=
    match result with
    | .ok _ => true
    | .error _ => false
  let entryFieldsChecks (label : String) (state : Fuse.Provider.State) (path : Path)
      (expected : Entry) : List CheckCase :=
    match findEntry? state path with
    | some entry =>
      [ checkEq s!"{label} whole entry" expected entry
      , checkEq s!"{label} kind" expected.kind entry.kind
      , checkEq s!"{label} attr" expected.attr entry.attr
      , checkEq s!"{label} nlink" expected.attr.nlink entry.attr.nlink
      , checkEq s!"{label} openPolicy" expected.openPolicy entry.openPolicy
      , checkEq s!"{label} contentVersion" expected.contentVersion
          entry.contentVersion
      , checkBool s!"{label} xattrs" (expected.xattrs == entry.xattrs)
      , checkEq s!"{label} linkGroup" expected.linkGroup entry.linkGroup ]
    | none =>
      [ failCase s!"{label} stored entry"
          s!"expected entry at {repr path}, observed none" ]
  let targetChecks (label : String) (resolution : Fuse.Provider.Resolution)
      (expected : Entry) : List CheckCase :=
    let expectedTarget : ResolvedTarget :=
      { kind := expected.kind, attr := expected.attr,
        openPolicy := expected.openPolicy, writable := expected.writable,
        symlinkTarget := expected.symlinkTarget, xattrs := expected.xattrs,
        linkGroup := expected.linkGroup }
    match resolution with
    | .found target miss =>
      [ checkEq s!"{label} target whole" expectedTarget target
      , checkEq s!"{label} target nlink" expected.attr.nlink target.attr.nlink
      , checkBool s!"{label} target xattrs" (expected.xattrs == target.xattrs)
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let expectedA3 := syncTo entryA ["a", "f"] 3 (some 11)
  let expectedB3 := syncTo entryA ["b", "g"] 3 (some 11)
  let expectedC3 := syncTo entryA ["c", "h"] 3 (some 11)
  let snapGrouped := Snapshot.ofState groupedState scopeA 1
  let cachedProvider : Fuse.Provider.State :=
    let p1 := markCached groupedState scopeA ["a", "f"] 1
    let p2 := markCached p1 scopeA ["b", "g"] 1
    let p3 := markCached p2 scopeA ["c", "h"] 1
    let p4 := markCached p3 scopeB ["c", "h"] 1
    markCached p4 scopeA ["a", "keep"] 1
  let snapBefore := Snapshot.ofState cachedProvider scopeA 1
  let newContent : VirtualContent := { version := 5, data := bytesOf [9, 8, 7, 6] }
  let mutate (entry : Entry) : Entry :=
    { entry with
      kind := .virtual newContent
      attr :=
        { entry.attr with
          size := 4
          mode := 0o600
          mtime := 30
          mtimeNsec := 13
          ctime := 31
          ctimeNsec := 14 }
      openPolicy := .deny .perm
      contentVersion := 6
      xattrs :=
        xattrSet (xattrRemove entry.xattrs "user.b".toUTF8) "user.c".toUTF8
          (bytesOf [3]) }
  let updatedProvider := updateLinkGroup cachedProvider 11 mutate
  let updatedCanon : Entry :=
    { entryA with
      kind := .virtual newContent
      attr :=
        { canonAttr with
          size := 4
          mode := 0o600
          mtime := 30
          mtimeNsec := 13
          ctime := 31
          ctimeNsec := 14
          nlink := 3 }
      openPolicy := .deny .perm
      contentVersion := 6
      xattrs :=
        [("user.a".toUTF8, bytesOf [1]), ("user.c".toUTF8, bytesOf [3])]
      linkGroup := some 11 }
  let updatedA := { updatedCanon with path := ["a", "f"] }
  let updatedB := { updatedCanon with path := ["b", "g"] }
  let updatedC := { updatedCanon with path := ["c", "h"] }
  let memberPaths : List Path := [["a", "f"], ["b", "g"], ["c", "h"]]
  let hasMemberCache (state : Fuse.Provider.State) : Bool :=
    state.cache.any (fun cached =>
      memberPaths.any (fun path => cached.path == path))
  let (snapRefreshed, report) := Snapshot.refresh snapBefore updatedProvider
  let snapshotTargetChecks (label : String) (logical : Path)
      (expected : Entry) : List CheckCase :=
    let expectedTarget : ResolvedTarget :=
      { kind := expected.kind, attr := expected.attr,
        openPolicy := expected.openPolicy, writable := expected.writable,
        symlinkTarget := expected.symlinkTarget, xattrs := expected.xattrs,
        linkGroup := expected.linkGroup }
    let lookupCase :=
      match (Snapshot.lookup snapRefreshed logical).1 with
      | some entry => [ checkEq s!"{label} snapshot lookup" expected entry ]
      | none => [ failCase s!"{label} snapshot lookup" "expected entry, observed none" ]
    let resolveCase :=
      match (Snapshot.resolve snapRefreshed logical).1 with
      | .found target miss =>
        [ checkEq s!"{label} snapshot resolve target" expectedTarget target
        , checkEq s!"{label} snapshot resolve miss" CacheMissAction.none miss ]
      | other =>
        [ failCase s!"{label} snapshot resolve"
            s!"expected found, observed {repr other}" ]
    lookupCase ++ resolveCase
  let oldLookupA? := (Snapshot.lookup snapBefore ["a", "f"]).1
  let cases : List CheckCase :=
    [ checkEq "ALIAS5 setup grouping returns ok" true (isOk groupResult) ]
    ++ entryFieldsChecks "ALIAS5 grouped a/f" groupedState ["a", "f"] expectedA3
    ++ entryFieldsChecks "ALIAS5 grouped b/g shadow" groupedState ["b", "g"]
        expectedB3
    ++ entryFieldsChecks "ALIAS5 grouped c/h" groupedState ["c", "h"] expectedC3
    ++ targetChecks "ALIAS5 grouped resolve a/f" (Provider.resolve groupedState scopeA ["a", "f"]) expectedA3
    ++ targetChecks "ALIAS5 grouped resolve b/g" (Provider.resolve groupedState scopeA ["b", "g"]) expectedB3
    ++ targetChecks "ALIAS5 grouped resolve link/h" (Provider.resolve groupedState scopeA ["link", "h"]) expectedC3
    ++ targetChecks "ALIAS5 grouped snapshot resolve a/f" (Snapshot.resolve snapGrouped ["a", "f"]).1 expectedA3
    ++ targetChecks "ALIAS5 grouped snapshot resolve b/g" (Snapshot.resolve snapGrouped ["b", "g"]).1 expectedB3
    ++ targetChecks "ALIAS5 grouped snapshot resolve link/h" (Snapshot.resolve snapGrouped ["link", "h"]).1 expectedC3
    ++ entryFieldsChecks "ALIAS5 updated a/f" updatedProvider ["a", "f"] updatedA
    ++ entryFieldsChecks "ALIAS5 updated b/g" updatedProvider ["b", "g"] updatedB
    ++ entryFieldsChecks "ALIAS5 updated c/h" updatedProvider ["c", "h"] updatedC
    ++ [ checkEq "ALIAS5 update drops member caches across scopes" false
          (hasMemberCache updatedProvider)
       , checkEq "ALIAS5 update keeps unrelated scope A cache" true
          (updatedProvider.cache.any (fun cached =>
            cached.scope == scopeA && cached.path == ["a", "keep"])) ]
    ++ (match oldLookupA? with
        | some entry =>
          [ checkEq "ALIAS5 old snapshot keeps pre-mutation entry"
              (syncTo entryA ["a", "f"] 3 (some 11)) entry ]
        | none =>
          [ failCase "ALIAS5 old snapshot lookup" "expected entry, observed none" ])
    ++ [ checkEq "ALIAS5 refresh generation increments" (2 : UInt64)
          report.generation
       , checkEq "ALIAS5 refresh changed binds all members"
          ([["a", "f"], ["b", "g"], ["c", "h"]] : List Path) report.changed
       , checkEq "ALIAS5 refresh removed empty" ([] : List Path) report.removed
       , checkEq "ALIAS5 refresh invalidated cache binds all members"
          ([["a", "f"], ["b", "g"], ["c", "h"]] : List Path)
          report.invalidatedCache
       , checkEq "ALIAS5 refreshed snapshot drops member caches" true
          (([["a", "f"], ["b", "g"], ["c", "h"]] : List Path).all (fun path =>
            (Snapshot.cacheEntry? snapRefreshed path).isNone))
       , checkEq "ALIAS5 refreshed snapshot keeps unrelated cache" true
          ((Snapshot.cacheEntry? snapRefreshed ["a", "keep"]).isSome) ]
    ++ snapshotTargetChecks "ALIAS5 refreshed a/f" ["a", "f"] updatedA
    ++ snapshotTargetChecks "ALIAS5 refreshed b/g" ["b", "g"] updatedB
    ++ snapshotTargetChecks "ALIAS5 refreshed link/h" ["link", "h"] updatedC
  { name := "ALIAS5", cases := cases }

-- ALIAS7 ----------------------------------------------------------------------------------------

def alias7Group : CheckGroup :=
  let uid : UInt32 := 1000
  let gid : UInt32 := 2000
  let dirA : NodeAttr :=
    { ino := 10, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let dirB : NodeAttr :=
    { ino := 11, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
      mtime := 2, mtimeNsec := 0 }
  let fContent : VirtualContent := { version := 2, data := bytesOf [1, 2, 3] }
  let gContent : VirtualContent := { version := 1, data := bytesOf [4, 5] }
  let fAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 0 }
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
        openPolicy := .mode, writable := false,
        xattrs := [("user.k".toUTF8, bytesOf [7])] }
    Fuse.Mem.putBaseEntry s3
      { path := ["b", "g"], kind := .virtual gContent, attr := gAttr,
        openPolicy := .deny .perm, writable := false,
        xattrs := [("user.g".toUTF8, bytesOf [8])] }
  let groupResult :=
    Fuse.Provider.setAliasGroup mem0.provider 7 [["a", "f"], ["b", "g"]]
  let groupedProvider : Fuse.Provider.State :=
    match groupResult with
    | .ok provider => provider
    | .error _ => mem0.provider
  let stateGrouped : Fuse.Mem.State := { mem0 with provider := groupedProvider }
  let initRun := driveInit (initRequest 1)
  let lookupA := driveRequest initRun.session stateGrouped
    (lookupRequest 2 1 uid gid "a")
  let lookupF := driveRequest lookupA.session lookupA.mem
    (lookupRequest 3 2 uid gid "f")
  let lookupB := driveRequest lookupF.session lookupF.mem
    (lookupRequest 4 1 uid gid "b")
  let lookupG := driveRequest lookupB.session lookupB.mem
    (lookupRequest 5 4 uid gid "g")
  let stateBefore := lookupG.mem
  let getattrRun := driveRequest lookupG.session stateBefore
    (getattrRequest 6 3 uid gid)
  let sa0 : SetattrIn :=
    { valid := 0, padding := 0, fh := 0, size := 0, lockOwner := 0, atime := 0,
      mtime := 0, ctime := 0, atimensec := 0, mtimensec := 0, ctimensec := 0,
      mode := 0, unused4 := 0, uid := 0, gid := 0, unused5 := 0 }
  let linkRun := driveRequest lookupG.session stateBefore
    (linkRequest 10 2 3 uid gid "newlink".toUTF8)
  let unlinkRun := driveRequest linkRun.session stateBefore
    (unlinkRequest 11 2 uid gid "f".toUTF8)
  let renameRun := driveRequest unlinkRun.session stateBefore
    (renameRequest 12 2 2 uid gid "f".toUTF8 "f2".toUTF8)
  let rename2Run := driveRequest renameRun.session stateBefore
    (rename2Request 13 2 2 uid gid 0 "f".toUTF8 "f3".toUTF8)
  let writeOpenRun := driveRequest rename2Run.session stateBefore
    (openFlagsRequest 14 3 0x1 uid gid)
  let setxattrRun := driveRequest writeOpenRun.session stateBefore
    (xattrSetRequest 15 3 uid gid
      { size := 1, flags := 0, setxattrFlags := 0, padding := 0 }
      "user.x".toUTF8 (bytesOf [1]))
  let removexattrRun := driveRequest setxattrRun.session stateBefore
    (xattrRemoveRequest 16 3 uid gid "user.k".toUTF8)
  let setattrRun := driveRequest removexattrRun.session stateBefore
    (setattrRequest 17 3 uid gid { sa0 with valid := fattrSize, size := 1 })
  let refusalChecks (label : String) (unique : UInt64) (run : KernelRun) :
      List CheckCase :=
    run.checks
    ++ errorReplyChecks label .rofs run.result
    ++ outHeaderChecks label unique Fuse.outHeaderSize run.result
    ++ [ checkEq s!"{label} whole state unchanged" stateBefore run.mem ]
  let readOpen := driveRequest setattrRun.session stateBefore
    (openFlagsRequest 20 3 0x0 uid gid)
  let readRun := driveRequest readOpen.session readOpen.mem
    (readRequest 21 1 0 16 uid gid)
  let listSize := driveRequest readRun.session readRun.mem
    (xattrListRequest 22 3 uid gid 0)
  let listData := driveRequest listSize.session listSize.mem
    (xattrListRequest 23 3 uid gid 7)
  let getattrAfter := driveRequest listData.session listData.mem
    (getattrRequest 24 3 uid gid)
  let expectedKPayload : ByteArray :=
    ("user.k".toUTF8).append (ByteArray.mk #[(0 : UInt8)])
  let cases : List CheckCase :=
    [ checkEq "ALIAS7 setup grouping returns ok" true
        (match groupResult with | .ok _ => true | .error _ => false)
    , checkEq "ALIAS7 setup lookup a binds node 2" (2 : UInt64)
        (entryNodeIdOf lookupA.result)
    , checkEq "ALIAS7 setup lookup f binds shared node 3" (3 : UInt64)
        (entryNodeIdOf lookupF.result)
    , checkEq "ALIAS7 setup lookup b binds node 4" (4 : UInt64)
        (entryNodeIdOf lookupB.result)
    , checkEq "ALIAS7 setup lookup g reuses shared node 3" (3 : UInt64)
        (entryNodeIdOf lookupG.result)
    , checkEq "ALIAS7 setup nodeId a/f binds 3" (some (3 : NodeId))
        (Fuse.Mem.nodeId? stateBefore ["a", "f"])
    , checkEq "ALIAS7 setup nodeId b/g binds 3" (some (3 : NodeId))
        (Fuse.Mem.nodeId? stateBefore ["b", "g"])
    , checkEq "ALIAS7 setup nodePath 3 binds a/f" (some ["a", "f"])
        (Fuse.Mem.nodePath? stateBefore 3)
    , checkEq "ALIAS7 setup clock 0" (0 : UInt64) stateBefore.clock ]
    ++ initRun.checks ++ lookupA.checks ++ lookupF.checks ++ lookupB.checks
    ++ lookupG.checks
    ++ getattrRun.checks
    ++ okAttrChecks "ALIAS7 getattr shared node" getattrRun.result (fun out =>
        [ checkEq "ALIAS7 getattr shared nlink binds 2" (2 : UInt32)
            out.attr.nlink
        , checkEq "ALIAS7 getattr shared ino binds node id 3" (3 : UInt64)
            out.attr.ino
        , checkEq "ALIAS7 getattr shared mode binds 0x81A4" (0x81A4 : UInt32)
            out.attr.mode
        , checkEq "ALIAS7 getattr shared size binds 3" (3 : UInt64)
            out.attr.size
        , checkEq "ALIAS7 getattr shared uid binds 1000" (1000 : UInt32)
            out.attr.uid
        , checkEq "ALIAS7 getattr shared gid binds 2000" (2000 : UInt32)
            out.attr.gid ])
    ++ outHeaderChecks "ALIAS7 getattr shared node" 6
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattrRun.result
    ++ [ checkEq "ALIAS7 getattr shared leaves state unchanged" stateBefore
          getattrRun.mem ]
    ++ refusalChecks "ALIAS7 link under read-only dir" 10 linkRun
    ++ refusalChecks "ALIAS7 unlink under read-only dir" 11 unlinkRun
    ++ refusalChecks "ALIAS7 rename under read-only dir" 12 renameRun
    ++ refusalChecks "ALIAS7 rename2 under read-only dir" 13 rename2Run
    ++ refusalChecks "ALIAS7 write-intent open shared node" 14 writeOpenRun
    ++ refusalChecks "ALIAS7 setxattr shared node" 15 setxattrRun
    ++ refusalChecks "ALIAS7 removexattr shared node" 16 removexattrRun
    ++ refusalChecks "ALIAS7 setattr size shared node" 17 setattrRun
    ++ readOpen.checks
    ++ okOpenChecks "ALIAS7 read-intent open shared node" readOpen.result
        (fun out =>
          [ checkEq "ALIAS7 read-intent open fh binds 1" (1 : UInt64) out.fh ])
    ++ outHeaderChecks "ALIAS7 read-intent open shared node" 20
        (Fuse.outHeaderSize + Fuse.openOutSize) readOpen.result
    ++ [ checkEq "ALIAS7 read-intent open handle binds virtual content"
          (some { fh := 1, nodeId := 3, payload := .virtual fContent })
          (readOpen.mem.handles.findHandle? 1)
       , checkEq "ALIAS7 read-intent open nextFh binds 2" (2 : UInt64)
          readOpen.mem.handles.nextFh ]
    ++ readRun.checks
    ++ okDataChecks "ALIAS7 read shared handle" readRun.result (fun bytes =>
        [ checkBytesEq "ALIAS7 read binds canonical bytes"
            fContent.data bytes ])
    ++ outHeaderChecks "ALIAS7 read shared handle" 21
        (Fuse.outHeaderSize + 3) readRun.result
    ++ [ checkEq "ALIAS7 read leaves state unchanged" readOpen.mem readRun.mem ]
    ++ listSize.checks
    ++ okXattrSizeChecks "ALIAS7 listxattr size shared node" 7 listSize.result
    ++ outHeaderChecks "ALIAS7 listxattr size shared node" 22
        (Fuse.outHeaderSize + Fuse.getxattrOutSize) listSize.result
    ++ [ checkEq "ALIAS7 listxattr size leaves state unchanged" readRun.mem
          listSize.mem ]
    ++ listData.checks
    ++ okDataChecks "ALIAS7 listxattr data shared node" listData.result
        (fun bytes =>
          [ checkBytesEq "ALIAS7 listxattr binds user.k NUL payload"
              expectedKPayload bytes ])
    ++ outHeaderChecks "ALIAS7 listxattr data shared node" 23
        (Fuse.outHeaderSize + 7) listData.result
    ++ [ checkEq "ALIAS7 listxattr data leaves state unchanged" listSize.mem
          listData.mem ]
    ++ getattrAfter.checks
    ++ okAttrChecks "ALIAS7 getattr after reads" getattrAfter.result (fun out =>
        [ checkEq "ALIAS7 getattr after reads nlink binds 2" (2 : UInt32)
            out.attr.nlink ])
    ++ outHeaderChecks "ALIAS7 getattr after reads" 24
        (Fuse.outHeaderSize + Fuse.attrOutSize) getattrAfter.result
    ++ [ checkEq "ALIAS7 getattr after reads leaves state unchanged"
          listData.mem getattrAfter.mem
       , checkEq "ALIAS7 reads keep a/f binding" (some (3 : NodeId))
          (Fuse.Mem.nodeId? getattrAfter.mem ["a", "f"])
       , checkEq "ALIAS7 reads keep b/g binding" (some (3 : NodeId))
          (Fuse.Mem.nodeId? getattrAfter.mem ["b", "g"]) ]
  { name := "ALIAS7", cases := cases }

-- ALIAS8 ----------------------------------------------------------------------------------------

def alias8Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let mkDir (path : Path) (ino mtime : UInt64) : Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let soloDir := mkDir ["solo"] 10 1
  let dirA := mkDir ["a"] 11 2
  let dirB := mkDir ["b"] 12 3
  let soloAttr : NodeAttr :=
    { ino := 30, size := 2, mode := 0o644, nlink := 7, uid := 1000, gid := 2000,
      mtime := 20, mtimeNsec := 0, atime := 21, atimeNsec := 22, ctime := 23,
      ctimeNsec := 24 }
  let soloContent : VirtualContent := { version := 3, data := bytesOf [42, 43] }
  let soloXattrs : List (ByteArray × ByteArray) :=
    [("user.solo".toUTF8, bytesOf [5])]
  let soloEntry : Entry :=
    { path := ["solo", "s"], kind := .virtual soloContent, attr := soloAttr,
      openPolicy := .allow, contentVersion := 4, writable := false,
      symlinkTarget := none, xattrs := soloXattrs, linkGroup := none }
  let entryAF : Entry :=
    { path := ["a", "f"], kind := .virtual { version := 1, data := bytesOf [1] },
      attr :=
        { ino := 20, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 10, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let entryBG : Entry :=
    { path := ["b", "g"], kind := .virtual { version := 1, data := bytesOf [2] },
      attr :=
        { ino := 21, size := 1, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
          mtime := 11, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let provider0 : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 soloDir
    let s2 := putBaseEntry s1 dirA
    let s3 := putBaseEntry s2 dirB
    let s4 := putBaseEntry s3 soloEntry
    let s5 := putBaseEntry s4 entryAF
    putBaseEntry s5 entryBG
  let groupResult :=
    Fuse.Provider.setAliasGroup provider0 3 [["a", "f"], ["b", "g"]]
  let groupedProvider : Fuse.Provider.State :=
    match groupResult with
    | .ok provider => provider
    | .error _ => provider0
  let expectedTarget : ResolvedTarget :=
    { kind := soloEntry.kind, attr := soloAttr, openPolicy := .allow,
      writable := false, symlinkTarget := none, xattrs := soloXattrs,
      linkGroup := none }
  let storedEntryChecks (label : String) (state : Fuse.Provider.State)
      (path : Path) (expected : Entry) : List CheckCase :=
    match findEntry? state path with
    | some entry =>
      [ checkEq s!"{label} whole entry" expected entry
      , checkEq s!"{label} path" path entry.path
      , checkEq s!"{label} kind" expected.kind entry.kind
      , checkEq s!"{label} attr" expected.attr entry.attr
      , checkEq s!"{label} nlink" expected.attr.nlink entry.attr.nlink
      , checkEq s!"{label} openPolicy" expected.openPolicy entry.openPolicy
      , checkEq s!"{label} contentVersion" expected.contentVersion
          entry.contentVersion
      , checkEq s!"{label} writable" expected.writable entry.writable
      , checkBool s!"{label} symlinkTarget"
          (expected.symlinkTarget == entry.symlinkTarget)
      , checkBool s!"{label} xattrs" (expected.xattrs == entry.xattrs)
      , checkEq s!"{label} linkGroup" expected.linkGroup entry.linkGroup ]
    | none =>
      [ failCase s!"{label} stored entry"
          s!"expected entry at {repr path}, observed none" ]
  let resolveChecks (label : String) (state : Fuse.Provider.State) (logical : Path) :
      List CheckCase :=
    match resolve state scopeA logical with
    | .found target miss =>
      [ checkEq s!"{label} target whole" expectedTarget target
      , checkEq s!"{label} target nlink" (7 : UInt32) target.attr.nlink
      , checkEq s!"{label} target linkGroup none" (none : Option UInt64)
          target.linkGroup
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let snap1 := Snapshot.ofState groupedProvider scopeA 1
  let snapshotChecks (label : String) (snap : Snapshot) : List CheckCase :=
    let lookupCase :=
      match (Snapshot.lookup snap ["solo", "s"]).1 with
      | some entry => [ checkEq s!"{label} snapshot lookup" soloEntry entry ]
      | none =>
        [ failCase s!"{label} snapshot lookup" "expected entry, observed none" ]
    let resolveCase :=
      match (Snapshot.resolve snap ["solo", "s"]).1 with
      | .found target miss =>
        [ checkEq s!"{label} snapshot resolve target" expectedTarget target
        , checkEq s!"{label} snapshot resolve miss" CacheMissAction.none miss ]
      | other =>
        [ failCase s!"{label} snapshot resolve"
            s!"expected found, observed {repr other}" ]
    lookupCase ++ resolveCase
  let mem0 : Fuse.Mem.State :=
    let s0 := Fuse.Mem.empty
    let s1 := Fuse.Mem.putBaseEntry s0 soloDir
    let s2 := Fuse.Mem.putBaseEntry s1 dirA
    let s3 := Fuse.Mem.putBaseEntry s2 dirB
    let s4 := Fuse.Mem.putBaseEntry s3 soloEntry
    let s5 := Fuse.Mem.putBaseEntry s4 entryAF
    Fuse.Mem.putBaseEntry s5 entryBG
  let memGroupResult :=
    Fuse.Provider.setAliasGroup mem0.provider 3 [["a", "f"], ["b", "g"]]
  let memGroupedProvider : Fuse.Provider.State :=
    match memGroupResult with
    | .ok provider => provider
    | .error _ => mem0.provider
  let stateGrouped : Fuse.Mem.State :=
    { mem0 with provider := memGroupedProvider }
  let snapM := Snapshot.ofState memGroupedProvider scopeA 1
  let stateInstalled := Fuse.Mem.installSnapshot stateGrouped snapM
  let (stateSolo, resSolo) :=
    Fuse.Mem.resolveNode stateInstalled scopeA ["solo", "s"]
  let soloId : UInt64 :=
    match resSolo with
    | .found node _ => node.id
    | _ => 0
  let expectedSoloNode (id : UInt64) : Node :=
    { id := id, kind := soloEntry.kind, attr := soloEntry.attr,
      openPolicy := soloEntry.openPolicy, writable := soloEntry.writable,
      symlinkTarget := soloEntry.symlinkTarget }
  let nodeResolveChecks (label : String) (state : Fuse.Mem.State)
      (result : Fuse.Mem.ResolveResult) (expectedId : UInt64) : List CheckCase :=
    match result with
    | .found node miss =>
      [ checkEq s!"{label} node whole" (expectedSoloNode expectedId) node
      , checkEq s!"{label} node id binds solo id" expectedId node.id
      , checkEq s!"{label} node nlink binds authored 7" (7 : UInt32)
          node.attr.nlink
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let (stateRefreshed, report1) :=
    Fuse.Mem.refreshSnapshot stateSolo scopeA stateSolo.provider
  let removalResult :=
    Fuse.Provider.setAliasGroup stateRefreshed.provider 3 [["a", "f"]]
  let providerRemoved : Fuse.Provider.State :=
    match removalResult with
    | .ok provider => provider
    | .error _ => stateRefreshed.provider
  let (stateAfter, report2) :=
    Fuse.Mem.refreshSnapshot stateRefreshed scopeA providerRemoved
  let snapAfter? := Fuse.Mem.snapshotFor? stateAfter scopeA
  let snapAfter : Snapshot := snapAfter?.getD snapM
  let resolveAfter := Fuse.Mem.resolveNode stateAfter scopeA ["solo", "s"]
  let isOkGroup (result : Except Errno Fuse.Provider.State) : Bool :=
    match result with
    | .ok _ => true
    | .error _ => false
  let cases : List CheckCase :=
    [ checkEq "ALIAS8 setup provider grouping ok" true (isOkGroup groupResult)
    , checkEq "ALIAS8 setup group member linkGroup binds 3" (some (some 3))
        ((findEntry? groupedProvider ["a", "f"]).map (fun entry => entry.linkGroup))
    , checkEq "ALIAS8 setup group member nlink binds 2" (some 2)
        ((findEntry? groupedProvider ["a", "f"]).map
          (fun entry => entry.attr.nlink)) ]
    ++ storedEntryChecks "ALIAS8 grouped solo" groupedProvider ["solo", "s"]
        soloEntry
    ++ storedEntryChecks "ALIAS8 grouped solo dir" groupedProvider ["solo"]
        soloDir
    ++ storedEntryChecks "ALIAS8 grouped dir a" groupedProvider ["a"] dirA
    ++ storedEntryChecks "ALIAS8 grouped dir b" groupedProvider ["b"] dirB
    ++ resolveChecks "ALIAS8 grouped provider resolve solo" groupedProvider
        ["solo", "s"]
    ++ snapshotChecks "ALIAS8 grouped" snap1
    ++ [ checkEq "ALIAS8 setup mem grouping ok" true (isOkGroup memGroupResult)
       , checkEq "ALIAS8 solo node id nonzero" true (soloId != 0)
       , checkEq "ALIAS8 solo nodeId binds solo" (some soloId)
          (Fuse.Mem.nodeId? stateSolo ["solo", "s"])
       , checkEq "ALIAS8 solo nodePath binds solo" (some ["solo", "s"])
          (Fuse.Mem.nodePath? stateSolo soloId)
       , checkEq "ALIAS8 solo node not retired" false
          (Fuse.Mem.isRetiredNodeId stateSolo soloId) ]
    ++ nodeResolveChecks "ALIAS8 solo first resolution" stateSolo resSolo soloId
    ++ [ checkEq "ALIAS8 unchanged refresh report changed empty" ([] : List Path)
          report1.changed
       , checkEq "ALIAS8 unchanged refresh report removed empty" ([] : List Path)
          report1.removed
       , checkEq "ALIAS8 unchanged refresh report generation 1" (1 : UInt64)
          report1.generation
       , checkEq "ALIAS8 unchanged refresh keeps solo node id" (some soloId)
          (Fuse.Mem.nodeId? stateRefreshed ["solo", "s"])
       , checkEq "ALIAS8 unchanged refresh keeps solo nodePath" (some ["solo", "s"])
          (Fuse.Mem.nodePath? stateRefreshed soloId)
       , checkEq "ALIAS8 unchanged refresh solo not retired" false
          (Fuse.Mem.isRetiredNodeId stateRefreshed soloId)
       , checkEq "ALIAS8 unchanged refresh keeps provider entry"
          (some soloEntry) (findEntry? stateRefreshed.provider ["solo", "s"]) ]
    ++ nodeResolveChecks "ALIAS8 unchanged refresh resolution"
        stateRefreshed (Fuse.Mem.resolveNode stateRefreshed scopeA ["solo", "s"]).2
        soloId
    ++ [ checkEq "ALIAS8 setup membership removal ok" true
          (isOkGroup removalResult)
       , checkEq "ALIAS8 changed refresh increments generation" (2 : UInt64)
          report2.generation ]
    ++ storedEntryChecks "ALIAS8 after removal solo" stateAfter.provider
        ["solo", "s"] soloEntry
    ++ storedEntryChecks "ALIAS8 after removal solo dir" stateAfter.provider
        ["solo"] soloDir
    ++ storedEntryChecks "ALIAS8 after removal dir a" stateAfter.provider
        ["a"] dirA
    ++ storedEntryChecks "ALIAS8 after removal dir b" stateAfter.provider
        ["b"] dirB
    ++ resolveChecks "ALIAS8 after removal provider resolve solo"
        stateAfter.provider ["solo", "s"]
    ++ snapshotChecks "ALIAS8 after removal refreshed" snapAfter
    ++ [ checkEq "ALIAS8 after removal snapshot installed" true
          snapAfter?.isSome
       , checkEq "ALIAS8 after removal keeps solo node id" (some soloId)
          (Fuse.Mem.nodeId? stateAfter ["solo", "s"])
       , checkEq "ALIAS8 after removal keeps solo nodePath" (some ["solo", "s"])
          (Fuse.Mem.nodePath? stateAfter soloId)
       , checkEq "ALIAS8 after removal solo not retired" false
          (Fuse.Mem.isRetiredNodeId stateAfter soloId)
       , checkEq "ALIAS8 after removal nextNodeId unchanged"
          stateSolo.nextNodeId stateAfter.nextNodeId ]
    ++ nodeResolveChecks "ALIAS8 after removal resolution" stateAfter
        resolveAfter.2 soloId
  { name := "ALIAS8", cases := cases }

-- ALIAS9 ----------------------------------------------------------------------------------------

def alias9Group : CheckGroup :=
  let scopeA : UserScope := { uid := 1000, gid := 2000 }
  let scopeB : UserScope := { uid := 1001, gid := 2001 }
  let mkDir (path : Path) (ino mtime : UInt64) : Entry :=
    { path := path, kind := .directory,
      attr :=
        { ino := ino, size := 0, mode := 0o755, nlink := 2, uid := 1000, gid := 2000,
          mtime := mtime, mtimeNsec := 0 },
      openPolicy := .mode, writable := false }
  let dirA := mkDir ["a"] 10 1
  let dirB := mkDir ["b"] 11 2
  let dirD := mkDir ["d"] 12 3
  let dirU := mkDir ["u"] 13 4
  let canonContent : VirtualContent := { version := 4, data := bytesOf [1, 2, 3] }
  let canonXattrs : List (ByteArray × ByteArray) :=
    [("user.a".toUTF8, bytesOf [1]), ("user.b".toUTF8, bytesOf [2])]
  let canonAttr : NodeAttr :=
    { ino := 20, size := 3, mode := 0o644, nlink := 1, uid := 1000, gid := 2000,
      mtime := 10, mtimeNsec := 5, atime := 7, atimeNsec := 8, ctime := 11,
      ctimeNsec := 12 }
  let entryAF : Entry :=
    { path := ["a", "f"], kind := .virtual canonContent, attr := canonAttr,
      openPolicy := .allow, contentVersion := 2, writable := false,
      symlinkTarget := none, xattrs := canonXattrs, linkGroup := none }
  let entryBG : Entry :=
    { path := ["b", "g"], kind := .virtual { version := 1, data := bytesOf [9] },
      attr :=
        { ino := 21, size := 1, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 20, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let entryUH : Entry :=
    { path := ["u", "h"], kind := .virtual { version := 2, data := bytesOf [7, 8] },
      attr :=
        { ino := 22, size := 2, mode := 0o444, nlink := 1, uid := 1000, gid := 2000,
          mtime := 30, mtimeNsec := 0 },
      openPolicy := .mode, contentVersion := 0, writable := false,
      symlinkTarget := none, xattrs := [], linkGroup := none }
  let baseState : Fuse.Provider.State :=
    let s0 : Fuse.Provider.State := {}
    let s1 := putBaseEntry s0 dirA
    let s2 := putBaseEntry s1 dirB
    let s3 := putBaseEntry s2 dirD
    let s4 := putBaseEntry s3 dirU
    let s5 := putBaseEntry s4 entryAF
    let s6 := putBaseEntry s5 entryBG
    putBaseEntry s6 entryUH
  let state0 : Fuse.Provider.State :=
    markCached (markCached baseState scopeA ["a", "f"] 1) scopeB ["a", "f"] 1
  let groupResult :=
    Fuse.Provider.setAliasGroup state0 7 [["a", "f"], ["b", "g"]]
  let groupedState : Fuse.Provider.State :=
    match groupResult with
    | .ok state => state
    | .error _ => state0
  let groupedCached : Fuse.Provider.State :=
    let s1 := markCached groupedState scopeA ["a", "f"] 1
    let s2 := markCached s1 scopeB ["a", "f"] 1
    let s3 := markCached s2 scopeA ["b", "g"] 1
    let s4 := markCached s3 scopeB ["b", "g"] 1
    markCached s4 scopeA ["u", "h"] 1
  let invalList : List Path := [["a", "f"], ["a", "..", "f"]]
  let rofsList : List Path := [["a", "f"], ["a", ".metadata.json"]]
  let noentList : List Path := [["a", "f"], ["a", "missing"]]
  let ungroupedInval := Fuse.Provider.setAliasGroup state0 7 invalList
  let ungroupedRofs := Fuse.Provider.setAliasGroup state0 7 rofsList
  let ungroupedNoent := Fuse.Provider.setAliasGroup state0 7 noentList
  let groupedInval := Fuse.Provider.setAliasGroup groupedCached 7 invalList
  let groupedRofs := Fuse.Provider.setAliasGroup groupedCached 7 rofsList
  let groupedNoent := Fuse.Provider.setAliasGroup groupedCached 7 noentList
  let clearResult := Fuse.Provider.setAliasGroup groupedCached 7 []
  let clearedState : Fuse.Provider.State :=
    match clearResult with
    | .ok state => state
    | .error _ => groupedCached
  let isOk (result : Except Errno Fuse.Provider.State) : Bool :=
    match result with
    | .ok _ => true
    | .error _ => false
  let errorChecks (label : String) (expected : Errno)
      (result : Except Errno Fuse.Provider.State) : List CheckCase :=
    [ checkEq s!"{label} returns exact error" true
        (match result with
         | .error errno => errno == expected
         | .ok _ => false)
    , checkEq s!"{label} returns not ok" true
        (match result with
         | .error _ => true
         | .ok _ => false) ]
  let hasCache (state : Fuse.Provider.State) (scope : UserScope)
      (path : Path) : Bool :=
    state.cache.any (fun cached =>
      cached.scope == scope && cached.path == path)
  let storedEntryChecks (label : String) (state : Fuse.Provider.State) (path : Path)
      (expected : Entry) : List CheckCase :=
    match findEntry? state path with
    | some entry =>
      [ checkEq s!"{label} whole entry" expected entry
      , checkEq s!"{label} path" path entry.path
      , checkEq s!"{label} kind" expected.kind entry.kind
      , checkEq s!"{label} attr" expected.attr entry.attr
      , checkEq s!"{label} nlink" expected.attr.nlink entry.attr.nlink
      , checkEq s!"{label} openPolicy" expected.openPolicy entry.openPolicy
      , checkEq s!"{label} contentVersion" expected.contentVersion
          entry.contentVersion
      , checkEq s!"{label} writable" expected.writable entry.writable
      , checkBool s!"{label} symlinkTarget"
          (expected.symlinkTarget == entry.symlinkTarget)
      , checkBool s!"{label} xattrs" (expected.xattrs == entry.xattrs)
      , checkEq s!"{label} linkGroup" expected.linkGroup entry.linkGroup ]
    | none =>
      [ failCase s!"{label} stored entry"
          s!"expected entry at {repr path}, observed none" ]
  let synced (path : Path) (nlink : UInt32) (group : Option UInt64) : Entry :=
    let attr' := { entryAF.attr with nlink := nlink }
    { entryAF with path := path, attr := attr', linkGroup := group }
  let groupedAF := synced ["a", "f"] 2 (some 7)
  let groupedBG := synced ["b", "g"] 2 (some 7)
  let clearedAF := synced ["a", "f"] 1 none
  let clearedBG := synced ["b", "g"] 1 none
  let resolveClearedChecks (label : String) (logical : Path)
      (expected : Entry) : List CheckCase :=
    let expectedTarget : ResolvedTarget :=
      { kind := expected.kind, attr := expected.attr,
        openPolicy := expected.openPolicy, writable := expected.writable,
        symlinkTarget := expected.symlinkTarget, xattrs := expected.xattrs,
        linkGroup := expected.linkGroup }
    match resolve clearedState scopeA logical with
    | .found target miss =>
      [ checkEq s!"{label} target whole" expectedTarget target
      , checkEq s!"{label} target linkGroup none" (none : Option UInt64)
          target.linkGroup
      , checkEq s!"{label} target nlink binds 1" (1 : UInt32) target.attr.nlink
      , checkEq s!"{label} miss none" CacheMissAction.none miss ]
    | other =>
      [ failCase s!"{label} resolution" s!"expected found, observed {repr other}" ]
  let unchangedChecks (label : String) (path : Path) : List CheckCase :=
    match findEntry? state0 path, findEntry? clearedState path with
    | some expected, some observed =>
      [ checkEq s!"{label} unchanged" expected observed ]
    | some _, none =>
      [ failCase s!"{label} entry" "expected entry, observed none" ]
    | none, _ =>
      [ failCase s!"{label} base entry"
          s!"expected base entry at {repr path}, observed none" ]
  let cases : List CheckCase :=
    [ checkEq "ALIAS9 setup grouping returns ok" true (isOk groupResult)
    , checkEq "ALIAS9 setup grouped a/f linkGroup 7" (some (some 7))
        ((findEntry? groupedState ["a", "f"]).map (fun entry => entry.linkGroup))
    , checkEq "ALIAS9 setup grouped b/g nlink 2" (some 2)
        ((findEntry? groupedState ["b", "g"]).map
          (fun entry => entry.attr.nlink)) ]
    ++ errorChecks "ALIAS9 ungrouped invalid member" .inval ungroupedInval
    ++ errorChecks "ALIAS9 ungrouped synthetic member" .rofs ungroupedRofs
    ++ errorChecks "ALIAS9 ungrouped missing member" .noent ungroupedNoent
    ++ storedEntryChecks "ALIAS9 ungrouped cached a/f" state0 ["a", "f"] entryAF
    ++ [ checkEq "ALIAS9 ungrouped cached a/f linkGroup none"
          (some (none : Option UInt64))
          ((findEntry? state0 ["a", "f"]).map (fun entry => entry.linkGroup))
       , checkEq "ALIAS9 ungrouped cached a/f nlink 1" (some 1)
          ((findEntry? state0 ["a", "f"]).map (fun entry => entry.attr.nlink))
       , checkEq "ALIAS9 ungrouped cached scopeA a/f cache present" true
          (hasCache state0 scopeA ["a", "f"])
       , checkEq "ALIAS9 ungrouped cached scopeB a/f cache present" true
          (hasCache state0 scopeB ["a", "f"]) ]
    ++ errorChecks "ALIAS9 grouped invalid member" .inval groupedInval
    ++ errorChecks "ALIAS9 grouped synthetic member" .rofs groupedRofs
    ++ errorChecks "ALIAS9 grouped missing member" .noent groupedNoent
    ++ storedEntryChecks "ALIAS9 grouped cached a/f" groupedCached ["a", "f"]
        groupedAF
    ++ storedEntryChecks "ALIAS9 grouped cached b/g" groupedCached ["b", "g"]
        groupedBG
    ++ [ checkEq "ALIAS9 grouped cached a/f linkGroup 7" (some (some 7))
          ((findEntry? groupedCached ["a", "f"]).map
            (fun entry => entry.linkGroup))
       , checkEq "ALIAS9 grouped cached a/f nlink 2" (some 2)
          ((findEntry? groupedCached ["a", "f"]).map
            (fun entry => entry.attr.nlink))
       , checkEq "ALIAS9 grouped cached b/g linkGroup 7" (some (some 7))
          ((findEntry? groupedCached ["b", "g"]).map
            (fun entry => entry.linkGroup))
       , checkEq "ALIAS9 grouped cached b/g nlink 2" (some 2)
          ((findEntry? groupedCached ["b", "g"]).map
            (fun entry => entry.attr.nlink))
       , checkEq "ALIAS9 grouped cached scopeA a/f cache present" true
          (hasCache groupedCached scopeA ["a", "f"])
       , checkEq "ALIAS9 grouped cached scopeB a/f cache present" true
          (hasCache groupedCached scopeB ["a", "f"])
       , checkEq "ALIAS9 grouped cached scopeA b/g cache present" true
          (hasCache groupedCached scopeA ["b", "g"])
       , checkEq "ALIAS9 grouped cached scopeB b/g cache present" true
          (hasCache groupedCached scopeB ["b", "g"])
       , checkEq "ALIAS9 grouped cached scopeA u/h cache present" true
          (hasCache groupedCached scopeA ["u", "h"]) ]
    ++ [ checkEq "ALIAS9 clear returns ok" true (isOk clearResult) ]
    ++ storedEntryChecks "ALIAS9 cleared a/f" clearedState ["a", "f"] clearedAF
    ++ storedEntryChecks "ALIAS9 cleared b/g" clearedState ["b", "g"] clearedBG
    ++ [ checkEq "ALIAS9 cleared a/f linkGroup none" (some (none : Option UInt64))
          ((findEntry? clearedState ["a", "f"]).map
            (fun entry => entry.linkGroup))
       , checkEq "ALIAS9 cleared a/f nlink 1" (some 1)
          ((findEntry? clearedState ["a", "f"]).map
            (fun entry => entry.attr.nlink))
       , checkEq "ALIAS9 cleared b/g linkGroup none" (some (none : Option UInt64))
          ((findEntry? clearedState ["b", "g"]).map
            (fun entry => entry.linkGroup))
       , checkEq "ALIAS9 cleared b/g nlink 1" (some 1)
          ((findEntry? clearedState ["b", "g"]).map
            (fun entry => entry.attr.nlink)) ]
    ++ resolveClearedChecks "ALIAS9 cleared resolve a/f" ["a", "f"] clearedAF
    ++ resolveClearedChecks "ALIAS9 cleared resolve b/g" ["b", "g"] clearedBG
    ++ [ checkEq "ALIAS9 cleared drops scopeA a/f cache" false
          (hasCache clearedState scopeA ["a", "f"])
       , checkEq "ALIAS9 cleared drops scopeB a/f cache" false
          (hasCache clearedState scopeB ["a", "f"])
       , checkEq "ALIAS9 cleared drops scopeA b/g cache" false
          (hasCache clearedState scopeA ["b", "g"])
       , checkEq "ALIAS9 cleared drops scopeB b/g cache" false
          (hasCache clearedState scopeB ["b", "g"])
       , checkEq "ALIAS9 cleared keeps scopeA u/h cache" true
          (hasCache clearedState scopeA ["u", "h"]) ]
    ++ unchangedChecks "ALIAS9 cleared u/h" ["u", "h"]
    ++ unchangedChecks "ALIAS9 cleared dir a" ["a"]
    ++ unchangedChecks "ALIAS9 cleared dir d" ["d"]
    ++ unchangedChecks "ALIAS9 cleared dir u" ["u"]
  { name := "ALIAS9", cases := cases }

def main : IO Unit := do
  let groups :=
    [ mem1Group, mem2Group, mem3Group, mem4Group, mem5Group, mem6Group,
      mem7Group, mem8Group, mem9Group, mem10Group, mem11Group, mem12Group,
      mem13Group, wm1Group, wm2Group, wm3aGroup, wm3bGroup, wm4aGroup, wm4bGroup,
      wm5aGroup, wm5bGroup, wm6aGroup, wm6bGroup, wm7aGroup, wm7bGroup,
      wm8aGroup, wm8bGroup, wm9Group, wm10Group, wm11Group, wm12Group,
      wm13Group, mem14Group, wm14Group, wm15Group, wm16Group, wm17aGroup,
      wm17bGroup, wm18Group, wm19Group, wm20Group, mem15Group, mem16Group,
      wm21Group, wm22Group, wm23Group, mem17Group, mem18Group, mem19Group,
      mem20Group, wm24Group, wm25Group, wm26Group, wm27Group, wm28Group,
      alias1Group, alias2Group, alias3Group, alias5Group, alias7Group,
      alias8Group, alias9Group ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseMemCheck

def main : IO Unit := FuseMemCheck.main
