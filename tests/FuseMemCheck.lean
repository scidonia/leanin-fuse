import Fuse
import Fuse.Provider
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

def main : IO Unit := do
  let groups :=
    [ mem1Group, mem2Group, mem3Group, mem4Group, mem5Group, mem6Group ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseMemCheck

def main : IO Unit := FuseMemCheck.main
