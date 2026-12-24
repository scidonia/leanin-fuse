import Fuse
import Fuse.Provider
import Std

/-!
# `fuse-projection-check`

Deterministic in-process checks for the public `Fuse.Projection` projection and authorization
model. Each check group is named by its requirement ID; projected nodes, credentials, virtual
content, open policies, and handle-table state are constructed as plain values, and every
observed outcome, stored handle, and table state is compared against the constructed values.
-/

namespace FuseProjectionCheck

open Fuse
open Fuse.Projection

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

-- POSIX permission bits from `<sys/stat.h>`: S_IRUSR = 0400, S_IXUSR = 0100,
-- S_IRGRP = 0040, S_IROTH = 0004.
def permOwnerRead : UInt32 := 0x100
def permOwnerExec : UInt32 := 0x40
def permGroupRead : UInt32 := 0x20
def permOtherRead : UInt32 := 0x4

def mkCred (uid gid pid : UInt32) : Credential :=
  { uid, gid, pid }

def handleChecks (label : String) (expected : Handle) (observed : Option Handle) : List CheckCase :=
  match observed with
  | some h =>
    [ checkEq s!"{label} stored handle" (some expected) observed
    , checkEq s!"{label} stored fh" expected.fh h.fh
    , checkEq s!"{label} stored nodeId" expected.nodeId h.nodeId
    , checkEq s!"{label} stored payload" expected.payload h.payload
    ]
  | none =>
    [ failCase s!"{label} stored handle" s!"expected some {repr expected}, observed none" ]

def checkPassthroughGrant (label : String) (table : HandleTable) (node : Node)
    (cred : Credential) (backingId : Int32) : List CheckCase :=
  let priorFh := table.nextFh
  let (table', outcome) := HandleTable.openNode table node cred
  let expectedHandle : Handle :=
    { fh := priorFh, nodeId := node.id, payload := .passthrough backingId }
  [ checkEq s!"{label} outcome" (OpenOutcome.passthrough backingId) outcome
  , checkEq s!"{label} nextFh" (priorFh + 1) table'.nextFh
  ] ++ handleChecks s!"{label} handle" expectedHandle (table'.findHandle? priorFh)

def checkDenied (label : String) (table : HandleTable) (node : Node) (cred : Credential)
    (errno : Errno) : List CheckCase :=
  let (table', outcome) := HandleTable.openNode table node cred
  [ checkEq s!"{label} outcome" (OpenOutcome.denied errno) outcome
  , checkEq s!"{label} table unchanged" table table'
  , checkEq s!"{label} nextFh unchanged" table.nextFh table'.nextFh
  , checkEq s!"{label} handles unchanged" table.handles table'.handles
  , checkEq s!"{label} no handle at nextFh" (none : Option Handle)
      (table'.findHandle? table.nextFh)
  ]

def fieldChecks {α : Type} [BEq α] [Repr α] (field : String) (get : NodeAttr → α)
    (expected1 expected2 expected3 : α) (n1 n2 n3 : Node) : List CheckCase :=
  [ checkEq s!"directory {field}" expected1 (get n1.attr)
  , checkEq s!"backing {field}" expected2 (get n2.attr)
  , checkEq s!"virtual {field}" expected3 (get n3.attr)
  , checkBool s!"{field} differs across nodes"
      (get n1.attr != get n2.attr && get n1.attr != get n3.attr &&
        get n2.attr != get n3.attr)
  ]

def checkRead (label : String) (content : VirtualContent) (offset : UInt64) (length : UInt32)
    (expected : List Nat) : CheckCase :=
  checkEq label (bytesOf expected).toList (content.read offset length).toList

def snapshotChecks (label : String) (content : VirtualContent) (expectedSize : UInt64)
    (readLength : UInt32) (expectedRead : List Nat) (snapshot : VirtualContent) :
    List CheckCase :=
  [ checkEq s!"{label} version" content.version snapshot.version
  , checkEq s!"{label} data" content.data.toList snapshot.data.toList
  , checkEq s!"{label} size" expectedSize snapshot.size
  , checkRead s!"{label} read (0,{readLength.toNat})" snapshot 0 readLength expectedRead
  ]

def outcomeSnapshotChecks (label : String) (content : VirtualContent) (expectedSize : UInt64)
    (readLength : UInt32) (expectedRead : List Nat) (outcome : OpenOutcome) : List CheckCase :=
  match outcome with
  | .virtual snapshot =>
    snapshotChecks label content expectedSize readLength expectedRead snapshot
  | other =>
    [ failCase s!"{label} outcome"
        s!"expected virtual {repr content}, observed {repr other}" ]

def storedSnapshotChecks (label : String) (content : VirtualContent) (expectedSize : UInt64)
    (readLength : UInt32) (expectedRead : List Nat) (observed : Option Handle) :
    List CheckCase :=
  match observed with
  | some h =>
    match h.payload with
    | .virtual snapshot =>
      snapshotChecks label content expectedSize readLength expectedRead snapshot
    | other =>
      [ failCase s!"{label} payload"
          s!"expected virtual {repr content}, observed {repr other}" ]
  | none =>
    [ failCase s!"{label} handle" "expected a stored handle, observed none" ]

-- PRJ1 ------------------------------------------------------------------------------------------

def prj1Group : CheckGroup :=
  let content : VirtualContent := { version := 3, data := bytesOf [7, 8, 9] }
  let attrDir : NodeAttr :=
    { ino := 11, size := 101, mode := permOwnerRead + permGroupRead + permOtherRead,
      nlink := 2, uid := 1001, gid := 2001, mtime := 10001, mtimeNsec := 11 }
  let attrBacking : NodeAttr :=
    { ino := 22, size := 202, mode := permOwnerRead + permOtherRead,
      nlink := 3, uid := 1002, gid := 2002, mtime := 20002, mtimeNsec := 22 }
  let attrVirtual : NodeAttr :=
    { ino := 33, size := 303, mode := permOwnerRead + permGroupRead,
      nlink := 4, uid := 1003, gid := 2003, mtime := 30003, mtimeNsec := 33 }
  let dirNode : Node := { id := 101, kind := .directory, attr := attrDir }
  let backingNode : Node := { id := 202, kind := .backing (-3), attr := attrBacking }
  let virtualNode : Node := { id := 303, kind := .virtual content, attr := attrVirtual }
  let fieldCases :=
    fieldChecks "ino" NodeAttr.ino attrDir.ino attrBacking.ino attrVirtual.ino
        dirNode backingNode virtualNode
    ++ fieldChecks "size" NodeAttr.size attrDir.size attrBacking.size attrVirtual.size
        dirNode backingNode virtualNode
    ++ fieldChecks "mode" NodeAttr.mode attrDir.mode attrBacking.mode attrVirtual.mode
        dirNode backingNode virtualNode
    ++ fieldChecks "nlink" NodeAttr.nlink attrDir.nlink attrBacking.nlink attrVirtual.nlink
        dirNode backingNode virtualNode
    ++ fieldChecks "uid" NodeAttr.uid attrDir.uid attrBacking.uid attrVirtual.uid
        dirNode backingNode virtualNode
    ++ fieldChecks "gid" NodeAttr.gid attrDir.gid attrBacking.gid attrVirtual.gid
        dirNode backingNode virtualNode
    ++ fieldChecks "mtime" NodeAttr.mtime attrDir.mtime attrBacking.mtime attrVirtual.mtime
        dirNode backingNode virtualNode
    ++ fieldChecks "mtimeNsec" NodeAttr.mtimeNsec attrDir.mtimeNsec attrBacking.mtimeNsec
        attrVirtual.mtimeNsec dirNode backingNode virtualNode
  let nodeCases : List CheckCase :=
    [ checkEq "directory kind" NodeKind.directory dirNode.kind
    , checkEq "directory id" (101 : NodeId) dirNode.id
    , checkEq "directory attr" attrDir dirNode.attr
    , checkEq "directory default openPolicy" OpenPolicy.mode dirNode.openPolicy
    , checkEq "backing kind" (NodeKind.backing (-3)) backingNode.kind
    , checkEq "backing id" (202 : NodeId) backingNode.id
    , checkEq "backing attr" attrBacking backingNode.attr
    , checkEq "backing default openPolicy" OpenPolicy.mode backingNode.openPolicy
    , checkEq "virtual kind" (NodeKind.virtual content) virtualNode.kind
    , checkEq "virtual id" (303 : NodeId) virtualNode.id
    , checkEq "virtual attr" attrVirtual virtualNode.attr
    , checkEq "virtual default openPolicy" OpenPolicy.mode virtualNode.openPolicy
    ]
  { name := "PRJ1", cases := nodeCases ++ fieldCases }

-- PRJ2 ------------------------------------------------------------------------------------------

def prj2Group : CheckGroup :=
  let attrOf (mode : UInt32) : NodeAttr :=
    { ino := 21, size := 210, mode := mode, nlink := 1, uid := 1000, gid := 2000,
      mtime := 2001, mtimeNsec := 22 }
  let nodeOf (mode : UInt32) : Node :=
    { id := 21, kind := .backing 7, attr := attrOf mode, openPolicy := .mode }
  let table : HandleTable := {}
  let pid : UInt32 := 9001
  let credOwnerOtherGid := mkCred 1000 3000 pid
  let credOwnerSameGid := mkCred 1000 2000 pid
  let credGroup := mkCred 1500 2000 pid
  let credOther := mkCred 1500 3000 pid
  let cases : List CheckCase :=
    checkPassthroughGrant "(a) owner read grants" table (nodeOf permOwnerRead)
        credOwnerOtherGid 7
    ++ checkDenied "(b) owner read absent denies despite group and other read" table
        (nodeOf (permGroupRead + permOtherRead)) credOwnerSameGid .acces
    ++ checkPassthroughGrant "(c) group read grants" table (nodeOf permGroupRead)
        credGroup 7
    ++ checkPassthroughGrant "(d) mode 0444 grants group read" table
        (nodeOf (permOwnerRead + permGroupRead + permOtherRead)) credGroup 7
    ++ checkDenied "(e) owner execute bit is not group read" table
        (nodeOf permOwnerExec) credGroup .acces
    ++ checkDenied "(f) group match excludes other read" table
        (nodeOf permOtherRead) credGroup .acces
    ++ checkPassthroughGrant "(g) other read grants when uid and gid differ" table
        (nodeOf permOtherRead) credOther 7
    ++ checkDenied "(h) mode 0000 denies" table (nodeOf 0) credOther .acces
  { name := "PRJ2", cases := cases }

-- PRJ3 ------------------------------------------------------------------------------------------

def prj3Group : CheckGroup :=
  let table : HandleTable := {}
  let attrReadable : NodeAttr :=
    { ino := 31, size := 310, mode := permOwnerRead + permGroupRead + permOtherRead,
      nlink := 1, uid := 1000, gid := 2000, mtime := 3001, mtimeNsec := 33 }
  let attrNone : NodeAttr := { attrReadable with mode := 0 }
  let credMismatch := mkCred 1500 3000 9003
  let credOwner := mkCred 1000 2000 9003
  let backingAllow : Node :=
    { id := 31, kind := .backing 8, attr := attrNone, openPolicy := .allow }
  let backingDenyPerm : Node :=
    { id := 31, kind := .backing 8, attr := attrReadable, openPolicy := .deny .perm }
  let backingDenyAcces : Node :=
    { id := 31, kind := .backing 8, attr := attrReadable, openPolicy := .deny .acces }
  let dirAllow : Node :=
    { id := 32, kind := .directory, attr := attrReadable, openPolicy := .allow }
  let dirDenyPerm : Node :=
    { id := 32, kind := .directory, attr := attrReadable, openPolicy := .deny .perm }
  let dirMode : Node :=
    { id := 32, kind := .directory, attr := attrReadable, openPolicy := .mode }
  let cases : List CheckCase :=
    checkPassthroughGrant ".allow grants backing regardless of mode and uid/gid" table
        backingAllow credMismatch 8
    ++ checkDenied ".deny .perm refuses readable node with .perm" table
        backingDenyPerm credOwner .perm
    ++ checkDenied ".deny .acces refuses readable node with .acces" table
        backingDenyAcces credOwner .acces
    ++ checkDenied "directory with .allow denies .isdir" table dirAllow credOwner .isdir
    ++ checkDenied "directory with .deny .perm denies .isdir before policy" table
        dirDenyPerm credOwner .isdir
    ++ checkDenied "directory with .mode and owner read denies .isdir" table
        dirMode credOwner .isdir
  { name := "PRJ3", cases := cases }

-- PRJ4 ------------------------------------------------------------------------------------------

def prj4Group : CheckGroup :=
  let attrOf (ino : UInt64) (mode : UInt32) : NodeAttr :=
    { ino := ino, size := 410, mode := mode, nlink := 1, uid := 1000, gid := 2000,
      mtime := 4001, mtimeNsec := 44 }
  let cred := mkCred 1500 3000 9004
  let node41 : Node :=
    { id := 41, kind := .backing (-7), attr := attrOf 41 0, openPolicy := .allow }
  let node42 : Node :=
    { id := 42, kind := .backing 9, attr := attrOf 42 0, openPolicy := .allow }
  let nodeDenied : Node :=
    { id := 43, kind := .backing 11, attr := attrOf 43 0, openPolicy := .mode }
  let node44 : Node :=
    { id := 44, kind := .backing 13, attr := attrOf 44 0, openPolicy := .allow }
  let node45 : Node :=
    { id := 45, kind := .backing 17, attr := attrOf 45 0, openPolicy := .allow }
  let t0 : HandleTable := {}
  let (t1, o1) := HandleTable.openNode t0 node41 cred
  let (t2, o2) := HandleTable.openNode t1 node42 cred
  let (t3, o3) := HandleTable.openNode t2 nodeDenied cred
  let (t4, o4) := HandleTable.openNode t3 node44 cred
  let t5 := t4.releaseHandle 1
  let t6 := t5.releaseHandle 99
  let (t7, o7) := HandleTable.openNode t6 node45 cred
  let h1 : Handle := { fh := 1, nodeId := 41, payload := .passthrough (-7) }
  let h2 : Handle := { fh := 2, nodeId := 42, payload := .passthrough 9 }
  let h3 : Handle := { fh := 3, nodeId := 44, payload := .passthrough 13 }
  let h4 : Handle := { fh := 4, nodeId := 45, payload := .passthrough 17 }
  let cases : List CheckCase :=
    [ checkEq "fresh table nextFh" (1 : UInt64) t0.nextFh
    , checkEq "fresh table handles" ([] : List Handle) t0.handles
    , checkEq "first outcome passthrough" (OpenOutcome.passthrough (-7)) o1
    , checkEq "first nextFh" (2 : UInt64) t1.nextFh
    ] ++ handleChecks "first handle" h1 (t1.findHandle? 1)
    ++ [ checkEq "second outcome passthrough" (OpenOutcome.passthrough 9) o2
       , checkEq "second nextFh" (3 : UInt64) t2.nextFh
       ] ++ handleChecks "second handle" h2 (t2.findHandle? 2)
    ++ handleChecks "first handle remains after second open" h1 (t2.findHandle? 1)
    ++ [ checkEq "two handles stored" 2 t2.handles.length
       , checkBool "handles 1 and 2 have distinct fh"
           ((t2.findHandle? 1).map (fun h => h.fh) != (t2.findHandle? 2).map (fun h => h.fh))
       , checkEq "denied open outcome" (OpenOutcome.denied .acces) o3
       , checkEq "denied open table unchanged" t2 t3
       , checkEq "denied open nextFh unchanged" (3 : UInt64) t3.nextFh
       , checkEq "denied open handles unchanged" t2.handles t3.handles
       , checkEq "denied open leaves next fh unused" (none : Option Handle)
           (t3.findHandle? 3)
       , checkEq "next grant outcome" (OpenOutcome.passthrough 13) o4
       , checkEq "next grant nextFh" (4 : UInt64) t4.nextFh
       ] ++ handleChecks "next grant handle" h3 (t4.findHandle? 3)
    ++ [ checkEq "release handle 1 removes it" (none : Option Handle) (t5.findHandle? 1)
       , checkEq "release keeps nextFh" (4 : UInt64) t5.nextFh
       ] ++ handleChecks "handle 2 after release" h2 (t5.findHandle? 2)
    ++ handleChecks "handle 3 after release" h3 (t5.findHandle? 3)
    ++ [ checkEq "release unknown handle leaves table equal" t5 t6
       , checkEq "release unknown handle keeps nextFh" (4 : UInt64) t6.nextFh
       , checkEq "post-release grant outcome" (OpenOutcome.passthrough 17) o7
       , checkEq "post-release grant nextFh" (5 : UInt64) t7.nextFh
       , checkEq "post-release grant does not reuse released fh 1"
           (none : Option Handle) (t7.findHandle? 1)
       ] ++ handleChecks "post-release grant handle 4" h4 (t7.findHandle? 4)
  { name := "PRJ4", cases := cases }

-- PRJ5 ------------------------------------------------------------------------------------------

def prj5Group : CheckGroup :=
  let v1Data := bytesOf [10, 20, 30, 40, 50]
  let v2Data := bytesOf [1, 2, 3]
  let v1 : VirtualContent := { version := 1, data := v1Data }
  let v2 : VirtualContent := { version := 2, data := v2Data }
  let attr : NodeAttr :=
    { ino := 51, size := 5, mode := permOwnerRead + permGroupRead + permOtherRead,
      nlink := 1, uid := 1000, gid := 2000, mtime := 5001, mtimeNsec := 55 }
  let cred := mkCred 1500 3000 9005
  let node1 : Node :=
    { id := 51, kind := .virtual v1, attr := attr, openPolicy := .allow }
  let node2 : Node :=
    { id := 51, kind := .virtual v2, attr := attr, openPolicy := .allow }
  let t0 : HandleTable := {}
  let (t1, o1) := HandleTable.openNode t0 node1 cred
  let (t2, o2) := HandleTable.openNode t1 node2 cred
  let h1 : Handle := { fh := 1, nodeId := 51, payload := .virtual v1 }
  let h2 : Handle := { fh := 2, nodeId := 51, payload := .virtual v2 }
  let readCases : List CheckCase :=
    [ checkEq "v1 size" (5 : UInt64) v1.size
    , checkEq "v2 size" (3 : UInt64) v2.size
    , checkRead "v1 read (0,5)" v1 0 5 [10, 20, 30, 40, 50]
    , checkRead "v1 read (0,2)" v1 0 2 [10, 20]
    , checkRead "v1 read (1,2)" v1 1 2 [20, 30]
    , checkRead "v1 read (4,10)" v1 4 10 [50]
    , checkRead "v1 read (5,10) past EOF" v1 5 10 []
    , checkRead "v1 read (100,4) far past EOF" v1 100 4 []
    , checkRead "v1 read (0,0) zero length" v1 0 0 []
    , checkRead "v1 read (2,0) zero length" v1 2 0 []
    ]
  let cases : List CheckCase :=
    readCases
    ++ [ checkEq "first open outcome virtual" (OpenOutcome.virtual v1) o1
       , checkEq "first open nextFh" (2 : UInt64) t1.nextFh
       ] ++ handleChecks "first open handle" h1 (t1.findHandle? 1)
    ++ outcomeSnapshotChecks "first outcome snapshot" v1 5 5 [10, 20, 30, 40, 50] o1
    ++ storedSnapshotChecks "first stored snapshot" v1 5 5 [10, 20, 30, 40, 50]
        (t1.findHandle? 1)
    ++ [ checkEq "second open outcome virtual" (OpenOutcome.virtual v2) o2
       , checkEq "second open nextFh" (3 : UInt64) t2.nextFh
       ] ++ handleChecks "second open handle" h2 (t2.findHandle? 2)
    ++ outcomeSnapshotChecks "second outcome snapshot" v2 3 10 [1, 2, 3] o2
    ++ storedSnapshotChecks "second stored snapshot" v2 3 10 [1, 2, 3] (t2.findHandle? 2)
    ++ handleChecks "first handle snapshot after second open" h1 (t2.findHandle? 1)
    ++ storedSnapshotChecks "first stored snapshot after second open" v1 5 5
        [10, 20, 30, 40, 50] (t2.findHandle? 1)
  { name := "PRJ5", cases := cases }

-- PRJ6 ------------------------------------------------------------------------------------------

def prj6Group : CheckGroup :=
  let header : InHeader :=
    { len := 0, opcode := 0, unique := 61, nodeid := 61, uid := 1001, gid := 1002,
      pid := 1003, totalExtlen := 0, padding := 0 }
  let cred := Credential.ofHeader header
  let mkHeader (uid gid pid : UInt32) : InHeader :=
    { len := 0, opcode := 0, unique := 62, nodeid := 61, uid := uid, gid := gid, pid := pid,
      totalExtlen := 0, padding := 0 }
  let attrBase (mode : UInt32) : NodeAttr :=
    { ino := 61, size := 610, mode := mode, nlink := 1, uid := 2001, gid := 2002,
      mtime := 6001, mtimeNsec := 66 }
  let nodeOf (mode : UInt32) : Node :=
    { id := 61, kind := .backing 33, attr := attrBase mode, openPolicy := .mode }
  let table : HandleTable := {}
  let hGroupMatch := mkHeader 1001 2002 1003
  let hDiffGid := mkHeader 1001 1002 1003
  let hOwner := mkHeader 2001 3000 1003
  let cases : List CheckCase :=
    [ checkEq "ofHeader credential equals header identity" (mkCred 1001 1002 1003) cred
    , checkEq "credential uid binds header uid" header.uid cred.uid
    , checkEq "credential gid binds header gid" header.gid cred.gid
    , checkEq "credential pid binds header pid" header.pid cred.pid
    ]
    ++ checkPassthroughGrant "group-matched gid with group read grants" table
        (nodeOf permGroupRead) (Credential.ofHeader hGroupMatch) 33
    ++ checkDenied "different primary gid with group read denies" table
        (nodeOf permGroupRead) (Credential.ofHeader hDiffGid) .acces
    ++ checkPassthroughGrant "mode 0444 grants via group read bit" table
        (nodeOf (permOwnerRead + permGroupRead + permOtherRead))
        (Credential.ofHeader hGroupMatch) 33
    ++ checkDenied "mode 0100 owner execute denies group match" table
        (nodeOf permOwnerExec) (Credential.ofHeader hGroupMatch) .acces
    ++ checkPassthroughGrant "owner credential with owner read grants" table
        (nodeOf permOwnerRead) (Credential.ofHeader hOwner) 33
  { name := "PRJ6", cases := cases }

-- PRJ7 ------------------------------------------------------------------------------------------

def prj7Group : CheckGroup :=
  let baseAttr : NodeAttr :=
    { ino := 71, size := 710, mode := 0, nlink := 1, uid := 1000, gid := 2000,
      mtime := 7001, mtimeNsec := 77 }
  let cred := mkCred 1500 2000 9007
  let node0 : Node :=
    { id := 71, kind := .backing 5, attr := baseAttr, openPolicy := .mode }
  let t0 : HandleTable := {}
  let (t1, _) := HandleTable.openNode t0 node0 cred
  let node1 : Node := { node0 with attr := { baseAttr with mode := permGroupRead } }
  let (t2, _) := HandleTable.openNode t1 node1 cred
  let node2 : Node := { node1 with openPolicy := .deny .perm }
  let (t3, _) := HandleTable.openNode t2 node2 cred
  let node3 : Node := { node2 with attr := { baseAttr with mode := 0 }, openPolicy := .allow }
  let (t4, _) := HandleTable.openNode t3 node3 cred
  let node4Attr : NodeAttr := { baseAttr with uid := 3000, mode := permOwnerRead }
  let node4 : Node := { node0 with attr := node4Attr, openPolicy := .mode }
  let (t5, _) := HandleTable.openNode t4 node4 cred
  let h1 : Handle := { fh := 1, nodeId := 71, payload := .passthrough 5 }
  let h2 : Handle := { fh := 2, nodeId := 71, payload := .passthrough 5 }
  let cases : List CheckCase :=
    checkDenied "fresh mode 0000 denies" t0 node0 cred .acces
    ++ checkPassthroughGrant "updated group read grants" t1 node1 cred 5
    ++ checkDenied "updated deny policy refuses .perm" t2 node2 cred .perm
    ++ [ checkEq "deny keeps nextFh" (2 : UInt64) t3.nextFh
       ] ++ handleChecks "deny keeps handle 1" h1 (t3.findHandle? 1)
    ++ checkPassthroughGrant "updated allow policy grants" t3 node3 cred 5
    ++ [ checkEq "allow grant nextFh" (3 : UInt64) t4.nextFh
       ] ++ handleChecks "allow grant handle 2" h2 (t4.findHandle? 2)
    ++ handleChecks "allow grant keeps handle 1" h1 (t4.findHandle? 1)
    ++ checkDenied "updated owner and owner-read denies group-matched credential" t4 node4
        cred .acces
    ++ [ checkEq "final deny nextFh unchanged" (3 : UInt64) t5.nextFh
       , checkEq "final deny handles unchanged" t4.handles t5.handles
       ] ++ handleChecks "final deny keeps handle 1" h1 (t5.findHandle? 1)
    ++ handleChecks "final deny keeps handle 2" h2 (t5.findHandle? 2)
  { name := "PRJ7", cases := cases }

-- WM1P -----------------------------------------------------------------------------------------

def checkBytesEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected == observed then
    { label, passed := true, detail := "" }
  else
    { label, passed := false
      detail := s!"expected {repr expected.toList}, observed {repr observed.toList}" }

def writableDenialChecks (label : String) (node : Node) (cred : Credential)
    (errno : Errno) : List CheckCase :=
  let table : HandleTable := {}
  let casesFor (suffix : String) (truncate append : Bool) : List CheckCase :=
    let (table', outcome) := HandleTable.openNodeWritable table node cred truncate append
    [ checkEq s!"{label}{suffix} outcome" (OpenOutcome.denied errno) outcome
    , checkEq s!"{label}{suffix} table unchanged" table table'
    , checkEq s!"{label}{suffix} nextFh unchanged" table.nextFh table'.nextFh
    , checkEq s!"{label}{suffix} handles unchanged" table.handles table'.handles
    , checkEq s!"{label}{suffix} no handle at nextFh" (none : Option Handle)
        (table'.findHandle? table.nextFh)
    ]
  casesFor " (false,false)" false false
  ++ casesFor " (true,false)" true false
  ++ casesFor " (false,true)" false true

def writableGrantChecks (label : String) (node : Node) (cred : Credential)
    (truncate append : Bool) : List CheckCase :=
  let table : HandleTable := {}
  let (table', outcome) := HandleTable.openNodeWritable table node cred truncate append
  let content : VirtualContent :=
    match node.kind with
    | .virtual content => content
    | _ => { version := 0, data := ByteArray.mk #[] }
  let expectedContent := if truncate then content.truncated 0 else content
  let expectedHandle : Handle :=
    { fh := 1, nodeId := node.id, payload := .writableVirtual append }
  [ checkEq s!"{label} outcome" (OpenOutcome.writable expectedContent append) outcome
  , checkEq s!"{label} nextFh" (2 : UInt64) table'.nextFh
  , checkEq s!"{label} stored handle" (some expectedHandle) (table'.findHandle? 1)
  , checkEq s!"{label} handle count" 1 table'.handles.length
  ]

def writableGrantAllChecks (label : String) (node : Node) (cred : Credential) :
    List CheckCase :=
  writableGrantChecks (label ++ " (false,false)") node cred false false
  ++ writableGrantChecks (label ++ " (true,false)") node cred true false
  ++ writableGrantChecks (label ++ " (false,true)") node cred false true

def wm1ProjectionGroup : CheckGroup :=
  let content : VirtualContent := { version := 4, data := bytesOf [1, 2, 3] }
  let attrDefault : NodeAttr :=
    { ino := 1, size := 2, mode := 3, nlink := 4, uid := 5, gid := 6, mtime := 7,
      mtimeNsec := 8 }
  let attrExplicit : NodeAttr :=
    { attrDefault with atime := 9, atimeNsec := 10, ctime := 11, ctimeNsec := 12 }
  let nodeDefault : Node := { id := 1, kind := .virtual content, attr := attrDefault }
  let entryDefault : Fuse.Provider.Entry :=
    { path := ["p"], kind := .virtual content, attr := attrDefault }
  let targetDefault : Fuse.Provider.ResolvedTarget :=
    { kind := .virtual content, attr := attrDefault, openPolicy := .mode }
  let owner := mkCred 1000 2000 9001
  let group := mkCred 1500 2000 9002
  let other := mkCred 1500 3000 9003
  let attrOf (ino : UInt64) (mode : UInt32) : NodeAttr :=
    { ino := ino, size := 3, mode := mode, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let mkVirtualNode (id : UInt64) (mode : UInt32) (policy : OpenPolicy)
      (writable : Bool) : Node :=
    { id := id, kind := .virtual content, attr := attrOf id mode, openPolicy := policy,
      writable := writable }
  let dirNode : Node :=
    { id := 101, kind := .directory, attr := attrOf 101 0x1b6, openPolicy := .allow,
      writable := true }
  let backingNode : Node :=
    { id := 102, kind := .backing 8, attr := attrOf 102 0x1b6, openPolicy := .allow }
  let roVirtualNode : Node := mkVirtualNode 103 0x1b6 .allow false
  let ownerWriteNode : Node := mkVirtualNode 111 0x80 .mode true
  let groupWriteNode : Node := mkVirtualNode 112 0x10 .mode true
  let otherWriteNode : Node := mkVirtualNode 113 0x2 .mode true
  let ownerPrecedenceNode : Node := mkVirtualNode 114 0x10 .mode true
  let groupPrecedenceNode : Node := mkVirtualNode 115 0x2 .mode true
  let zeroNode : Node := mkVirtualNode 116 0x0 .mode true
  let denyNode : Node := mkVirtualNode 117 0x1b6 (.deny .perm) true
  let allowNode : Node := mkVirtualNode 118 0x0 .allow true
  let tc3 := content.truncated 3
  let tc8 := content.truncated 8
  let tc0 := content.truncated 0
  let tc5 := content.truncated 5
  let cases : List CheckCase :=
    [ checkEq "NodeAttr default atime" (0 : UInt64) attrDefault.atime
    , checkEq "NodeAttr default atimeNsec" (0 : UInt32) attrDefault.atimeNsec
    , checkEq "NodeAttr default ctime" (0 : UInt64) attrDefault.ctime
    , checkEq "NodeAttr default ctimeNsec" (0 : UInt32) attrDefault.ctimeNsec
    , checkEq "NodeAttr explicit atime" (9 : UInt64) attrExplicit.atime
    , checkEq "NodeAttr explicit atimeNsec" (10 : UInt32) attrExplicit.atimeNsec
    , checkEq "NodeAttr explicit ctime" (11 : UInt64) attrExplicit.ctime
    , checkEq "NodeAttr explicit ctimeNsec" (12 : UInt32) attrExplicit.ctimeNsec
    , checkEq "NodeAttr explicit preserves other fields" attrDefault.ino attrExplicit.ino
    , checkEq "Node writable default false" false nodeDefault.writable
    , checkEq "Entry writable default false" false entryDefault.writable
    , checkEq "ResolvedTarget writable default false" false targetDefault.writable
    , checkEq "truncated 3 version" (5 : UInt64) tc3.version
    , checkBytesEq "truncated 3 data" (bytesOf [1, 2, 3]) tc3.data
    , checkEq "truncated 3 size binds data length" (3 : UInt64) tc3.size
    , checkEq "truncated 8 version" (5 : UInt64) tc8.version
    , checkBytesEq "truncated 8 data" (bytesOf [1, 2, 3, 0, 0, 0, 0, 0]) tc8.data
    , checkEq "truncated 8 size binds data length" (8 : UInt64) tc8.size
    , checkEq "truncated 0 version" (5 : UInt64) tc0.version
    , checkBytesEq "truncated 0 data" (bytesOf []) tc0.data
    , checkEq "truncated 0 size binds data length" (0 : UInt64) tc0.size
    , checkEq "truncated 5 version" (5 : UInt64) tc5.version
    , checkBytesEq "truncated 5 data" (bytesOf [1, 2, 3, 0, 0]) tc5.data
    , checkEq "truncated 5 size binds data length" (5 : UInt64) tc5.size
    ]
    ++ writableDenialChecks "directory writable allow" dirNode owner .isdir
    ++ writableDenialChecks "backing allow" backingNode owner .rofs
    ++ writableDenialChecks "non-writable virtual allow" roVirtualNode owner .rofs
    ++ writableGrantAllChecks "owner write mode 0x80 owner" ownerWriteNode owner
    ++ writableDenialChecks "owner write mode 0x80 group" ownerWriteNode group .acces
    ++ writableDenialChecks "owner write mode 0x80 other" ownerWriteNode other .acces
    ++ writableDenialChecks "group write mode 0x10 owner" groupWriteNode owner .acces
    ++ writableGrantAllChecks "group write mode 0x10 group" groupWriteNode group
    ++ writableDenialChecks "group write mode 0x10 other" groupWriteNode other .acces
    ++ writableDenialChecks "other write mode 0x2 owner" otherWriteNode owner .acces
    ++ writableDenialChecks "other write mode 0x2 group" otherWriteNode group .acces
    ++ writableGrantAllChecks "other write mode 0x2 other" otherWriteNode other
    ++ writableDenialChecks "owner precedence mode 0x10 owner" ownerPrecedenceNode owner
        .acces
    ++ writableDenialChecks "group precedence mode 0x2 group" groupPrecedenceNode group
        .acces
    ++ writableDenialChecks "zero mode 0x0 owner" zeroNode owner .acces
    ++ writableDenialChecks "zero mode 0x0 group" zeroNode group .acces
    ++ writableDenialChecks "zero mode 0x0 other" zeroNode other .acces
    ++ writableDenialChecks "deny perm owner" denyNode owner .perm
    ++ writableDenialChecks "deny perm group" denyNode group .perm
    ++ writableDenialChecks "deny perm other" denyNode other .perm
    ++ writableGrantAllChecks "allow mode 0 owner" allowNode owner
    ++ writableGrantAllChecks "allow mode 0 group" allowNode group
    ++ writableGrantAllChecks "allow mode 0 other" allowNode other
  { name := "WM1P", cases := cases }

-- WM2P -----------------------------------------------------------------------------------------

def okContentChecks (label : String) (expected : VirtualContent)
    (result : Except Errno VirtualContent) : List CheckCase :=
  match result with
  | .ok content =>
    [ checkEq s!"{label} version" expected.version content.version
    , checkEq s!"{label} size binds data length" (UInt64.ofNat content.data.size) content.size
    , checkBytesEq s!"{label} data" expected.data content.data
    ]
  | .error errno =>
    [ failCase s!"{label} result"
        s!"expected ok {repr expected}, observed error {repr errno}" ]

def errorContentChecks (label : String) (expected : Errno)
    (result : Except Errno VirtualContent) : List CheckCase :=
  match result with
  | .error errno => [ checkEq s!"{label} error" expected errno ]
  | .ok content =>
    [ failCase s!"{label} result"
        s!"expected error {repr expected}, observed ok {repr content}" ]

def wm2ProjectionGroup : CheckGroup :=
  let content : VirtualContent := { version := 1, data := bytesOf [10, 20, 30, 40, 50] }
  let empty : ByteArray := bytesOf []
  let b99100 := bytesOf [99, 100]
  let b5566 := bytesOf [55, 66]
  let b78 := bytesOf [7, 8]
  let b1 := bytesOf [1]
  let b6 := bytesOf [6]
  let b9999 := bytesOf [9, 9, 9, 9]
  let maxOffset : UInt64 := 18446744073709551615
  let cases : List CheckCase :=
    okContentChecks "written 1 [99,100]"
        { version := 2, data := bytesOf [10, 99, 100, 40, 50] }
        (content.written 1 b99100)
    ++ okContentChecks "written 7 [55,66]"
        { version := 2, data := bytesOf [10, 20, 30, 40, 50, 0, 0, 55, 66] }
        (content.written 7 b5566)
    ++ okContentChecks "written 5 [6]"
        { version := 2, data := bytesOf [10, 20, 30, 40, 50, 6] }
        (content.written 5 b6)
    ++ okContentChecks "written 4 [9,9,9,9]"
        { version := 2, data := bytesOf [10, 20, 30, 40, 9, 9, 9, 9] }
        (content.written 4 b9999)
    ++ okContentChecks "written 0 []" content (content.written 0 empty)
    ++ okContentChecks "written 3 []" content (content.written 3 empty)
    ++ errorContentChecks "written overflow" .fbig (content.written maxOffset b1)
    ++ okContentChecks "appended []" content (content.appended empty)
    ++ okContentChecks "appended [7,8]"
        { version := 2, data := bytesOf [10, 20, 30, 40, 50, 7, 8] }
        (content.appended b78)
  { name := "WM2P", cases := cases }

-- PRJ8 ------------------------------------------------------------------------------------------

def prj8Group : CheckGroup :=
  let target : ByteArray := "downstream".toUTF8
  let content : VirtualContent := { version := 1, data := ByteArray.mk #[] }
  let attr : NodeAttr :=
    { ino := 81, size := 0, mode := 0o600, nlink := 1, uid := 1000, gid := 2000,
      mtime := 1, mtimeNsec := 0 }
  let cred := mkCred 1000 2000 9008
  let table : HandleTable := {}
  let symlinkNode (policy : OpenPolicy) (writable : Bool) : Node :=
    { id := 81, kind := .virtual content, attr := attr, openPolicy := policy,
      writable := writable, symlinkTarget := some target }
  let symlinkNodeMode0 (policy : OpenPolicy) (writable : Bool) : Node :=
    { id := 81, kind := .virtual content, attr := { attr with mode := 0 },
      openPolicy := policy, writable := writable, symlinkTarget := some target }
  let plainNode (policy : OpenPolicy) (writable : Bool) : Node :=
    { id := 82, kind := .virtual content, attr := attr, openPolicy := policy,
      writable := writable }
  let checkReadLoop (label : String) (node : Node) : List CheckCase :=
    let (table', outcome) := HandleTable.openNode table node cred
    [ checkEq s!"{label} read open outcome" (OpenOutcome.denied .loop) outcome
    , checkEq s!"{label} read open table unchanged" table table'
    , checkEq s!"{label} read open nextFh unchanged" table.nextFh table'.nextFh
    , checkEq s!"{label} read open handles unchanged" table.handles table'.handles
    , checkEq s!"{label} read open no handle at nextFh" (none : Option Handle)
        (table'.findHandle? table.nextFh)
    ]
  let checkWriteLoop (label : String) (node : Node) (truncate append : Bool) :
      List CheckCase :=
    let (table', outcome) := HandleTable.openNodeWritable table node cred truncate append
    [ checkEq s!"{label} write open outcome" (OpenOutcome.denied .loop) outcome
    , checkEq s!"{label} write open table unchanged" table table'
    , checkEq s!"{label} write open nextFh unchanged" table.nextFh table'.nextFh
    , checkEq s!"{label} write open handles unchanged" table.handles table'.handles
    , checkEq s!"{label} write open no handle at nextFh" (none : Option Handle)
        (table'.findHandle? table.nextFh)
    ]
  let checkPlainReadGrant (label : String) (node : Node) : List CheckCase :=
    let (table', outcome) := HandleTable.openNode table node cred
    [ checkEq s!"{label} outcome binds virtual content" (OpenOutcome.virtual content) outcome
    , checkEq s!"{label} nextFh incremented" (table.nextFh + 1) table'.nextFh
    , checkEq s!"{label} stored handle"
        (some { fh := table.nextFh, nodeId := node.id, payload := .virtual content } :
          Option Handle)
        (table'.findHandle? table.nextFh)
    ]
  let checkPlainWriteGrant (label : String) (node : Node) : List CheckCase :=
    let (table', outcome) := HandleTable.openNodeWritable table node cred false false
    [ checkEq s!"{label} outcome binds writable append false"
        (OpenOutcome.writable content false) outcome
    , checkEq s!"{label} nextFh incremented" (table.nextFh + 1) table'.nextFh
    , checkEq s!"{label} stored handle"
        (some { fh := table.nextFh, nodeId := node.id, payload := .writableVirtual false } :
          Option Handle)
        (table'.findHandle? table.nextFh)
    ]
  let plainRead := plainNode .allow false
  let plainReadMode := plainNode .mode false
  let plainWriteAllow := plainNode .allow true
  let plainWriteMode := plainNode .mode true
  let defaultNode : Node := { id := 84, kind := .virtual content, attr := attr }
  let dirNode : Node := { id := 83, kind := .directory, attr := attr, openPolicy := .allow }
  let (dirTable, dirOutcome) := HandleTable.openNode table dirNode cred
  let checkSomeTarget (label : String) (expected : ByteArray)
      (observed : Option ByteArray) : List CheckCase :=
    match observed with
    | some bytes => [ checkBytesEq s!"{label} target bytes" expected bytes ]
    | none => [ failCase label "expected target bytes, observed none" ]
  let checkNoneTarget (label : String) (observed : Option ByteArray) : List CheckCase :=
    match observed with
    | none => [ checkBool label true ]
    | some bytes =>
      [ failCase label s!"expected none, observed bytes {repr bytes.toList}" ]
  let cases : List CheckCase :=
    checkSomeTarget "symlink node carries target bytes" target
        (symlinkNode .allow false).symlinkTarget
    ++ checkNoneTarget "plain node defaults symlinkTarget none" plainRead.symlinkTarget
    ++ checkNoneTarget "node without symlinkTarget defaults none"
        defaultNode.symlinkTarget
    ++ [ checkEq "node default writable false" false defaultNode.writable ]
    ++ checkReadLoop "symlink .allow non-writable" (symlinkNode .allow false)
    ++ checkReadLoop "symlink .mode non-writable" (symlinkNode .mode false)
    ++ checkReadLoop "symlink .allow writable" (symlinkNode .allow true)
    ++ checkReadLoop "symlink .mode writable" (symlinkNode .mode true)
    ++ checkReadLoop "symlink .mode zero-mode non-writable"
        (symlinkNodeMode0 .mode false)
    ++ checkWriteLoop "symlink .allow non-writable" (symlinkNode .allow false) false false
    ++ checkWriteLoop "symlink .mode non-writable" (symlinkNode .mode false) false false
    ++ checkWriteLoop "symlink .mode zero-mode non-writable"
        (symlinkNodeMode0 .mode false) false false
    ++ checkWriteLoop "symlink .allow writable truncate" (symlinkNode .allow true) true false
    ++ checkWriteLoop "symlink .mode writable append" (symlinkNode .mode true) false true
    ++ checkWriteLoop "symlink .mode zero-mode writable"
        (symlinkNodeMode0 .mode true) false false
    ++ checkWriteLoop "symlink .allow writable truncate append"
        (symlinkNode .allow true) true true
    ++ checkPlainReadGrant "plain .allow read open" plainRead
    ++ checkPlainReadGrant "plain .mode read open" plainReadMode
    ++ checkPlainWriteGrant "plain .allow write open" plainWriteAllow
    ++ checkPlainWriteGrant "plain .mode write open" plainWriteMode
    ++ [ checkEq "plain directory .allow still denies isdir" (OpenOutcome.denied .isdir)
           dirOutcome
       , checkEq "plain directory denial leaves table unchanged" table dirTable
       ]
  { name := "PRJ8", cases := cases }

def main : IO Unit := do
  let groups :=
    [ prj1Group, prj2Group, prj3Group, prj4Group, prj5Group, prj6Group, prj7Group,
      prj8Group, wm1ProjectionGroup, wm2ProjectionGroup ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseProjectionCheck

def main : IO Unit := FuseProjectionCheck.main
