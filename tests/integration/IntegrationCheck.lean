import Std
import LeanIn
import LeanIn.Runtime.Io
import Fuse
import LeanInFuse
import LeanInFuseDevice

/-!
# `leanin-fuse-integration-check`

Deterministic combined integration contract executable covering groups IN1 through IN4:

- IN1: combined `Fuse.Provider`/`Fuse.Mem`/`Fuse.Projection` snapshot-pinned reads, live
  writable writes, explicit refresh, retired node ids, and writable propagation;
- IN2: combined `Fuse.Wire`/`Fuse.Op`/`Fuse.Session` write protocol requests/replies and
  notification framing with the trailing NUL payload;
- IN3: combined async `LeanInFuseDevice.Pump` handler, dynamic emission hook/sink, and
  ordered-writer ENOENT notification-write suppression;
- IN4: combined `LeanInFuseDevice.Passthrough` read/writable backing opens, write-intent
  refusals, EPERM mapping and rollback, userspace virtual writes, and errno mapping.

Every scenario drives only public APIs and deterministic in-memory values or scripted sources.
No clock, sleep, timeout, network, real `/dev/fuse`, mount, or backing file is used. Each failing
case prints `FAIL IN<n>/<case>: <detail>`, each group prints `ok   IN<n> (<count> cases)` or a
`FAIL` line, and the process exits 0 only when every case passes.
-/

namespace IntegrationCheck

open LeanInFuseDevice

structure CheckCase where
  label : String
  passed : Bool
  detail : String

structure CheckGroup where
  name : String
  cases : List CheckCase

private def okCase (label : String) : CheckCase :=
  { label, passed := true, detail := "" }

private def failCase (label : String) (detail : String) : CheckCase :=
  { label, passed := false, detail }

private def checkEq [BEq α] [Repr α] (label : String) (expected observed : α) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {repr expected}, observed {repr observed}"

private def checkCond (label : String) (condition : Bool) (detail : String) : CheckCase :=
  if condition then okCase label else failCase label detail

private def runGroups (groups : List CheckGroup) : IO Bool := do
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
    if count == 0 then
      IO.println s!"FAIL {group.name} (no cases ran)"
    else if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all integration checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} integration checks failed"
    pure false

private instance [BEq α] [BEq β] : BEq (Except α β) where
  beq a b :=
    match a, b with
    | .ok x, .ok y => x == y
    | .error x, .error y => x == y
    | _, _ => false

private instance [Repr α] [Repr β] : Repr (Except α β) where
  reprPrec value _ :=
    match value with
    | .ok a => s!"Except.ok {repr a}"
    | .error b => s!"Except.error {repr b}"

private structure Obs2 (α β : Type) where
  first : α
  second : β
  deriving Repr

private instance [BEq α] [BEq β] : BEq (Obs2 α β) where
  beq x y := x.first == y.first && x.second == y.second

private structure Obs3 (α β γ : Type) where
  first : α
  second : β
  third : γ
  deriving Repr

private instance [BEq α] [BEq β] [BEq γ] : BEq (Obs3 α β γ) where
  beq x y := x.first == y.first && x.second == y.second && x.third == y.third

private structure Obs4 (α β γ δ : Type) where
  first : α
  second : β
  third : γ
  fourth : δ
  deriving Repr

private instance [BEq α] [BEq β] [BEq γ] [BEq δ] : BEq (Obs4 α β γ δ) where
  beq x y :=
    x.first == y.first && x.second == y.second && x.third == y.third &&
      x.fourth == y.fourth

private def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

private def bytesData (b : ByteArray) : List Nat :=
  b.data.toList.map (fun x => x.toNat)

private instance : Repr ByteArray where
  reprPrec b _ := s!"ByteArray {repr (bytesData b)}"

private def describeBytes (b : ByteArray) : String :=
  s!"{repr (bytesData b)}"

private def nth? {α : Type} (xs : List α) (n : Nat) : Option α :=
  (xs.drop n).head?

-- Shared request construction -----------------------------------------------------------------

private def mkRequest (unique nodeid : UInt64) (uid gid : UInt32)
    (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := nodeid
        uid := uid
        gid := gid
        pid := 4321
        totalExtlen := 0
        padding := 0 }
    body := body }

-- IN1: Provider/Mem/Projection combined snapshot reads and live writes ------------------------

private def in1Scope : Fuse.Provider.UserScope := { uid := 1000, gid := 2000 }

private def in1Entry (path : List String) (kind : Fuse.Projection.NodeKind)
    (ino size : UInt64) (mode : UInt32) (writable : Bool) : Fuse.Provider.Entry :=
  { path := path
    kind := kind
    attr :=
      { ino := ino
        size := size
        mode := mode
        nlink := 1
        uid := 1000
        gid := 2000
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := .mode
    writable := writable }

private def in1NoteData : ByteArray := bytesOf [1, 2, 3]
private def in1WrittenData : ByteArray := bytesOf [7, 7, 7]
private def in1PlainData : ByteArray := bytesOf [9, 9]

private def in1Req (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  mkRequest unique nodeid 1000 2000 body

private def in1BaseState : Fuse.Mem.State :=
  let s := Fuse.Mem.empty
  let s := Fuse.Mem.putBaseEntry s
    (in1Entry ["dir"] .directory 10 0 0x1ed true)
  let s := Fuse.Mem.putBaseEntry s
    (in1Entry ["dir", "note"] (.virtual { version := 1, data := in1NoteData }) 11 3 0x1b6 true)
  let s := Fuse.Mem.putBaseEntry s
    (in1Entry ["dir", "plain"] (.virtual { version := 1, data := in1PlainData }) 12 2 0x1a4
      false)
  let s := Fuse.Mem.markCached s in1Scope ["dir", "note"] 1
  let s := Fuse.Mem.markCached s in1Scope ["dir", "plain"] 1
  s

private def in1Installed : Fuse.Mem.State :=
  let snap := Fuse.Provider.Snapshot.ofState in1BaseState.provider in1Scope 1
  Fuse.Mem.installSnapshot in1BaseState snap

private def in1LookupResult (st : Fuse.Mem.State) (parent : UInt64) (name : String) :
    Fuse.Mem.State × Except Fuse.Errno UInt64 :=
  let (st', res) :=
    Fuse.Mem.handleRequest st (in1Req 1 parent (.lookup name.toUTF8))
  match res with
  | .ok (.entry e) => (st', .ok e.nodeid)
  | .error e => (st', .error e)
  | _ => (st', .error .inval)

private def in1Lookup (st : Fuse.Mem.State) (parent : UInt64) (name : String) :
    Fuse.Mem.State × UInt64 :=
  let (st', res) := in1LookupResult st parent name
  (st', match res with | .ok id => id | .error _ => 0)

private def in1OpenResult (st : Fuse.Mem.State) (nodeid : UInt64) (flags : UInt32) :
    Fuse.Mem.State × Except Fuse.Errno Fuse.OpenOut :=
  let (st', res) := Fuse.Mem.handleRequest st
    (in1Req 2 nodeid (.open { flags := flags, openFlags := 0 }))
  match res with
  | .ok (.open out) => (st', .ok out)
  | .error e => (st', .error e)
  | _ => (st', .error .inval)

private def in1ReadResult (st : Fuse.Mem.State) (fh : UInt64) (size : UInt32) :
    Fuse.Mem.State × Except Fuse.Errno ByteArray :=
  let (st', res) := Fuse.Mem.handleRequest st
    (in1Req 3 0 (.read { fh := fh, offset := 0, size := size, readFlags := 0,
                         lockOwner := 0, flags := 0, padding := 0 }))
  match res with
  | .ok (.data data) => (st', .ok data)
  | .error e => (st', .error e)
  | _ => (st', .error .inval)

private def in1ReadData (st : Fuse.Mem.State) (fh : UInt64) (size : UInt32) : ByteArray :=
  match (in1ReadResult st fh size).2 with
  | .ok data => data
  | .error _ => ByteArray.empty

private def in1WriteResult (st : Fuse.Mem.State) (fh : UInt64) (offset : UInt64)
    (data : ByteArray) : Fuse.Mem.State × Except Fuse.Errno Fuse.Reply :=
  let writeIn : Fuse.WriteIn :=
    { fh := fh
      offset := offset
      size := UInt32.ofNat data.size
      writeFlags := 0
      lockOwner := 0
      flags := 0
      padding := 0 }
  Fuse.Mem.handleRequest st (in1Req 4 0 (.write writeIn data))

private def in1ProviderContent? (e : Option Fuse.Provider.Entry) : Option ByteArray :=
  match e with
  | some { kind := .virtual content, .. } => some content.data
  | _ => none

private def in1SnapshotContent? (snap : Fuse.Provider.Snapshot) (path : List String) :
    Option ByteArray :=
  match (Fuse.Provider.Snapshot.resolve snap path).1 with
  | .found target _ =>
    match target.kind with
    | .virtual content => some content.data
    | _ => none
  | _ => none

private def in1SnapshotWritable (snap : Fuse.Provider.Snapshot) (path : List String) : Bool :=
  match (Fuse.Provider.Snapshot.resolve snap path).1 with
  | .found target _ => target.writable
  | _ => false

private structure IN1Flow where
  state : Fuse.Mem.State
  dirId : UInt64
  noteId : UInt64
  plainId : UInt64
  fhRead : UInt64
  fhWrite : UInt64
  readAfter : ByteArray
  writeReply : Except Fuse.Errno Fuse.Reply

private def in1Flow : IN1Flow :=
  let st0 := in1Installed
  let (s1, dirId) := in1Lookup st0 1 "dir"
  let (s2, noteId) := in1Lookup s1 dirId "note"
  let (s3, plainId) := in1Lookup s2 dirId "plain"
  let (s4, openRead) := in1OpenResult s3 noteId 0
  let fhRead := match openRead with | .ok o => o.fh | .error _ => 0
  let (s5, openWrite) := in1OpenResult s4 noteId Fuse.oRDWR
  let fhWrite := match openWrite with | .ok o => o.fh | .error _ => 0
  let (s6, writeReply) := in1WriteResult s5 fhWrite 0 in1WrittenData
  let readAfter := in1ReadData s6 fhRead 8
  { state := s6
    dirId := dirId
    noteId := noteId
    plainId := plainId
    fhRead := fhRead
    fhWrite := fhWrite
    readAfter := readAfter
    writeReply := writeReply }

private def in1Refreshed (flow : IN1Flow) :
    Fuse.Mem.State × Fuse.Provider.RefreshReport :=
  Fuse.Mem.refreshSnapshot flow.state in1Scope flow.state.provider

private def in1Group : CheckGroup :=
  let flow := in1Flow
  let snap1 := (Fuse.Mem.snapshotFor? in1Installed in1Scope).getD
    (Fuse.Provider.Snapshot.ofState in1Installed.provider in1Scope 0)
  let liveContent :=
    (in1ProviderContent?
      (Fuse.Provider.findEntry? flow.state.provider ["dir", "note"])).getD ByteArray.empty
  let snapContent := (in1SnapshotContent? snap1 ["dir", "note"]).getD ByteArray.empty

  -- IN1/read-handle-pins-pre-write-content
  let c1 := checkEq "read-handle-pins-pre-write-content" in1NoteData flow.readAfter

  -- IN1/live-write-mutates-provider-not-snapshot
  let c2 := checkEq "live-write-mutates-provider-not-snapshot"
    (Obs3.mk in1WrittenData in1NoteData (1 : UInt64))
    (Obs3.mk liveContent snapContent snap1.generation)

  -- IN1/refresh-report-changed-path-and-generation
  let (state2, report2) := in1Refreshed flow
  let c3 := checkEq "refresh-report-changed-path-and-generation"
    (Obs3.mk ([["dir", "note"]] : List (List String))
      ([["dir", "note"]] : List (List String)) (2 : UInt64))
    (Obs3.mk report2.changed report2.invalidatedCache report2.generation)

  -- IN1/retired-id-and-fresh-id-after-write
  let oldRetired := Fuse.Mem.isRetiredNodeId state2 flow.noteId
  let oldBound? := Fuse.Mem.nodeId? state2 ["dir", "note"]
  let (state2Fresh, fresh?) := in1LookupResult state2 flow.dirId "note"
  let freshId := match fresh? with | .ok id => id | .error _ => 0
  let freshOk :=
    (match fresh? with | .ok id => id != flow.noteId | .error _ => false) &&
      !Fuse.Mem.isRetiredNodeId state2Fresh freshId &&
      Fuse.Mem.nodeId? state2Fresh ["dir", "note"] == some freshId
  let c4 := checkEq "retired-id-and-fresh-id-after-write"
    (Obs3.mk true (none : Option UInt64) true)
    (Obs3.mk oldRetired oldBound? freshOk)

  -- IN1/unchanged-sibling-pinned-id-and-cache
  let snap2 := (Fuse.Mem.snapshotFor? state2 in1Scope).getD snap1
  let plainId? := Fuse.Mem.nodeId? state2 ["dir", "plain"]
  let plainRetired := Fuse.Mem.isRetiredNodeId state2 flow.plainId
  let plainCache := Fuse.Provider.Snapshot.cacheEntry? snap2 ["dir", "plain"]
  let plainCacheExpected : Option Fuse.Provider.CacheEntry :=
    some { scope := in1Scope, path := ["dir", "plain"], version := 1 }
  let c5 := checkEq "unchanged-sibling-pinned-id-and-cache"
    (Obs3.mk (some flow.plainId) false plainCacheExpected)
    (Obs3.mk plainId? plainRetired plainCache)

  -- IN1/unlink-refresh-removed-noent
  let (stateUnlinked, _unlinkReply) :=
    Fuse.Mem.handleRequest flow.state
      (in1Req 5 flow.dirId (.unlink "note".toUTF8))
  let (stateAfterUnlink, reportUnlink) :=
    Fuse.Mem.refreshSnapshot stateUnlinked in1Scope stateUnlinked.provider
  let oldNoteRetiredAfterUnlink := Fuse.Mem.isRetiredNodeId stateAfterUnlink flow.noteId
  let (_, lookupAfterUnlink) := in1LookupResult stateAfterUnlink flow.dirId "note"
  let c6 := checkEq "unlink-refresh-removed-noent"
    (Obs3.mk ([["dir", "note"]] : List (List String)) true
      (Except.error Fuse.Errno.noent : Except Fuse.Errno UInt64))
    (Obs3.mk reportUnlink.removed oldNoteRetiredAfterUnlink lookupAfterUnlink)

  -- IN1/resolve-propagates-writable
  let c7 := checkEq "resolve-propagates-writable"
    (Obs2.mk true false)
    (Obs2.mk (in1SnapshotWritable snap1 ["dir", "note"])
      (in1SnapshotWritable snap1 ["dir", "plain"]))

  -- IN1/synthetic-metadata-not-writable
  let metaState0 :=
    let s := Fuse.Mem.empty
    let s := Fuse.Mem.putBaseEntry s
      (in1Entry ["dir"] .directory 10 0 0x1ed true)
    Fuse.Mem.putMetadata s in1Scope ["dir"] { version := 1, entries := [("k", "v")] }
  let metaSnap := Fuse.Provider.Snapshot.ofState metaState0.provider in1Scope 1
  let metaTarget := (Fuse.Provider.Snapshot.resolve metaSnap ["dir", ".metadata.json"]).1
  let (metaWritable, metaData) :=
    match metaTarget with
    | .found target _ =>
      match target.kind with
      | .virtual content => (target.writable, content.data)
      | _ => (target.writable, ByteArray.empty)
    | _ => (true, ByteArray.empty)
  let c8 := checkEq "synthetic-metadata-not-writable"
    (Obs2.mk false
      (Fuse.Provider.Metadata.renderJson { version := 1, entries := [("k", "v")] }))
    (Obs2.mk metaWritable metaData)

  -- IN1/refused-write-state-unchanged
  let stateForRefusal :=
    let st0 := in1Installed
    let (s1, dirId) := in1Lookup st0 1 "dir"
    let (s2, _) := in1Lookup s1 dirId "plain"
    s2
  let (refusalState, refusalReply) := in1OpenResult stateForRefusal
    ((Fuse.Mem.nodeId? stateForRefusal ["dir", "plain"]).getD 0) Fuse.oRDWR
  let c9 := checkEq "refused-write-state-unchanged"
    (Obs2.mk true (Except.error Fuse.Errno.rofs : Except Fuse.Errno Fuse.OpenOut))
    (Obs2.mk (refusalState == stateForRefusal) refusalReply)

  -- IN1/retired-ids-not-reused
  let fresh1 := match fresh? with | .ok id => id | .error _ => 0
  let changedEntry? :=
    match Fuse.Provider.findEntry? state2Fresh.provider ["dir", "note"] with
    | some e =>
      some { e with
        kind := .virtual { version := 3, data := bytesOf [8] }
        attr := { e.attr with size := 1, mtime := 2, ctime := 2 } }
    | none => none
  let (state3, _report3) :=
    match changedEntry? with
    | some e =>
      let provider' := Fuse.Provider.updateEntry state2Fresh.provider e
      Fuse.Mem.refreshSnapshot { state2Fresh with provider := provider' } in1Scope provider'
    | none => (state2Fresh, { generation := 2 })
  let (state3Fresh, fresh2?) := in1LookupResult state3 flow.dirId "note"
  let fresh2 := match fresh2? with | .ok id => id | .error _ => 0
  let neverReused :=
    fresh2 != fresh1 && fresh2 != flow.noteId &&
      !Fuse.Mem.isRetiredNodeId state3Fresh fresh2 &&
      Fuse.Mem.nodeId? state3Fresh ["dir", "note"] == some fresh2
  let oldRetiredStill :=
    Fuse.Mem.isRetiredNodeId state3Fresh flow.noteId &&
      Fuse.Mem.isRetiredNodeId state3Fresh fresh1
  let c10 := checkEq "retired-ids-not-reused"
    (Obs2.mk true true)
    (Obs2.mk neverReused oldRetiredStill)

  { name := "IN1"
    cases := [c1, c2, c3, c4, c5, c6, c7, c8, c9, c10] }

-- IN2: Wire/Op/Session combined write protocol and notifications ------------------------------

private def in2WriteIn : Fuse.WriteIn :=
  { fh := 0x0102030405060708
    offset := 0x1112131415161718
    size := 5
    writeFlags := 0x31323334
    lockOwner := 0x4142434445464748
    flags := 0x51525354
    padding := 0x61626364 }

private def in2WriteData : ByteArray := bytesOf [0x10, 0x20, 0x30, 0x40, 0x55]

private def in2WriteOut : Fuse.WriteOut := { size := 0x11223344, padding := 0x55667788 }

private def in2SetattrIn : Fuse.SetattrIn :=
  { valid := 0x11223344
    padding := 0x55667788
    fh := 0x0102030405060708
    size := 0x1112131415161718
    lockOwner := 0x2122232425262728
    atime := 0x3132333435363738
    mtime := 0x4142434445464748
    ctime := 0x5152535455565758
    atimensec := 0x61626364
    mtimensec := 0x71727374
    ctimensec := 0x81828384
    mode := 0x91929394
    unused4 := 0xa1a2a3a4
    uid := 0xb1b2b3b4
    gid := 0xc1c2c3c4
    unused5 := 0xd1d2d3d4 }

private def in2CreateIn : Fuse.CreateIn :=
  { flags := 0x11223344, mode := 0x55667788, umask := 0x99aabbcc, openFlags := 0xddeeff00 }

private def in2MkdirIn : Fuse.MkdirIn := { mode := 0x11223344, umask := 0x55667788 }

private def in2RenameIn : Fuse.RenameIn := { newdir := 0x0102030405060708 }

private def in2Rename2In : Fuse.Rename2In :=
  { newdir := 0x0102030405060708, flags := 0x11223344, padding := 0x55667788 }

private def in2FlushIn : Fuse.FlushIn :=
  { fh := 0x0102030405060708
    unused := 0x11223344
    padding := 0x55667788
    lockOwner := 0x2122232425262728 }

private def in2FsyncIn : Fuse.FsyncIn :=
  { fh := 0x0102030405060708, fsyncFlags := 0x11223344, padding := 0x55667788 }

private def in2Req (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  mkRequest unique nodeid 1000 2000 body

private def in2Initialized (minor : UInt32) : Fuse.Session.State :=
  let frame := Fuse.encodeRequest
    (in2Req 1 0
      (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))
  (Fuse.Session.onMessage (Fuse.Session.init {}) frame).state

private def in2WriteBody : Fuse.RequestBody :=
  .write { in2WriteIn with size := UInt32.ofNat in2WriteData.size } in2WriteData

private def in2AllBodies : List Fuse.RequestBody :=
  [ in2WriteBody
  , .setattr in2SetattrIn
  , .create in2CreateIn "hello".toUTF8
  , .mkdir in2MkdirIn "dir".toUTF8
  , .unlink "a".toUTF8
  , .rmdir "a".toUTF8
  , .rename in2RenameIn "old".toUTF8 "new".toUTF8
  , .rename2 in2Rename2In "old".toUTF8 "new".toUTF8
  , .flush in2FlushIn
  , .fsync in2FsyncIn ]

private def in2RoundtripBody (body : Fuse.RequestBody) : Fuse.RequestBody :=
  let frame := Fuse.encodeRequest (in2Req 1 42 body)
  match Fuse.decodeRequest frame with
  | .ok decoded => decoded.body
  | .error _ => .unknown 0

private structure In2EntryNotifObs where
  header : Option Fuse.OutHeader
  entryOut : Option Fuse.InvalEntryOut
  name : ByteArray
  terminator : ByteArray
  decoded : Except Fuse.DecodeError Fuse.Invalidation
  deriving Repr

private instance : BEq In2EntryNotifObs where
  beq x y :=
    x.header == y.header && x.entryOut == y.entryOut && x.name == y.name &&
      x.terminator == y.terminator && x.decoded == y.decoded

private structure In2InodeNotifObs where
  header : Option Fuse.OutHeader
  payload : Option Fuse.InvalInodeOut
  decoded : Except Fuse.DecodeError Fuse.Invalidation
  deriving Repr

private instance : BEq In2InodeNotifObs where
  beq x y := x.header == y.header && x.payload == y.payload && x.decoded == y.decoded

private def in2Group : CheckGroup :=
  let st0 := in2Initialized 34
  let writeReq := in2Req 100 42 in2WriteBody
  let writeFrame := Fuse.encodeRequest writeReq
  let decodedWrite :=
    match Fuse.decodeRequest writeFrame with
    | .ok r => r
    | .error _ => in2Req 0 0 (.unknown 0)

  -- IN2/write-request-roundtrip-fields-and-bytes
  let c1 := checkEq "write-request-roundtrip-fields-and-bytes"
    in2WriteBody decodedWrite.body

  -- IN2/session-dispatch-write-pending
  let stepDispatch := Fuse.Session.onMessage st0 writeFrame
  let c2 := checkEq "session-dispatch-write-pending"
    (Obs2.mk ([Fuse.Session.Action.dispatch decodedWrite] : List Fuse.Session.Action)
      ([100] : List UInt64))
    (Obs2.mk stepDispatch.actions (Fuse.Session.pendingUniques stepDispatch.state))

  -- IN2/duplicate-unique-write-inval
  let stepDup := Fuse.Session.onMessage stepDispatch.state writeFrame
  let c3 := checkEq "duplicate-unique-write-inval"
    (Obs2.mk ([Fuse.Session.Action.reply 100 (.error Fuse.Errno.inval)] :
        List Fuse.Session.Action) ([100] : List UInt64))
    (Obs2.mk stepDup.actions (Fuse.Session.pendingUniques stepDup.state))

  -- IN2/write-reply-frame
  let replyResult : Except Fuse.Errno Fuse.Reply := .ok (.write in2WriteOut)
  let stepReply := Fuse.Session.onReply stepDispatch.state 100 replyResult
  let replyFrame := Fuse.encodeReply 100 replyResult
  let replyHeader := match Fuse.decodeOutHeader replyFrame with
    | .ok header => Except.ok header
    | .error err => Except.error err
  let replyPayload := replyFrame.extract Fuse.outHeaderSize replyFrame.size
  let writeOutDecoded := Fuse.decodeWriteOut replyPayload
  let expectedHeader : Fuse.OutHeader :=
    { len := UInt32.ofNat (Fuse.outHeaderSize + Fuse.writeOutSize)
      error := 0
      unique := 100 }
  let c4 := checkEq "write-reply-frame"
    (Obs4.mk ([Fuse.Session.Action.reply 100 replyResult] : List Fuse.Session.Action)
      ([] : List UInt64)
      (Except.ok expectedHeader : Except Fuse.DecodeError Fuse.OutHeader)
      (Except.ok in2WriteOut : Except Fuse.DecodeError Fuse.WriteOut))
    (Obs4.mk stepReply.actions (Fuse.Session.pendingUniques stepReply.state)
      replyHeader writeOutDecoded)

  -- IN2/write-bodies-roundtrip
  let c5 := checkEq "write-bodies-roundtrip"
    in2AllBodies (in2AllBodies.map in2RoundtripBody)

  -- IN2/entry-notification-trailing-nul
  let entryInv : Fuse.Invalidation := .entry 42 "note".toUTF8
  let entryFrame :=
    match Fuse.encodeNotification entryInv with
    | .ok bytes => bytes
    | .error _ => ByteArray.empty
  let entryHeader? := match Fuse.decodeOutHeader entryFrame with
    | .ok h => some h
    | .error _ => none
  let entryOut? := match Fuse.decodeInvalEntryOut entryFrame Fuse.outHeaderSize with
    | .ok out => some out
    | .error _ => none
  let nameStart := Fuse.outHeaderSize + Fuse.invalEntryOutSize
  let entryName := entryFrame.extract nameStart (nameStart + 4)
  let entryTerm := entryFrame.extract (nameStart + 4) entryFrame.size
  let entryDecoded := Fuse.decodeNotification entryFrame
  let expectedEntryHeader : Fuse.OutHeader :=
    { len := UInt32.ofNat (Fuse.outHeaderSize + Fuse.invalEntryOutSize + 4 + 1)
      error := Int32.ofUInt32 Fuse.notifyInvalEntry
      unique := 0 }
  let expectedEntryOut : Fuse.InvalEntryOut := { parent := 42, namelen := 4, flags := 0 }
  let c6 := checkEq "entry-notification-trailing-nul"
    (In2EntryNotifObs.mk (some expectedEntryHeader) (some expectedEntryOut)
      "note".toUTF8 (ByteArray.mk #[(0 : UInt8)]) (Except.ok entryInv))
    (In2EntryNotifObs.mk entryHeader? entryOut? entryName entryTerm entryDecoded)

  -- IN2/inode-notification-frame
  let inodeInv : Fuse.Invalidation := .inode 77 4 16
  let inodeFrame :=
    match Fuse.encodeNotification inodeInv with
    | .ok bytes => bytes
    | .error _ => ByteArray.empty
  let inodeHeader? := match Fuse.decodeOutHeader inodeFrame with
    | .ok h => some h
    | .error _ => none
  let inodePayload? := match Fuse.decodeInvalInodeOut inodeFrame Fuse.outHeaderSize with
    | .ok out => some out
    | .error _ => none
  let inodeDecoded := Fuse.decodeNotification inodeFrame
  let expectedInodeHeader : Fuse.OutHeader :=
    { len := UInt32.ofNat (Fuse.outHeaderSize + Fuse.invalInodeOutSize)
      error := Int32.ofUInt32 Fuse.notifyInvalInode
      unique := 0 }
  let expectedInodeOut : Fuse.InvalInodeOut := { ino := 77, off := 4, len := 16 }
  let c7 := checkEq "inode-notification-frame"
    (In2InodeNotifObs.mk (some expectedInodeHeader) (some expectedInodeOut)
      (Except.ok inodeInv))
    (In2InodeNotifObs.mk inodeHeader? inodePayload? inodeDecoded)

  -- IN2/invalid-notification-refused
  let tooLong : ByteArray := ByteArray.mk (Array.replicate 256 (65 : UInt8))
  let withNul : ByteArray := ByteArray.mk #[97, 0, 98]
  let withSlash : ByteArray := ByteArray.mk #[97, 47, 98]
  let invalidCases : List (Fuse.Invalidation × Fuse.InvalidationError) :=
    [ (.entry 0 "name".toUTF8, .zeroParent)
    , (.entry 7 (ByteArray.mk #[]), .emptyName)
    , (.entry 7 tooLong, .nameTooLong 256)
    , (.entry 7 withNul, .nameContainsNul)
    , (.entry 7 withSlash, .nameContainsSlash)
    , (.inode 0 0 0, .zeroIno)
    , (.inode 9 (-1) 0, .negativeOffset (-1))
    , (.inode 9 0 (-1), .negativeLength (-1)) ]
  let in2ValidateOutcome (inv : Fuse.Invalidation) : Except Fuse.InvalidationError Unit :=
    match Fuse.encodeNotification inv with
    | .ok _ => .ok ()
    | .error err => .error err
  let expectedInvalid : List (Except Fuse.InvalidationError Unit) :=
    invalidCases.map fun entry => .error entry.2
  let observedInvalid : List (Except Fuse.InvalidationError Unit) :=
    invalidCases.map fun entry => in2ValidateOutcome entry.1
  let c8 := checkEq "invalid-notification-refused" expectedInvalid observedInvalid

  -- IN2/notification-unavailable-and-minor11
  let st11 := in2Initialized 11
  let st12 := in2Initialized 12
  let stDestroyed :=
    (Fuse.Session.onMessage st12
      (Fuse.encodeRequest (in2Req 2 0 .destroy))).state
  let notifyOutcome (st : Fuse.Session.State) : Except Fuse.Session.NotificationError Unit :=
    match Fuse.Session.notificationFrame st entryInv with
    | .ok _ => .ok ()
    | .error err => .error err
  let c9 := checkEq "notification-unavailable-and-minor11"
    (Obs2.mk
      ([Except.error Fuse.Session.NotificationError.unavailable,
        Except.error Fuse.Session.NotificationError.unavailable,
        Except.error Fuse.Session.NotificationError.protocolUnsupported,
        Except.ok ()] : List (Except Fuse.Session.NotificationError Unit))
      ([false, false, false, true] : List Bool))
    (Obs2.mk
      [notifyOutcome (Fuse.Session.init {}), notifyOutcome stDestroyed,
        notifyOutcome st11, notifyOutcome st12]
      [Fuse.Session.notificationsNegotiated (Fuse.Session.init {}),
        Fuse.Session.notificationsNegotiated stDestroyed,
        Fuse.Session.notificationsNegotiated st11,
        Fuse.Session.notificationsNegotiated st12])

  -- IN2/write-and-notification-coexist
  let dispatchActions : List Fuse.Session.Action := [.dispatch decodedWrite]
  let replyActions : List Fuse.Session.Action := [.reply 100 replyResult]
  let frameEntry :=
    match Fuse.Session.notificationFrame st0 entryInv with
    | .ok bytes => some bytes
    | .error _ => none
  let frameInode :=
    match Fuse.Session.notificationFrame st0 inodeInv with
    | .ok bytes => some bytes
    | .error _ => none
  let decodedNotifs : List (Option Fuse.Invalidation) :=
    [frameEntry.map (fun b => match Fuse.decodeNotification b with
        | .ok inv => some inv
        | .error _ => none) |>.join,
     frameInode.map (fun b => match Fuse.decodeNotification b with
        | .ok inv => some inv
        | .error _ => none) |>.join]
  let c10 := checkEq "write-and-notification-coexist"
    (Obs4.mk dispatchActions replyActions ([] : List UInt64)
      ([some entryInv, some inodeInv] : List (Option Fuse.Invalidation)))
    (Obs4.mk stepDispatch.actions stepReply.actions
      (Fuse.Session.pendingUniques stepReply.state) decodedNotifs)

  { name := "IN2"
    cases := [c1, c2, c3, c4, c5, c6, c7, c8, c9, c10] }

-- Shared LeanIn async harness helpers ---------------------------------------------------------

private def awaitJoinAsync {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def sharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

-- IN3: async Pump, dynamic emission, and ENOENT notification-write suppression ----------------

private def in3Req (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  mkRequest unique nodeid 1000 2000 body

private def in3InitFrame (unique : UInt64) (minor : UInt32 := 34) : ByteArray :=
  Fuse.encodeRequest
    (in3Req unique 0
      (.init { major := 7, minor := minor, maxReadahead := 262144, flags := 0, flags2 := 0 }))

private def in3GetattrFrame (unique nodeid fh : UInt64) : ByteArray :=
  Fuse.encodeRequest
    (in3Req unique nodeid (.getattr { getattrFlags := 0, dummy := 0, fh := fh }))

private def in3EnoentFailure : SourceFailure :=
  SourceFailure.ofIOError (IO.userError "IoSource.write: a write failed: ENOENT (-2)")

private def in3EioFailure : SourceFailure :=
  SourceFailure.ofIOError (IO.userError "IoSource.write: a write failed: EIO (-5)")

private def in3FrameHeader? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def in3Unique? (frame : ByteArray) : Option UInt64 :=
  (in3FrameHeader? frame).map (fun h => h.unique)

private def in3Uniques (frames : List ByteArray) : List UInt64 :=
  frames.foldl (fun acc frame =>
    match in3Unique? frame with
    | some u => acc ++ [u]
    | none => acc) []

private def in3Notification? (frame : ByteArray) : Option Fuse.Invalidation :=
  match Fuse.decodeNotification frame with
  | .ok inv => some inv
  | .error _ => none

private def in3FramesComplete (frames : List ByteArray) : Bool :=
  frames.all fun frame =>
    match in3FrameHeader? frame with
    | some header => header.len.toNat == frame.size
    | none => false

private def in3ReplyHeaderOk (frame : ByteArray) (unique : UInt64) : Bool :=
  match in3FrameHeader? frame with
  | some header => header.unique == unique && header.error == 0 && header.len.toNat == frame.size
  | none => false

private def in3PumpOk : Except LeanInFuseDevice.Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private structure In3Tracker where
  cell : Std.Mutex (Nat × List (Nat × LeanIn.Task.Join Unit))
  push : LeanIn.Task.Item → BaseIO Unit

private def In3Tracker.new (push : LeanIn.Task.Item → BaseIO Unit) : IO In3Tracker := do
  let cell ← Std.Mutex.new ((0 : Nat), ([] : List (Nat × LeanIn.Task.Join Unit)))
  pure { cell, push }

private def In3Tracker.note (t : In3Tracker) : IO Unit := do
  let resolved ← t.cell.atomically do
    let (count, waiters) ← get
    let next := count + 1
    let now := waiters.filter (fun item => item.1 <= next)
    let later := waiters.filter (fun item => !(item.1 <= next))
    set (next, later)
    pure now
  for item in resolved do
    LeanIn.Task.Join.resolveFirst item.2 t.push ()
  pure ()

private def In3Tracker.awaitAtLeast (t : In3Tracker) (n : Nat) :
    LeanIn.Task.Async Unit := do
  let join ← LeanIn.Task.Async.ofIO newJoinUnit
  let registered ← LeanIn.Task.Async.ofIO do
    t.cell.atomically do
      let (count, waiters) ← get
      if count >= n then
        pure false
      else
        set (count, waiters ++ [(n, join)])
        pure true
  if registered then
    awaitJoinAsync join
  else
    pure ()

private def In3Tracker.wrap (t : In3Tracker) (base : Source) : Source :=
  { base with
    write := fun bytes => do
      let result ← base.write bytes
      LeanIn.Task.Async.ofIO (t.note)
      pure result }

private structure In3Pump where
  pump : Pump
  fuseS : ScriptedSource
  stopS : ScriptedSource
  tracker : In3Tracker
  task : LeanIn.Task.Task (Except LeanInFuseDevice.Pump.Error Unit)

private def in3Start (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (handler : LeanInFuseDevice.Pump.Handler)
    (hooks : LeanInFuseDevice.Pump.Hooks := {})
    (config : LeanInFuseDevice.Pump.Config :=
      { maxInFlight := 4, maxQueuedReplies := 8 }) :
    LeanIn.Task.Async In3Pump := do
  let fuseS ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let stopS ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let push ← LeanIn.Task.Async.push
  let tracker ← LeanIn.Task.Async.ofIO (In3Tracker.new push)
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new config (tracker.wrap fuseS.source) stopS.source handler hooks)
  let task ← LeanIn.Task.Async.spawn (sharedSpawnRoute sharedRoute pump.runAsync)
  let _ ← fuseS.awaitWaitersAtLeast 1
  let _ ← stopS.awaitWaitersAtLeast 1
  LeanIn.Task.Async.ofIO fuseS.signalReadable
  pure { pump, fuseS, stopS, tracker, task }

private def in3Shutdown (h : In3Pump) :
    LeanIn.Task.Async (Except LeanInFuseDevice.Pump.Error Unit) := do
  let _ ← LeanIn.Task.Async.ofIO h.stopS.signalReadable
  let _ ← LeanIn.Task.Async.ofIO (h.fuseS.pushEof)
  LeanIn.Task.Async.await h.task

private def in3SetCell (cell : Std.Mutex (Option Pump))
    (pump : Pump) : IO Unit :=
  cell.atomically do set (some pump)

private def in3GetCell (cell : Std.Mutex (Option Pump)) :
    LeanIn.Task.Async (Option Pump) :=
  LeanIn.Task.Async.ofIO (cell.atomically do pure (← get))

private def in3Handler (calls : Std.Mutex Nat) : LeanInFuseDevice.Pump.Handler :=
  LeanInFuseDevice.Pump.Handler.ofIO fun _ _ => do
    calls.atomically do
      let n ← get
      set (n + 1)
    pure (.ok .empty)

private def in3DefaultHandler : LeanInFuseDevice.Pump.Handler :=
  { handle := fun _ _ => pure (.ok .empty) }

private def in3Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "IN3"
  let invEntry : Fuse.Invalidation := .entry 42 "note".toUTF8
  let invEntry2 : Fuse.Invalidation := .entry 42 "later".toUTF8
  let invBadParent : Fuse.Invalidation := .entry 0 "bad".toUTF8
  let invBadEmpty : Fuse.Invalidation := .entry 7 (ByteArray.mk #[])
  let mut cases : List CheckCase := []

  -- IN3/async-handler-ofio-and-onstart-order
  let orderCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List String))
  let record (label : String) : IO Unit :=
    orderCell.atomically do
      let xs ← get
      set (xs ++ [label])
  let callsCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let hooks1 : LeanInFuseDevice.Pump.Hooks :=
    { onFuseSource := fun _ => record "onFuseSource"
      onPump := fun _ => record "onPump"
      onStart := do
        LeanIn.Task.Async.ofIO (record "onStart")
        pure (.ok ())
      onShutdown := do
        record "onShutdown"
        pure (.ok ()) }
  let h1 ← in3Start sharedRoute (in3Handler callsCell) hooks1
  let _ ← LeanIn.Task.Async.ofIO (h1.fuseS.pushRead (in3InitFrame 0x101))
  let _ ← h1.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h1.fuseS.pushRead (in3GetattrFrame 0x102 10 1))
  let _ ← h1.tracker.awaitAtLeast 2
  let result1 ← in3Shutdown h1
  let fs1 ← LeanIn.Task.Async.ofIO h1.fuseS.snapshot
  let ss1 ← LeanIn.Task.Async.ofIO h1.stopS.snapshot
  let order ← LeanIn.Task.Async.ofIO (orderCell.atomically do pure (← get))
  let handlerCalls ← LeanIn.Task.Async.ofIO (callsCell.atomically do pure (← get))
  let replyFrame1 := nth? fs1.writes 1 |>.getD ByteArray.empty
  cases := cases ++
    [ checkEq "async-handler-ofio-and-onstart-order"
        (Obs4.mk
          (["onFuseSource", "onPump", "onStart", "onShutdown"] : List String)
          (1 : Nat) true
          (Obs2.mk true true))
        (Obs4.mk order handlerCalls (in3ReplyHeaderOk replyFrame1 0x102)
          (Obs2.mk (in3PumpOk result1)
            (fs1.closeCalls == 1 && ss1.closeCalls == 1))) ]

  -- IN3/dynamic-emission-from-onpump-sink
  let capCell2 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks2 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell2 p }
  let h2 ← in3Start sharedRoute in3DefaultHandler hooks2
  let _ ← LeanIn.Task.Async.ofIO (h2.fuseS.pushRead (in3InitFrame 0x201 34))
  let _ ← h2.tracker.awaitAtLeast 1
  let cap2 ← in3GetCell capCell2
  match cap2 with
  | none =>
    cases := cases ++ [failCase "dynamic-emission-from-onpump-sink" "onPump did not capture the live pump"]
  | some pump2 =>
    let sink := LeanInFuseDevice.Pump.toSink pump2
    let summary2 ← sink.emit [invEntry]
    let _ ← h2.tracker.awaitAtLeast 2
    let result2 ← in3Shutdown h2
    let fs2 ← LeanIn.Task.Async.ofIO h2.fuseS.snapshot
    let notifFrame2 := nth? fs2.writes 1 |>.getD ByteArray.empty
    cases := cases ++
      [ checkEq "dynamic-emission-from-onpump-sink"
          (Obs4.mk
            ({ emitted := 1, suppressed := [] } : LeanInFuse.Dynamic.EmissionSummary)
            (some invEntry) true true)
          (Obs4.mk summary2 (in3Notification? notifFrame2)
            (in3FramesComplete fs2.writes) (in3PumpOk result2)) ]

  -- IN3/ordered-writer-reply-then-notification
  let capCell3 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks3 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell3 p }
  let h3 ← in3Start sharedRoute in3DefaultHandler hooks3
  let _ ← LeanIn.Task.Async.ofIO (h3.fuseS.pushRead (in3InitFrame 0x301))
  let _ ← h3.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h3.fuseS.pushRead (in3GetattrFrame 0x302 10 1))
  let _ ← h3.tracker.awaitAtLeast 2
  let cap3 ← in3GetCell capCell3
  match cap3 with
  | none =>
    cases := cases ++ [failCase "ordered-writer-reply-then-notification" "onPump did not capture the live pump"]
  | some pump3 =>
    let summary3 ← LeanInFuseDevice.Pump.emitInvalidations pump3 [invEntry]
    let _ ← h3.tracker.awaitAtLeast 3
    let result3 ← in3Shutdown h3
    let fs3 ← LeanIn.Task.Async.ofIO h3.fuseS.snapshot
    let notifFrame3 := nth? fs3.writes 2 |>.getD ByteArray.empty
    cases := cases ++
      [ checkEq "ordered-writer-reply-then-notification"
          (Obs4.mk ([0x301, 0x302, 0] : List UInt64)
            ({ emitted := 1, suppressed := [] } : LeanInFuse.Dynamic.EmissionSummary)
            (some invEntry) true)
          (Obs4.mk (in3Uniques fs3.writes) summary3
            (in3Notification? notifFrame3) (in3PumpOk result3)) ]

  -- IN3/notification-enoent-suppressed-later-frames-continue
  let capCell4 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks4 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell4 p }
  let h4 ← in3Start sharedRoute in3DefaultHandler hooks4
  let _ ← LeanIn.Task.Async.ofIO (h4.fuseS.pushRead (in3InitFrame 0x401))
  let _ ← h4.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h4.fuseS.pushWriteFailure in3EnoentFailure)
  let cap4 ← in3GetCell capCell4
  match cap4 with
  | none =>
    cases := cases ++ [failCase "notification-enoent-suppressed-later-frames-continue" "onPump did not capture the live pump"]
  | some pump4 =>
    let summary4 ← LeanInFuseDevice.Pump.emitInvalidations pump4 [invEntry, invEntry2]
    let _ ← h4.tracker.awaitAtLeast 3
    let _ ← LeanIn.Task.Async.ofIO (h4.fuseS.pushRead (in3GetattrFrame 0x402 10 1))
    let _ ← h4.tracker.awaitAtLeast 4
    let result4 ← in3Shutdown h4
    let fs4 ← LeanIn.Task.Async.ofIO h4.fuseS.snapshot
    let pSnap4 ← LeanIn.Task.Async.ofIO pump4.snapshot
    let f1 := nth? fs4.writes 1 |>.getD ByteArray.empty
    let f2 := nth? fs4.writes 2 |>.getD ByteArray.empty
    let f3 := nth? fs4.writes 3 |>.getD ByteArray.empty
    cases := cases ++
      [ checkEq "notification-enoent-suppressed-later-frames-continue"
          (Obs4.mk
            ({ emitted := 2, suppressed := [] } : LeanInFuse.Dynamic.EmissionSummary)
            ([0x401, 0, 0, 0x402] : List UInt64)
            [some invEntry, some invEntry2]
            (Obs2.mk true (in3PumpOk result4)))
          (Obs4.mk summary4 (in3Uniques fs4.writes)
            [in3Notification? f1, in3Notification? f2]
            (Obs2.mk
              (pSnap4.abort == none && pSnap4.queuedReplies == 0 &&
                in3ReplyHeaderOk f3 0x402)
              (in3PumpOk result4))) ]

  -- IN3/aborted-request-enoent-dropped
  let h5 ← in3Start sharedRoute in3DefaultHandler {}
  let _ ← LeanIn.Task.Async.ofIO (h5.fuseS.pushRead (in3InitFrame 0x501))
  let _ ← h5.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h5.fuseS.pushWriteFailure in3EnoentFailure)
  let _ ← LeanIn.Task.Async.ofIO (h5.fuseS.pushRead (in3GetattrFrame 0x502 10 1))
  let _ ← h5.tracker.awaitAtLeast 2
  let _ ← LeanIn.Task.Async.ofIO (h5.fuseS.pushRead (in3GetattrFrame 0x503 10 1))
  let _ ← h5.tracker.awaitAtLeast 3
  let result5 ← in3Shutdown h5
  let fs5 ← LeanIn.Task.Async.ofIO h5.fuseS.snapshot
  let laterReply5 := in3ReplyHeaderOk (nth? fs5.writes 2 |>.getD ByteArray.empty) 0x503
  cases := cases ++
    [ checkEq "aborted-request-enoent-dropped"
        (Obs3.mk ([0x501, 0x502, 0x503] : List UInt64) true true)
        (Obs3.mk (in3Uniques fs5.writes) laterReply5 (in3PumpOk result5)) ]

  -- IN3/notification-non-enoent-fatal
  let capCell6 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks6 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell6 p }
  let h6 ← in3Start sharedRoute in3DefaultHandler hooks6
  let _ ← LeanIn.Task.Async.ofIO (h6.fuseS.pushRead (in3InitFrame 0x601))
  let _ ← h6.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h6.fuseS.pushWriteFailure in3EioFailure)
  let cap6 ← in3GetCell capCell6
  match cap6 with
  | none =>
    cases := cases ++ [failCase "notification-non-enoent-fatal" "onPump did not capture the live pump"]
  | some pump6 =>
    let _ ← LeanInFuseDevice.Pump.emitInvalidations pump6 [invEntry, invEntry2]
    let result6 ← LeanIn.Task.Async.await h6.task
    let fs6 ← LeanIn.Task.Async.ofIO h6.fuseS.snapshot
    let f1 := nth? fs6.writes 1 |>.getD ByteArray.empty
    let detail6 := match result6 with
      | .error (.writeFailed detail) => detail.contains "EIO (-5)"
      | _ => false
    cases := cases ++
      [ checkEq "notification-non-enoent-fatal"
          (Obs4.mk ([0x601, 0] : List UInt64) (some invEntry) true false)
          (Obs4.mk (in3Uniques fs6.writes) (in3Notification? f1) detail6
            (in3PumpOk result6)) ]

  -- IN3/notification-short-write-fatal
  let capCell7 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks7 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell7 p }
  let h7 ← in3Start sharedRoute in3DefaultHandler hooks7
  let _ ← LeanIn.Task.Async.ofIO (h7.fuseS.pushRead (in3InitFrame 0x701))
  let _ ← h7.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h7.fuseS.pushShortWrite 7)
  let cap7 ← in3GetCell capCell7
  match cap7 with
  | none =>
    cases := cases ++ [failCase "notification-short-write-fatal" "onPump did not capture the live pump"]
  | some pump7 =>
    let _ ← LeanInFuseDevice.Pump.emitInvalidations pump7 [invEntry, invEntry2]
    let result7 ← LeanIn.Task.Async.await h7.task
    let fs7 ← LeanIn.Task.Async.ofIO h7.fuseS.snapshot
    let f1 := nth? fs7.writes 1 |>.getD ByteArray.empty
    let shortOk := match result7 with
      | .error (.shortWrite expected accepted) => expected == f1.size && accepted == 7
      | _ => false
    cases := cases ++
      [ checkEq "notification-short-write-fatal"
          (Obs4.mk ([0x701, 0] : List UInt64) (some invEntry) true false)
          (Obs4.mk (in3Uniques fs7.writes) (in3Notification? f1) shortOk
            (in3PumpOk result7)) ]

  -- IN3/emission-summary-and-suppression-reasons
  let fuse0 ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let stop0 ← LeanIn.Task.Async.ofIO ScriptedSource.new
  let pumpU ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuse0.source stop0.source in3DefaultHandler)
  let summaryU ← LeanInFuseDevice.Pump.emitInvalidations pumpU [invEntry]
  let h8a ← in3Start sharedRoute in3DefaultHandler {}
  let _ ← LeanIn.Task.Async.ofIO (h8a.fuseS.pushRead (in3InitFrame 0x801 34))
  let _ ← h8a.tracker.awaitAtLeast 1
  let summary8a ← LeanInFuseDevice.Pump.emitInvalidations h8a.pump
    [invEntry, invBadParent, invBadEmpty]
  let _ ← h8a.tracker.awaitAtLeast 2
  let _ ← in3Shutdown h8a
  let h8b ← in3Start sharedRoute in3DefaultHandler {}
  let _ ← LeanIn.Task.Async.ofIO (h8b.fuseS.pushRead (in3InitFrame 0x802 11))
  let _ ← h8b.tracker.awaitAtLeast 1
  let summary8b ← LeanInFuseDevice.Pump.emitInvalidations h8b.pump [invEntry]
  let _ ← in3Shutdown h8b
  let expectedU : LeanInFuse.Dynamic.EmissionSummary :=
    { emitted := 0
      suppressed := [{ invalidation := invEntry,
                       reason := .unavailable }] }
  let expected8a : LeanInFuse.Dynamic.EmissionSummary :=
    { emitted := 1
      suppressed :=
        [ { invalidation := invBadParent, reason := .invalid .zeroParent }
        , { invalidation := invBadEmpty, reason := .invalid .emptyName } ] }
  let expected8b : LeanInFuse.Dynamic.EmissionSummary :=
    { emitted := 0
      suppressed := [{ invalidation := invEntry,
                       reason := .protocolUnsupported }] }
  cases := cases ++
    [ checkEq "emission-summary-and-suppression-reasons"
        (Obs3.mk expectedU expected8a expected8b)
        (Obs3.mk summaryU summary8a summary8b) ]

  -- IN3/shutdown-drains-emitter-and-sources
  let capCell9 ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump))
  let hooks9 : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun p => in3SetCell capCell9 p }
  let h9 ← in3Start sharedRoute in3DefaultHandler hooks9
  let _ ← LeanIn.Task.Async.ofIO (h9.fuseS.pushRead (in3InitFrame 0x901 34))
  let _ ← h9.tracker.awaitAtLeast 1
  let _ ← LeanIn.Task.Async.ofIO (h9.fuseS.pushRead (in3GetattrFrame 0x902 10 1))
  let _ ← h9.tracker.awaitAtLeast 2
  let cap9 ← in3GetCell capCell9
  match cap9 with
  | none =>
    cases := cases ++ [failCase "shutdown-drains-emitter-and-sources" "onPump did not capture the live pump"]
  | some pump9 =>
    let summary9 ← LeanInFuseDevice.Pump.emitInvalidations pump9 [invEntry]
    let _ ← h9.tracker.awaitAtLeast 3
    let result9 ← in3Shutdown h9
    let after9 ← LeanInFuseDevice.Pump.emitInvalidations pump9 [invEntry]
    let fs9 ← LeanIn.Task.Async.ofIO h9.fuseS.snapshot
    let ss9 ← LeanIn.Task.Async.ofIO h9.stopS.snapshot
    let pSnap9 ← LeanIn.Task.Async.ofIO pump9.snapshot
    let writesAfter9 := (in3Uniques fs9.writes).length
    cases := cases ++
      [ checkEq "shutdown-drains-emitter-and-sources"
          (Obs4.mk
            ({ emitted := 0, suppressed :=
                [{ invalidation := invEntry, reason := .unavailable }] } :
              LeanInFuse.Dynamic.EmissionSummary)
            ([0x901, 0x902, 0] : List UInt64)
            (Obs2.mk true true) true)
          (Obs4.mk after9 (in3Uniques fs9.writes)
            (Obs2.mk (fs9.closeCalls == 1 && ss9.closeCalls == 1)
              (pSnap9.queuedReplies == 0 && pSnap9.pendingUniques.isEmpty &&
                pSnap9.inFlight == 0))
            (in3PumpOk result9 && summary9.emitted == 1 && writesAfter9 == 3)) ]

  pure { name := name, cases := cases }

-- IN4: Passthrough mixed backing/virtual handler and backing adapter --------------------------

private structure In4PlatformState where
  openScript : List (Except Int32 UInt32) := []
  closeScript : List (Except Int32 Unit) := []
  openIoctlScript : List (Except Int32 Int32) := []
  closeIoctlScript : List (Except Int32 Int32) := []
  openKeys : List UInt64 := []
  closedFds : List UInt32 := []
  closeIoctlValues : List UInt32 := []
  ioctlCalls : Nat := 0
  openCalls : Nat := 0
  closeCalls : Nat := 0

private structure In4Obs where
  openCalls : Nat := 0
  ioctlCalls : Nat := 0
  closeCalls : Nat := 0
  openKeys : List UInt64 := []
  closedFds : List UInt32 := []
  closeIoctlValues : List UInt32 := []
  deriving Repr, BEq, Inhabited

private structure In4Fake where
  abi : Shim.Abi
  cell : Std.Mutex In4PlatformState

private def In4Fake.snapshot (fp : In4Fake) : IO In4Obs :=
  fp.cell.atomically do
    let st ← get
    pure
      { openCalls := st.openCalls
        ioctlCalls := st.ioctlCalls
        closeCalls := st.closeCalls
        openKeys := st.openKeys
        closedFds := st.closedFds
        closeIoctlValues := st.closeIoctlValues }

private def in4Pop {α : Type} (script : List (Except Int32 α))
    (fallback : Except Int32 α) : Except Int32 α × List (Except Int32 α) :=
  match script with
  | result :: rest => (result, rest)
  | [] => (fallback, [])

private def in4MkPlatform (abi : Shim.Abi)
    (openScript : List (Except Int32 UInt32) := [])
    (closeScript : List (Except Int32 Unit) := [])
    (openIoctlScript : List (Except Int32 Int32) := [])
    (closeIoctlScript : List (Except Int32 Int32) := []) :
    IO (Backing.Platform × In4Fake) := do
  let cell ← Std.Mutex.new
    ({ openScript := openScript
       closeScript := closeScript
       openIoctlScript := openIoctlScript
       closeIoctlScript := closeIoctlScript } : In4PlatformState)
  let fp : In4Fake := { abi := abi, cell := cell }
  let platform : Backing.Platform :=
    { abi := abi
      ioctl := fun request arg => do
        if request == abi.iocBackingOpen then
          cell.atomically do
            let st ← get
            let (scripted, rest) := in4Pop st.openIoctlScript (.error 5)
            set { st with
              openIoctlScript := rest
              ioctlCalls := st.ioctlCalls + 1 }
            pure scripted
        else
          let value ← Shim.backingU32Get arg
          cell.atomically do
            let st ← get
            let (scripted, rest) := in4Pop st.closeIoctlScript (.error 5)
            set { st with
              closeIoctlScript := rest
              closeIoctlValues := st.closeIoctlValues ++ [value]
              ioctlCalls := st.ioctlCalls + 1 }
            pure scripted
      openBacking := fun key => do
        cell.atomically do
          let st ← get
          let (scripted, rest) := in4Pop st.openScript (.error 2)
          set { st with
            openScript := rest
            openKeys := st.openKeys ++ [key]
            openCalls := st.openCalls + 1 }
          pure scripted
      closeBacking := fun rawFd => do
        cell.atomically do
          let st ← get
          let (scripted, rest) := in4Pop st.closeScript (.error 5)
          set { st with
            closeScript := rest
            closedFds := st.closedFds ++ [rawFd]
            closeCalls := st.closeCalls + 1 }
          pure scripted }
  pure (platform, fp)

private structure In4Rig where
  platform : In4Fake
  adapter : Backing.Adapter
  state : Std.Mutex Fuse.Mem.State
  handler : LeanInFuseDevice.Pump.Handler
  stats : Passthrough.StatsCell

private def in4Rig (abi : Shim.Abi) (initial : Fuse.Mem.State)
    (openScript : List (Except Int32 UInt32) := [])
    (closeScript : List (Except Int32 Unit) := [])
    (openIoctlScript : List (Except Int32 Int32) := [])
    (closeIoctlScript : List (Except Int32 Int32) := [])
    (negotiate : Bool := true) : IO In4Rig := do
  let (platform, fp) ← in4MkPlatform abi openScript closeScript openIoctlScript closeIoctlScript
  let adapter ← Backing.Adapter.new platform (negotiated := false)
  if negotiate then
    Backing.Adapter.setProtocol adapter abi.fuseInitExt abi.fusePassthroughFlags2 1
  let state ← Std.Mutex.new initial
  let (handler, stats) ← Passthrough.handlerWithStats state adapter abi none
  pure { platform := fp, adapter, state, handler, stats }

private def in4Entry (path : List String) (kind : Fuse.Projection.NodeKind)
    (mode : UInt32) (size : UInt64) (policy : Fuse.Projection.OpenPolicy)
    (writable : Bool := false) : Fuse.Provider.Entry :=
  { path := path
    kind := kind
    attr :=
      { ino := 0
        size := size
        mode := mode
        nlink := 1
        uid := 1000
        gid := 1000
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := policy
    writable := writable }

private def in4Req (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  mkRequest unique nodeid 1000 1000 body

private def in4Lookup (rig : In4Rig) (ctx : LeanInFuseDevice.Pump.InterruptContext)
    (unique : UInt64) (name : String) :
    LeanIn.Task.Async (Except Fuse.Errno UInt64) := do
  let res ← rig.handler.handle (in4Req unique 1 (.lookup name.toUTF8)) ctx
  match res with
  | .ok (.entry e) => pure (.ok e.nodeid)
  | .error e => pure (.error e)
  | _ => pure (.error .inval)

private def in4Open (rig : In4Rig) (ctx : LeanInFuseDevice.Pump.InterruptContext)
    (unique nodeid : UInt64) (flags : UInt32) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.OpenOut) := do
  let res ← rig.handler.handle
    (in4Req unique nodeid (.open { flags := flags, openFlags := 0 })) ctx
  match res with
  | .ok (.open o) => pure (.ok o)
  | .error e => pure (.error e)
  | _ => pure (.error .inval)

private def in4Release (rig : In4Rig) (ctx : LeanInFuseDevice.Pump.InterruptContext)
    (unique nodeid fh : UInt64) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
  rig.handler.handle
    (in4Req unique nodeid
      (.release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx

private def in4ReadRaw (rig : In4Rig) (ctx : LeanInFuseDevice.Pump.InterruptContext)
    (unique nodeid fh : UInt64) (size : UInt32) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
  rig.handler.handle
    (in4Req unique nodeid
      (.read { fh := fh, offset := 0, size := size, readFlags := 0,
               lockOwner := 0, flags := 0, padding := 0 })) ctx

private def in4WriteRaw (rig : In4Rig) (ctx : LeanInFuseDevice.Pump.InterruptContext)
    (unique nodeid fh offset : UInt64) (data : ByteArray) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
  let writeIn : Fuse.WriteIn :=
    { fh := fh
      offset := offset
      size := UInt32.ofNat data.size
      writeFlags := 0
      lockOwner := 0
      flags := 0
      padding := 0 }
  rig.handler.handle (in4Req unique nodeid (.write writeIn data)) ctx

private def in4MemState (rig : In4Rig) : LeanIn.Task.Async Fuse.Mem.State :=
  LeanIn.Task.Async.ofIO (rig.state.atomically do pure (← get))

private def in4Stats (rig : In4Rig) : LeanIn.Task.Async Passthrough.Stats :=
  LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)

private def in4AdapterSnap (rig : In4Rig) : LeanIn.Task.Async Backing.Snapshot :=
  LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)

private def in4PlatformObs (rig : In4Rig) : LeanIn.Task.Async In4Obs :=
  LeanIn.Task.Async.ofIO rig.platform.snapshot

private def in4ReadData (res : Except Fuse.Errno Fuse.Reply) : ByteArray :=
  match res with
  | .ok (.data data) => data
  | _ => ByteArray.empty

private structure In4Refusal where
  name : String
  flags : UInt32
  expected : Fuse.Errno
  deriving Repr

private def in4CaptureContext :
    LeanIn.Task.Async (Option LeanInFuseDevice.Pump.InterruptContext) := do
  let ctxCell ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option LeanInFuseDevice.Pump.InterruptContext))
  let captureHandler : LeanInFuseDevice.Pump.Handler :=
    { handle := fun _ ctx => do
        LeanIn.Task.Async.ofIO do
          ctxCell.atomically do
            let current ← get
            if current.isNone then
              set (some ctx)
        pure (.ok .empty) }
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let pump ← LeanIn.Task.Async.ofIO
    (LeanInFuseDevice.Pump.new {} fuseS.source stopS.source captureHandler)
  let initFrame := in3InitFrame 0x901 50
  let lookupFrame := Fuse.encodeRequest
    (in4Req 0x902 1 (.lookup "x".toUTF8))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (some initFrame)))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (some lookupFrame)))
  let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead (.ok (none)))
  let _ ← LeanIn.Task.Async.ofIO fuseS.signalReadable
  let _ ← pump.runAsync
  LeanIn.Task.Async.ofIO (ctxCell.atomically do pure (← get))

private def in4Group : LeanIn.Task.Async CheckGroup := do
  let name := "IN4"
  let abi ← LeanIn.Task.Async.ofIO Shim.abi
  let ctx? ← in4CaptureContext
  match ctx? with
  | none =>
    pure { name, cases := [failCase "obtain-handler-context" "no request reached the capturing handler"] }
  | some ctx =>
    let mut cases : List CheckCase := []

    -- IN4/read-passthrough-open-and-stats
    let state1 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-ro"] (.backing 5) 0o444 0 .allow false)
    let rig1 ← LeanIn.Task.Async.ofIO
      (in4Rig abi state1 (openScript := [.ok 101]) (closeScript := [.ok ()])
        (openIoctlScript := [.ok 21]) (closeIoctlScript := [.ok 0]))
    let lookup1 ← in4Lookup rig1 ctx 0x1001 "backing-ro"
    match lookup1 with
    | .error e =>
      cases := cases ++ [failCase "read-passthrough-open-and-stats" s!"lookup failed {repr e}"]
    | .ok nodeId1 =>
      let before1 ← in4MemState rig1
      let expectedFh1 := before1.handles.nextFh
      let open1 ← in4Open rig1 ctx 0x1002 nodeId1 0
      let stats1 ← in4Stats rig1
      let adapt1 ← in4AdapterSnap rig1
      let plat1 ← in4PlatformObs rig1
      let expOpen1 : Except Fuse.Errno Fuse.OpenOut :=
        .ok { fh := expectedFh1, openFlags := abi.fopenPassthrough, backingId := 21 }
      let expEntry1 : Backing.Entry :=
        { nodeId := nodeId1, logicalId := 5, kernelBackingId := 21, refs := 1 }
      let expPlat1 : In4Obs :=
        { openCalls := 1, ioctlCalls := 1, closeCalls := 1, openKeys := [5],
          closedFds := [101], closeIoctlValues := [] }
      cases := cases ++
        [ checkEq "read-passthrough-open-and-stats"
            (Obs4.mk expOpen1 (Obs2.mk (1 : Nat) (0 : Nat))
              (Obs2.mk (1 : Nat) [expEntry1]) expPlat1)
            (Obs4.mk open1 (Obs2.mk stats1.opensBacking stats1.opensBackingWritable)
              (Obs2.mk adapt1.kernelOpens adapt1.entries) plat1) ]

    -- IN4/writable-backing-open-and-stats
    let state2 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-w"] (.backing 5) 0o644 0 .allow true)
    let rig2 ← LeanIn.Task.Async.ofIO
      (in4Rig abi state2 (openScript := [.ok 101]) (closeScript := [.ok ()])
        (openIoctlScript := [.ok 21]))
    let lookup2 ← in4Lookup rig2 ctx 0x1101 "backing-w"
    match lookup2 with
    | .error e =>
      cases := cases ++ [failCase "writable-backing-open-and-stats" s!"lookup failed {repr e}"]
    | .ok nodeId2 =>
      let before2 ← in4MemState rig2
      let expectedFh2 := before2.handles.nextFh
      let open2 ← in4Open rig2 ctx 0x1102 nodeId2 Fuse.oRDWR
      let stats2 ← in4Stats rig2
      let adapt2 ← in4AdapterSnap rig2
      let plat2 ← in4PlatformObs rig2
      let expOpen2 : Except Fuse.Errno Fuse.OpenOut :=
        .ok { fh := expectedFh2, openFlags := abi.fopenPassthrough, backingId := 21 }
      let expEntry2 : Backing.Entry :=
        { nodeId := nodeId2, logicalId := 5, kernelBackingId := 21, refs := 1 }
      cases := cases ++
        [ checkEq "writable-backing-open-and-stats"
            (Obs4.mk expOpen2 (Obs2.mk (1 : Nat) (1 : Nat))
              (Obs2.mk (1 : Nat) [expEntry2])
              (Obs2.mk (1 : Nat) ([5] : List UInt64)))
            (Obs4.mk open2 (Obs2.mk stats2.opensBacking stats2.opensBackingWritable)
              (Obs2.mk adapt2.kernelOpens adapt2.entries)
              (Obs2.mk plat2.openCalls plat2.openKeys)) ]

    -- IN4/write-intent-refusals-no-platform-contact
    let refusalState0 :=
      let s := Fuse.Mem.empty
      let s := Fuse.Mem.putBaseEntry s
        (in4Entry ["b-trunc"] (.backing 6) 0o644 0 .allow true)
      let s := Fuse.Mem.putBaseEntry s
        (in4Entry ["b-deny-perm"] (.backing 7) 0o644 0 (.deny .perm) true)
      let s := Fuse.Mem.putBaseEntry s
        (in4Entry ["b-deny-acces"] (.backing 8) 0o644 0 (.deny .acces) true)
      let s := Fuse.Mem.putBaseEntry s
        (in4Entry ["b-mode"] (.backing 9) 0o444 0 .mode true)
      s
    let rig3 ← LeanIn.Task.Async.ofIO (in4Rig abi refusalState0)
    let refusalItems : List In4Refusal :=
      [ { name := "b-trunc", flags := Fuse.oRDWR ||| Fuse.oTRUNC, expected := .rofs }
      , { name := "b-deny-perm", flags := Fuse.oRDWR, expected := .perm }
      , { name := "b-deny-acces", flags := Fuse.oWRONLY, expected := .acces }
      , { name := "b-mode", flags := Fuse.oRDWR, expected := .acces } ]
    let mut refusalReplies : List (Except Fuse.Errno Fuse.OpenOut) := []
    let mut refusalStatesOk := true
    let mut refusalHandlesEmpty := true
    let mut uniqueCounter := 0x1200
    for item in refusalItems do
      uniqueCounter := uniqueCounter + 1
      let lookup ← in4Lookup rig3 ctx (UInt64.ofNat uniqueCounter) item.name
      match lookup with
      | .error _ =>
        refusalReplies := refusalReplies ++ [Except.error .inval]
      | .ok nodeId =>
        let before ← in4MemState rig3
        let reply ← in4Open rig3 ctx (UInt64.ofNat (uniqueCounter + 10)) nodeId item.flags
        let after ← in4MemState rig3
        refusalReplies := refusalReplies ++ [reply]
        refusalStatesOk := refusalStatesOk && (before == after)
        refusalHandlesEmpty := refusalHandlesEmpty && after.handles.handles.isEmpty
    let stats3 ← in4Stats rig3
    let plat3 ← in4PlatformObs rig3
    let expectedRefusalReplies : List (Except Fuse.Errno Fuse.OpenOut) :=
      refusalItems.map fun item => Except.error item.expected
    cases := cases ++
      [ checkEq "write-intent-refusals-no-platform-contact"
          (Obs4.mk expectedRefusalReplies (Obs2.mk (4 : Nat) (0 : Nat))
            (Obs2.mk true true)
            (Obs4.mk (0 : Nat) (0 : Nat) (0 : Nat) ([] : List UInt64)))
          (Obs4.mk refusalReplies
            (Obs2.mk stats3.backingWriteRefusals stats3.deniedOpens)
            (Obs2.mk refusalStatesOk refusalHandlesEmpty)
            (Obs4.mk plat3.openCalls plat3.ioctlCalls plat3.closeCalls plat3.openKeys)) ]

    -- IN4/eperm-registration-perm-rollback
    let state4 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-w"] (.backing 5) 0o644 0 .allow true)
    let rig4 ← LeanIn.Task.Async.ofIO
      (in4Rig abi state4 (openScript := [.ok 101]) (closeScript := [.ok ()])
        (openIoctlScript := [.error 1]))
    let lookup4 ← in4Lookup rig4 ctx 0x1301 "backing-w"
    match lookup4 with
    | .error e =>
      cases := cases ++ [failCase "eperm-registration-perm-rollback" s!"lookup failed {repr e}"]
    | .ok nodeId4 =>
      let before4 ← in4MemState rig4
      let open4 ← in4Open rig4 ctx 0x1302 nodeId4 Fuse.oRDWR
      let after4 ← in4MemState rig4
      let _stats4 ← in4Stats rig4
      let adapt4 ← in4AdapterSnap rig4
      let plat4 ← in4PlatformObs rig4
      let rollbackOk4 :=
        after4.handles.handles.isEmpty &&
          after4.handles.nextFh == before4.handles.nextFh + 1 &&
          after4.provider == before4.provider && after4.nodes == before4.nodes
      let expPlat4 : In4Obs :=
        { openCalls := 1, ioctlCalls := 1, closeCalls := 1, openKeys := [5],
          closedFds := [101], closeIoctlValues := [] }
      cases := cases ++
        [ checkEq "eperm-registration-perm-rollback"
            (Obs4.mk (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.OpenOut)
              true
              (Obs4.mk (1 : Nat) (0 : Nat) ([] : List Backing.Entry)
                ([] : List Backing.HandleBinding))
              expPlat4)
            (Obs4.mk open4 rollbackOk4
              (Obs4.mk adapt4.registerFailures adapt4.kernelOpens adapt4.entries adapt4.handles)
              plat4) ]

    -- IN4/userspace-virtual-write-continues
    let state5 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["virt"] (.virtual { version := 1, data := "hello".toUTF8 }) 0o644 5 .allow true)
    let rig5 ← LeanIn.Task.Async.ofIO (in4Rig abi state5)
    let lookup5 ← in4Lookup rig5 ctx 0x1401 "virt"
    match lookup5 with
    | .error e =>
      cases := cases ++ [failCase "userspace-virtual-write-continues" s!"lookup failed {repr e}"]
    | .ok nodeId5 =>
      let before5 ← in4MemState rig5
      let open5 ← in4Open rig5 ctx 0x1402 nodeId5 Fuse.oRDWR
      let fh5 := match open5 with | .ok o => o.fh | .error _ => 0
      let write5a ← in4WriteRaw rig5 ctx 0x1403 nodeId5 fh5 1 "XYZ".toUTF8
      let read5a ← in4ReadRaw rig5 ctx 0x1404 nodeId5 fh5 8
      let write5b ← in4WriteRaw rig5 ctx 0x1405 nodeId5 fh5 5 "!".toUTF8
      let read5b ← in4ReadRaw rig5 ctx 0x1406 nodeId5 fh5 8
      let stats5 ← in4Stats rig5
      let plat5 ← in4PlatformObs rig5
      let expOpen5 : Except Fuse.Errno Fuse.OpenOut :=
        .ok { fh := before5.handles.nextFh, openFlags := 0, backingId := 0 }
      let expWrites5 : List (Except Fuse.Errno Fuse.Reply) :=
        [ .ok (.write { size := 3, padding := 0 }),
          .ok (.write { size := 1, padding := 0 }) ]
      let expReads5 : List ByteArray := ["hXYZo".toUTF8, "hXYZo!".toUTF8]
      cases := cases ++
        [ checkEq "userspace-virtual-write-continues"
            (Obs4.mk expOpen5 expWrites5 expReads5
              (Obs4.mk (1 : Nat) (2 : Nat) (2 : Nat) (0 : Nat)))
            (Obs4.mk open5 [write5a, write5b]
              [in4ReadData read5a, in4ReadData read5b]
              (Obs4.mk stats5.opensVirtual stats5.writeRequests stats5.userspaceWrites
                (plat5.openCalls + plat5.ioctlCalls + plat5.closeCalls +
                  stats5.opensBacking + stats5.backingWriteRefusals))) ]

    -- IN4/unnegotiated-passthrough-perm
    let state6 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-w"] (.backing 5) 0o644 0 .allow true)
    let rig6 ← LeanIn.Task.Async.ofIO (in4Rig abi state6 (negotiate := false))
    let lookup6 ← in4Lookup rig6 ctx 0x1501 "backing-w"
    match lookup6 with
    | .error e =>
      cases := cases ++ [failCase "unnegotiated-passthrough-perm" s!"lookup failed {repr e}"]
    | .ok nodeId6 =>
      let open6 ← in4Open rig6 ctx 0x1502 nodeId6 Fuse.oRDWR
      let stats6 ← in4Stats rig6
      let adapt6 ← in4AdapterSnap rig6
      let plat6 ← in4PlatformObs rig6
      cases := cases ++
        [ checkEq "unnegotiated-passthrough-perm"
            (Obs4.mk (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.OpenOut)
              (Obs2.mk false (1 : Nat))
              (Obs2.mk (1 : Nat) (0 : Nat))
              (Obs3.mk (0 : Nat) (0 : Nat) (0 : Nat)))
            (Obs4.mk open6 (Obs2.mk adapt6.negotiated adapt6.registerFailures)
              (Obs2.mk stats6.registerFailures stats6.opensBacking)
              (Obs3.mk plat6.openCalls plat6.ioctlCalls plat6.closeCalls)) ]

    -- IN4/release-closes-kernel-id
    let state7 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-ro"] (.backing 5) 0o444 0 .allow false)
    let rig7 ← LeanIn.Task.Async.ofIO
      (in4Rig abi state7 (openScript := [.ok 101]) (closeScript := [.ok ()])
        (openIoctlScript := [.ok 21]) (closeIoctlScript := [.ok 0]))
    let lookup7 ← in4Lookup rig7 ctx 0x1601 "backing-ro"
    match lookup7 with
    | .error e =>
      cases := cases ++ [failCase "release-closes-kernel-id" s!"lookup failed {repr e}"]
    | .ok nodeId7 =>
      let open7 ← in4Open rig7 ctx 0x1602 nodeId7 0
      let fh7 := match open7 with | .ok o => o.fh | .error _ => 0
      let release7 ← in4Release rig7 ctx 0x1603 nodeId7 fh7
      let stats7 ← in4Stats rig7
      let adapt7 ← in4AdapterSnap rig7
      let plat7 ← in4PlatformObs rig7
      let expPlat7 : In4Obs :=
        { openCalls := 1, ioctlCalls := 2, closeCalls := 1, openKeys := [5],
          closedFds := [101], closeIoctlValues := [21] }
      cases := cases ++
        [ checkEq "release-closes-kernel-id"
            (Obs4.mk (Except.ok .empty : Except Fuse.Errno Fuse.Reply)
              (Obs4.mk (1 : Nat) (1 : Nat) ([] : List Backing.Entry)
                ([] : List Backing.HandleBinding))
              expPlat7 (1 : Nat))
            (Obs4.mk release7
              (Obs4.mk adapt7.kernelCloses adapt7.releases adapt7.entries adapt7.handles)
              plat7 stats7.releases) ]

    -- IN4/backing-read-enosys-stats
    let state8 := Fuse.Mem.putBaseEntry Fuse.Mem.empty
      (in4Entry ["backing-ro"] (.backing 5) 0o444 0 .allow false)
    let rig8 ← LeanIn.Task.Async.ofIO
      (in4Rig abi state8 (openScript := [.ok 101]) (closeScript := [.ok ()])
        (openIoctlScript := [.ok 21]))
    let lookup8 ← in4Lookup rig8 ctx 0x1701 "backing-ro"
    match lookup8 with
    | .error e =>
      cases := cases ++ [failCase "backing-read-enosys-stats" s!"lookup failed {repr e}"]
    | .ok nodeId8 =>
      let open8 ← in4Open rig8 ctx 0x1702 nodeId8 0
      let fh8 := match open8 with | .ok o => o.fh | .error _ => 0
      let before8 ← in4MemState rig8
      let read8 ← in4ReadRaw rig8 ctx 0x1703 nodeId8 fh8 8
      let after8 ← in4MemState rig8
      let stats8 ← in4Stats rig8
      let plat8 ← in4PlatformObs rig8
      cases := cases ++
        [ checkEq "backing-read-enosys-stats"
            (Obs4.mk (Except.error Fuse.Errno.nosys : Except Fuse.Errno Fuse.Reply)
              (1 : Nat)
              (Obs2.mk true true)
              (Obs4.mk (1 : Nat) (1 : Nat) (1 : Nat) (1 : Nat)))
            (Obs4.mk read8 stats8.readsBacking
              (Obs2.mk (before8 == after8) (stats8.readsVirtual == 0))
              (Obs4.mk plat8.openCalls plat8.closeCalls plat8.ioctlCalls
                stats8.opensBacking)) ]

    -- IN4/errno-mapping
    let expectedErrnos : List Fuse.Errno :=
      [.perm, .noent, .isdir, .inval, .notsupp, .io, .io]
    let observedErrnos :=
      [1, 2, 21, 22, 95, 5, 0].map fun code => Passthrough.errnoToFuse (Int32.ofNat code)
    cases := cases ++
      [ checkEq "errno-mapping" expectedErrnos observedErrnos ]

    pure { name, cases := cases }

-- Main ----------------------------------------------------------------------------------------

private def allGroupsIO : IO (List CheckGroup) := do
  pure [in1Group, in2Group]

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let sharedRoute := LeanIn.Runtime.sharedPush e
  let groups : List CheckGroup ←
    try
      let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3 do
        let ioGroups ← LeanIn.Task.Async.ofIO allGroupsIO
        let g3 ← in3Group sharedRoute
        let g4 ← in4Group
        pure (ioGroups ++ [g3, g4])
      pure groups
    catch err =>
      pure [{ name := "IN1-IN4", cases :=
        [failCase "group-execution-completes" (toString err)] }]
  let ok ← runGroups groups
  pure (if ok then 0 else 1)

end IntegrationCheck

def main : IO UInt32 := IntegrationCheck.main
