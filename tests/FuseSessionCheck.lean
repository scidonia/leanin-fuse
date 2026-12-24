import Fuse
import Std

/-!
# `fuse-session-check`

Deterministic fake-kernel checks for the public `Fuse.Op` codecs and the pure `Fuse.Session`
state machine. Each check group is named by its scenario ID; requests are supplied as encoded
request bytes and replies are inspected as typed `Session.Action` values and, where the wire form
is the contract, through `Fuse.Op.encodeReply` and `Fuse.Wire.decodeOutHeader`.
-/

namespace FuseSessionCheck

open Fuse
open Fuse.Session

instance [BEq α] [BEq β] : BEq (Except α β) where
  beq a b :=
    match a, b with
    | .ok x, .ok y => x == y
    | .error x, .error y => x == y
    | _, _ => false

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

def checkExceptByteEq [BEq α] [Repr α] [BEq β] (label : String)
    (expected observed : Except α β) : CheckCase :=
  match expected, observed with
  | .ok x, .ok y =>
    if x == y then { label, passed := true, detail := "" }
    else failCase label "expected ok values differ"
  | .error x, .error y =>
    if x == y then { label, passed := true, detail := "" }
    else failCase label s!"expected error {repr x}, observed {repr y}"
  | .ok _, .error y => failCase label s!"expected ok, observed error {repr y}"
  | .error x, .ok _ => failCase label s!"expected error {repr x}, observed ok"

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

def okReply (reply : Reply) : Except Errno Reply := .ok reply
def errReply (errno : Errno) : Except Errno Reply := .error errno

def bytesOf (xs : List Nat) : ByteArray :=
  ByteArray.mk (xs.map (fun n => UInt8.ofNat n)).toArray

def mkRequest (unique : UInt64) (nodeid : UInt64) (body : RequestBody) : Request :=
  { header :=
      { len := 0, opcode := 0, unique, nodeid, uid := 1000, gid := 1000, pid := 4321,
        totalExtlen := 0, padding := 0 }
    body }

def canonRequest (unique nodeid : UInt64) (uid gid pid : UInt32)
    (opcode : UInt32) (bodySize : Nat) (padding : UInt16) (body : RequestBody) : Request :=
  { header :=
      { len := UInt32.ofNat (inHeaderSize + bodySize), opcode, unique, nodeid,
        uid, gid, pid, totalExtlen := 0, padding }
    body }

def decodedOf (bytes : ByteArray) : Request :=
  match decodeRequest bytes with
  | .ok request => request
  | .error _ => mkRequest 0 0 (RequestBody.unknown 0)

def frameOf (opcode : UInt32) (unique : UInt64) (body : ByteArray)
    (declaredLen : Option Nat := none) : ByteArray :=
  let total := inHeaderSize + body.size
  let len := declaredLen.getD total
  let header := encodeInHeader
    { len := UInt32.ofNat len, opcode, unique, nodeid := 5, uid := 0, gid := 0, pid := 0,
      totalExtlen := 0, padding := 0 }
  header.append body

def sampleInitIn : InitIn :=
  { major := 7, minor := 50, maxReadahead := 262144, flags := 7, flags2 := 28 }

def sampleGetattrIn : GetattrIn :=
  { getattrFlags := 1, dummy := 2, fh := 3 }

def sampleAccessIn : AccessIn :=
  { mask := 0x11223344, padding := 0x55667788 }

def sampleOpenIn : OpenIn := { flags := 4, openFlags := 5 }

def sampleReadIn : ReadIn :=
  { fh := 6, offset := 7, size := 8, readFlags := 9, lockOwner := 10, flags := 11, padding := 12 }

def sampleReleaseIn : ReleaseIn :=
  { fh := 13, flags := 14, releaseFlags := 15, lockOwner := 16 }

def sampleForgetIn : ForgetIn := { nlookup := 17 }

def sampleForgetOnes : List ForgetOne :=
  [ { nodeid := 18, nlookup := 19 }, { nodeid := 20, nlookup := 21 } ]

def sampleBatchIn : BatchForgetIn := { count := 2, dummy := 0 }

def sampleInterruptIn : InterruptIn := { unique := 22 }

def sampleAttr : Attr :=
  { ino := 1, size := 2, blocks := 3, atime := 4, mtime := 5, ctime := 6,
    atimensec := 7, mtimensec := 8, ctimensec := 9, mode := 10, nlink := 11,
    uid := 12, gid := 13, rdev := 14, blksize := 15, flags := 16 }

def sampleEntryOut : EntryOut :=
  { nodeid := 31, generation := 32, entryValid := 33, attrValid := 34,
    entryValidNsec := 35, attrValidNsec := 36, attr := sampleAttr }

def sampleAttrOut : AttrOut :=
  { attrValid := 41, attrValidNsec := 42, dummy := 43, attr := sampleAttr }

def sampleOpenOut : OpenOut := { fh := 51, openFlags := 52, backingId := -7 }

def sampleKStatfs : KStatfs :=
  { blocks := 61, bfree := 62, bavail := 63, files := 64, ffree := 65,
    bsize := 66, namelen := 67, frsize := 68, padding := 69 }

def sampleStatfsOut : StatfsOut := { st := sampleKStatfs }

def sampleInitOut : InitOut :=
  { major := 7, minor := 45, maxReadahead := 65536, flags := 3,
    maxBackground := 12, congestionThreshold := 9, maxWrite := 131072,
    timeGran := 0, maxPages := 32, mapAlignment := 0, flags2 := 12,
    maxStackDepth := 0, requestTimeout := 0 }

def sampleDirents : List Dirent :=
  [ { ino := 71, off := 72, direntType := 73, name := "a".toUTF8 }
  , { ino := 74, off := 75, direntType := 76, name := "bc".toUTF8 } ]

def defaultInitBytes (unique : UInt64) : ByteArray :=
  encodeRequest (mkRequest unique 0 (RequestBody.init sampleInitIn))

def initializedState (cfg : Config := {}) : State :=
  (Session.onMessage (Session.init cfg) (defaultInitBytes 1)).state

-- FS1 -------------------------------------------------------------------------------------------

def fs1Group : CheckGroup :=
  let name := "hello".toUTF8
  let requests : List (String × Request) :=
    [ ("init", canonRequest 101 11 1001 1002 1003 opcodeInit initInSize 1
        (RequestBody.init sampleInitIn))
    , ("lookup", canonRequest 102 12 1011 1012 1013 opcodeLookup (name.size + 1) 2
        (RequestBody.lookup name))
    , ("getattr", canonRequest 103 13 1021 1022 1023 opcodeGetattr getattrInSize 3
        (RequestBody.getattr sampleGetattrIn))
    , ("access", canonRequest 116 26 1151 1152 1153 opcodeAccess accessInSize 16
        (RequestBody.access sampleAccessIn))
    , ("open", canonRequest 104 14 1031 1032 1033 opcodeOpen openInSize 4
        (RequestBody.open sampleOpenIn))
    , ("read", canonRequest 105 15 1041 1042 1043 opcodeRead readInSize 5
        (RequestBody.read sampleReadIn))
    , ("release", canonRequest 106 16 1051 1052 1053 opcodeRelease releaseInSize 6
        (RequestBody.release sampleReleaseIn))
    , ("opendir", canonRequest 107 17 1061 1062 1063 opcodeOpendir openInSize 7
        (RequestBody.opendir sampleOpenIn))
    , ("readdir", canonRequest 108 18 1071 1072 1073 opcodeReaddir readInSize 8
        (RequestBody.readdir sampleReadIn))
    , ("releasedir", canonRequest 109 19 1081 1082 1083 opcodeReleasedir releaseInSize 9
        (RequestBody.releasedir sampleReleaseIn))
    , ("statfs", canonRequest 110 20 1091 1092 1093 opcodeStatfs 0 10 RequestBody.statfs)
    , ("forget", canonRequest 111 21 1101 1102 1103 opcodeForget forgetInSize 11
        (RequestBody.forget sampleForgetIn))
    , ("batchForget", canonRequest 112 22 1111 1112 1113 opcodeBatchForget
        (batchForgetInSize + sampleForgetOnes.length * 16) 12
        (RequestBody.batchForget sampleBatchIn sampleForgetOnes))
    , ("interrupt", canonRequest 113 23 1121 1122 1123 opcodeInterrupt interruptInSize 13
        (RequestBody.interrupt sampleInterruptIn))
    , ("destroy", canonRequest 114 24 1131 1132 1133 opcodeDestroy 0 14 RequestBody.destroy)
    , ("unknown", canonRequest 115 25 1141 1142 1143 99 0 15 (RequestBody.unknown 99))
    ]
  let roundtripCases := requests.foldl (fun acc (label, request) =>
    let bytes := encodeRequest request
    let decoded := decodeRequest bytes
    let c1 : CheckCase :=
      match decoded with
      | .ok actual => checkEq s!"{label} round-trip" request actual
      | .error err => failCase s!"{label} round-trip" s!"decode error {repr err}"
    let c2 : CheckCase :=
      match decodeInHeader bytes with
      | .ok header => checkEq s!"{label} canonical header" request.header header
      | .error err => failCase s!"{label} canonical header" s!"header decode error {repr err}"
    acc ++ [c1, c2]) []
  let lookupBytes := encodeRequest (canonRequest 102 12 1011 1012 1013 opcodeLookup
    (name.size + 1) 2 (RequestBody.lookup name))
  let lookupCase : CheckCase :=
    match decodeRequest lookupBytes with
    | .ok { body := .lookup decodedName, .. } =>
      checkEq "lookup name excludes terminal NUL" name.toList decodedName.toList
    | .ok _ => failCase "lookup name excludes terminal NUL" "decoded body was not lookup"
    | .error err => failCase "lookup name excludes terminal NUL" s!"decode error {repr err}"
  let unknownHeader : InHeader :=
    { len := UInt32.ofNat inHeaderSize, opcode := 99, unique := 901, nodeid := 33,
      uid := 1, gid := 2, pid := 3, totalExtlen := 0, padding := 0 }
  let unknownFrame := encodeInHeader unknownHeader
  let unknownFrameCase : CheckCase :=
    match decodeRequest unknownFrame with
    | .ok request =>
      checkEq "header frame opcode 99 decodes unknown" (RequestBody.unknown 99) request.body
    | .error err => failCase "header frame opcode 99 decodes unknown" s!"decode error {repr err}"
  { name := "FS1", cases := roundtripCases ++ [lookupCase, unknownFrameCase] }

-- FS2 -------------------------------------------------------------------------------------------

def fs2Group : CheckGroup :=
  let unique : UInt64 := 424242
  let dataBytes := bytesOf [1, 2, 3, 250]
  let directoryPayload :=
    sampleDirents.foldl (fun acc d => acc.append (encodeDirent d)) (ByteArray.mk #[])
  let successReplies : List (String × Reply × ByteArray) :=
    [ ("empty", Reply.empty, ByteArray.mk #[])
    , ("data", Reply.data dataBytes, dataBytes)
    , ("init", Reply.init sampleInitOut, encodeInitOut sampleInitOut)
    , ("statfs", Reply.statfs sampleStatfsOut, encodeStatfsOut sampleStatfsOut)
    , ("attr", Reply.attr sampleAttrOut, encodeAttrOut sampleAttrOut)
    , ("open", Reply.open sampleOpenOut, encodeOpenOut sampleOpenOut)
    , ("entry", Reply.entry sampleEntryOut, encodeEntryOut sampleEntryOut)
    , ("directory", Reply.directory sampleDirents, directoryPayload)
    ]
  let successCases := successReplies.foldl (fun acc (label, reply, expectedPayload) =>
    let bytes := encodeReply unique (okReply reply)
    let expectedLen := outHeaderSize + expectedPayload.size
    let expectedHeader : OutHeader :=
      { len := UInt32.ofNat expectedLen, error := 0, unique := unique }
    let headerCase : CheckCase :=
      match decodeOutHeader bytes 0 with
      | .ok header => checkEq s!"{label} out-header" expectedHeader header
      | .error err => failCase s!"{label} out-header" s!"decode error {repr err}"
    let payloadCase : CheckCase :=
      checkEq s!"{label} payload" expectedPayload.toList
        (bytes.extract outHeaderSize bytes.size).toList
    acc ++ [headerCase, payloadCase]) []
  let errnos : List Errno := [.perm, .noent, .again, .inval, .nosys, .proto]
  let errorCases := errnos.foldl (fun acc errno =>
    let bytes := encodeReply unique (errReply errno)
    let noPayloadCase := checkEq s!"{repr errno} no payload" outHeaderSize bytes.size
    let headerCase : CheckCase :=
      match decodeOutHeader bytes 0 with
      | .ok header =>
        let expected : OutHeader :=
          { len := UInt32.ofNat outHeaderSize, error := errno.toInt32, unique := unique }
        checkEq s!"{repr errno} out-header" expected header
      | .error err => failCase s!"{repr errno} out-header" s!"decode error {repr err}"
    acc ++ [noPayloadCase, headerCase]) []
  let errnoCodeCases : List CheckCase :=
    [ checkEq "errno noent" (-2 : Int32) Errno.noent.toInt32
    , checkEq "errno again" (-11 : Int32) Errno.again.toInt32
    , checkEq "errno inval" (-22 : Int32) Errno.inval.toInt32
    , checkEq "errno nosys" (-38 : Int32) Errno.nosys.toInt32
    , checkEq "errno proto" (-71 : Int32) Errno.proto.toInt32
    ]
  { name := "FS2", cases := successCases ++ errorCases ++ errnoCodeCases }

-- FS3 -------------------------------------------------------------------------------------------

def checkMalformed (label : String) (result : Except DecodeError α) : CheckCase :=
  match result with
  | .error (.malformed _) => { label, passed := true, detail := "" }
  | .error (.truncated needed available) =>
    failCase label s!"expected malformed, observed truncated needed={needed} available={available}"
  | .ok _ => failCase label "expected malformed, observed ok"

def checkTruncatedAt (label : String) (expectedNeeded expectedAvailable : Nat)
    (result : Except DecodeError α) : CheckCase :=
  match result with
  | .error (.truncated needed available) =>
    if needed == expectedNeeded && available == expectedAvailable then
      { label, passed := true, detail := "" }
    else
      failCase label
        (s!"expected truncated needed={expectedNeeded} available={expectedAvailable}, " ++
         s!"observed needed={needed} available={available}")
  | .error (.malformed reason) =>
    failCase label s!"expected truncated, observed malformed ({reason})"
  | .ok _ => failCase label "expected truncated, observed ok"

def fs3Group : CheckGroup :=
  let lenMismatch := frameOf opcodeGetattr 301 (encodeGetattrIn sampleGetattrIn)
    (declaredLen := some (inHeaderSize + getattrInSize + 1))
  let shortBodyFrame := frameOf opcodeGetattr 302 (bytesOf [1, 2, 3, 4])
  let lookupNoNul := frameOf opcodeLookup 303 (bytesOf [97, 98, 99])
  let lookupEmpty := frameOf opcodeLookup 304 (bytesOf [0])
  let lookupTrailing := frameOf opcodeLookup 305 (bytesOf [97, 98, 0, 120])
  let twoEntries :=
    (encodeBatchForgetIn { count := 1, dummy := 0 }
      |>.append (encodeForgetOne { nodeid := 1, nlookup := 2 })).append
      (encodeForgetOne { nodeid := 3, nlookup := 4 })
  let batchCountSmall := frameOf opcodeBatchForget 306 twoEntries
  let threeEntriesBody :=
    (encodeBatchForgetIn { count := 3, dummy := 0 }
      |>.append (encodeForgetOne { nodeid := 1, nlookup := 2 })).append
      (encodeForgetOne { nodeid := 3, nlookup := 4 })
  let batchCountLarge := frameOf opcodeBatchForget 307 threeEntriesBody
  let cases : List CheckCase :=
    [ let result := decodeRequest lenMismatch
      checkMalformed "header len mismatch" result
    , let result := decodeRequest shortBodyFrame
      checkTruncatedAt "short fixed body" (inHeaderSize + getattrInSize)
        shortBodyFrame.size result
    , let result := decodeRequest lookupNoNul
      checkMalformed "lookup missing NUL" result
    , let result := decodeRequest lookupEmpty
      checkMalformed "lookup empty name" result
    , let result := decodeRequest lookupTrailing
      checkMalformed "lookup trailing bytes" result
    , let result := decodeRequest batchCountSmall
      checkMalformed "batchForget count smaller than entries" result
    , let result := decodeRequest batchCountLarge
      checkTruncatedAt "batchForget count larger than entries"
        (inHeaderSize + batchForgetInSize + 3 * 16) batchCountLarge.size result
    ]
  { name := "FS3", cases }

-- FS4 -------------------------------------------------------------------------------------------

def fs4Config : Config :=
  { maxWrite := 65536, maxReadahead := 4096, maxPages := 16, maxBackground := 6,
    congestionThreshold := 5, timeGran := 1000000000, supportedFlags := 0x00000003,
    supportedFlags2 := 0x0000000c }

def fs4Group : CheckGroup :=
  let unique : UInt64 := 401
  let kernelInit : InitIn :=
    { major := 7, minor := 50, maxReadahead := 8192, flags := 0x00000007, flags2 := 0x0000001c }
  let cfg := fs4Config
  let expectedOut : InitOut :=
    { major := 7
      minor := min kernelInit.minor kernelMinorVersion
      maxReadahead := min kernelInit.maxReadahead cfg.maxReadahead
      flags := kernelInit.flags &&& cfg.supportedFlags
      maxBackground := cfg.maxBackground
      congestionThreshold := cfg.congestionThreshold
      maxWrite := cfg.maxWrite
      timeGran := cfg.timeGran
      maxPages := cfg.maxPages
      mapAlignment := 0
      flags2 := kernelInit.flags2 &&& cfg.supportedFlags2
      maxStackDepth := 0
      requestTimeout := 0 }
  let state0 := Session.init cfg
  let bytes := encodeRequest (mkRequest unique 0 (RequestBody.init kernelInit))
  let result := Session.onMessage state0 bytes
  let expectedActions : List Action :=
    [ Action.reply unique (okReply (Reply.init expectedOut)) ]
  let cases : List CheckCase :=
    [ checkEq "INIT reply action" expectedActions result.actions
    , checkEq "INIT major is 7" (7 : UInt32) expectedOut.major
    , checkEq "INIT phase initialized" Phase.initialized (Session.phase result.state)
    , checkEq "INIT no pending uniques" ([] : List UInt64)
        (Session.pendingUniques result.state)
    ]
  { name := "FS4", cases }

-- FS5 -------------------------------------------------------------------------------------------

def fs5Group : CheckGroup :=
  let unique : UInt64 := 501
  let kernelInit : InitIn := { sampleInitIn with major := 6 }
  let bytes := encodeRequest (mkRequest unique 0 (RequestBody.init kernelInit))
  let result := Session.onMessage (Session.init {}) bytes
  let expectedActions : List Action := [ Action.reply unique (errReply .proto) ]
  { name := "FS5"
    cases :=
      [ checkEq "unsupported major reply" expectedActions result.actions
      , checkEq "unsupported major phase uninitialized" Phase.uninitialized
          (Session.phase result.state)
      , checkEq "unsupported major pending empty" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ] }

-- FS6 -------------------------------------------------------------------------------------------

def fs6Group : CheckGroup :=
  let unique : UInt64 := 601
  let bytes := encodeRequest (mkRequest unique 7 (RequestBody.getattr sampleGetattrIn))
  let result := Session.onMessage (Session.init {}) bytes
  let expectedActions : List Action := [ Action.reply unique (errReply .io) ]
  { name := "FS6"
    cases :=
      [ checkEq "pre-INIT request reply" expectedActions result.actions
      , checkEq "pre-INIT phase uninitialized" Phase.uninitialized
          (Session.phase result.state)
      , checkEq "pre-INIT pending empty" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ] }

-- FS7 -------------------------------------------------------------------------------------------

def fs7Group : CheckGroup :=
  let state0 := initializedState {}
  let unique2 : UInt64 := 702
  let secondInit : InitIn :=
    { major := 7, minor := 40, maxReadahead := 1234, flags := 1, flags2 := 2 }
  let bytes := encodeRequest (mkRequest unique2 0 (RequestBody.init secondInit))
  let result := Session.onMessage state0 bytes
  let expectedActions : List Action := [ Action.reply unique2 (errReply .io) ]
  { name := "FS7"
    cases :=
      [ checkEq "second INIT reply" expectedActions result.actions
      , checkEq "second INIT phase initialized" Phase.initialized
          (Session.phase result.state)
      , checkEq "second INIT pending unchanged"
          (Session.pendingUniques state0) (Session.pendingUniques result.state)
      , checkEq "second INIT configuration unchanged" state0.config result.state.config
      ] }

-- FS8 -------------------------------------------------------------------------------------------

def stepDispatchCases (st : State) (pending : List UInt64)
    (ops : List (String × UInt64 × UInt64 × RequestBody))
    (acc : List CheckCase) : List CheckCase :=
  match ops with
  | [] => acc
  | (label, unique, nodeid, body) :: rest =>
    let bytes := encodeRequest (mkRequest unique nodeid body)
    let expectedReq := decodedOf bytes
    let result := Session.onMessage st bytes
    let newPending := pending ++ [unique]
    let c1 := checkEq s!"{label} dispatch" ([Action.dispatch expectedReq] : List Action)
      result.actions
    let c2 := checkEq s!"{label} pending" newPending (Session.pendingUniques result.state)
    let c3 := checkEq s!"{label} phase" Phase.initialized (Session.phase result.state)
    stepDispatchCases result.state newPending rest (acc ++ [c1, c2, c3])

def fs8Group : CheckGroup :=
  let ops : List (String × UInt64 × UInt64 × RequestBody) :=
    [ ("lookup", 811, 11, RequestBody.lookup "entry".toUTF8)
    , ("getattr", 812, 12, RequestBody.getattr sampleGetattrIn)
    , ("access", 820, 20, RequestBody.access sampleAccessIn)
    , ("open", 813, 13, RequestBody.open sampleOpenIn)
    , ("read", 814, 14, RequestBody.read sampleReadIn)
    , ("release", 815, 15, RequestBody.release sampleReleaseIn)
    , ("opendir", 816, 16, RequestBody.opendir sampleOpenIn)
    , ("readdir", 817, 17, RequestBody.readdir sampleReadIn)
    , ("releasedir", 818, 18, RequestBody.releasedir sampleReleaseIn)
    , ("statfs", 819, 19, RequestBody.statfs)
    ]
  { name := "FS8", cases := stepDispatchCases (initializedState {}) [] ops [] }

-- FS9 -------------------------------------------------------------------------------------------

def fs9Group : CheckGroup :=
  let unique : UInt64 := 911
  let st0 := initializedState {}
  let firstBytes := encodeRequest (mkRequest unique 21 (RequestBody.getattr sampleGetattrIn))
  let first := Session.onMessage st0 firstBytes
  let secondBytes := encodeRequest (mkRequest unique 22 (RequestBody.lookup "x".toUTF8))
  let second := Session.onMessage first.state secondBytes
  let setupCase := checkEq "first request pending" [unique] (Session.pendingUniques first.state)
  let cases : List CheckCase :=
    [ setupCase
    , checkEq "duplicate unique reply"
        ([Action.reply unique (errReply .inval)] : List Action) second.actions
    , checkEq "duplicate unique pending" [unique] (Session.pendingUniques second.state)
    ]
  { name := "FS9", cases }

-- FS10 ------------------------------------------------------------------------------------------

def fs10Group : CheckGroup :=
  let unique : UInt64 := 1011
  let settled : UInt64 := 9999
  let st0 := initializedState {}
  let dispatchBytes := encodeRequest (mkRequest unique 31 (RequestBody.getattr sampleGetattrIn))
  let st1 := (Session.onMessage st0 dispatchBytes).state
  let typedResult : Except Errno Reply := okReply (Reply.data (bytesOf [4, 5, 6]))
  let first := Session.onReply st1 unique typedResult
  let second := Session.onReply first.state unique (okReply Reply.empty)
  let third := Session.onReply second.state settled (errReply .noent)
  let cases : List CheckCase :=
    [ checkEq "pending reply action" ([Action.reply unique typedResult] : List Action)
        first.actions
    , checkEq "pending reply removes unique" ([] : List UInt64)
        (Session.pendingUniques first.state)
    , checkEq "settled unique emits nothing" ([] : List Action) second.actions
    , checkEq "settled unique phase unchanged" (Session.phase first.state)
        (Session.phase second.state)
    , checkEq "settled unique pending unchanged" (Session.pendingUniques first.state)
        (Session.pendingUniques second.state)
    , checkEq "unknown unique emits nothing" ([] : List Action) third.actions
    , checkEq "unknown unique phase unchanged" (Session.phase second.state)
        (Session.phase third.state)
    , checkEq "unknown unique pending unchanged" (Session.pendingUniques second.state)
        (Session.pendingUniques third.state)
    ]
  { name := "FS10", cases }

-- FS11 ------------------------------------------------------------------------------------------

def fs11Group : CheckGroup :=
  let unique : UInt64 := 1111
  let st0 := initializedState {}
  let bytes := encodeRequest (mkRequest unique 41 (RequestBody.unknown 99))
  let result := Session.onMessage st0 bytes
  { name := "FS11"
    cases :=
      [ checkEq "unknown opcode reply"
          ([Action.reply unique (errReply .nosys)] : List Action) result.actions
      , checkEq "unknown opcode phase initialized" Phase.initialized
          (Session.phase result.state)
      , checkEq "unknown opcode pending unchanged" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ] }

-- FS12 ------------------------------------------------------------------------------------------

def fs12Group : CheckGroup :=
  let unique : UInt64 := 1211
  let st0 := initializedState {}
  let bytes := frameOf opcodeLookup unique (bytesOf [97, 98, 99])
  let result := Session.onMessage st0 bytes
  { name := "FS12"
    cases :=
      [ checkEq "malformed body reply"
          ([Action.reply unique (errReply .inval)] : List Action) result.actions
      , checkEq "malformed body phase initialized" Phase.initialized
          (Session.phase result.state)
      , checkEq "malformed body pending unchanged" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ] }

-- FS13 ------------------------------------------------------------------------------------------

def fs13Group : CheckGroup :=
  let st0 := initializedState {}
  let shortBytes := ByteArray.mk (Array.replicate 20 (0 : UInt8))
  let result := Session.onMessage st0 shortBytes
  { name := "FS13"
    cases :=
      [ checkEq "short header actions empty" ([] : List Action) result.actions
      , checkEq "short header phase unchanged" (Session.phase st0)
          (Session.phase result.state)
      , checkEq "short header pending unchanged" (Session.pendingUniques st0)
          (Session.pendingUniques result.state)
      ] }

-- FS14 ------------------------------------------------------------------------------------------

def fs14Group : CheckGroup :=
  let unique : UInt64 := 1411
  let nodeid : UInt64 := 4242
  let nlookup : UInt64 := 7
  let st0 := initializedState {}
  let bytes := encodeRequest (mkRequest unique nodeid (RequestBody.forget { nlookup }))
  let result := Session.onMessage st0 bytes
  let derivedCases : List CheckCase :=
    match decodeRequest bytes with
    | .ok { header, body := .forget forget } =>
      [ checkEq "forget nodeid fixture" nodeid header.nodeid
      , checkEq "forget nlookup fixture" nlookup forget.nlookup
      , checkEq "forget action" ([Action.forget header.nodeid forget.nlookup] : List Action)
          result.actions
      ]
    | _ => [ failCase "forget frame decode" "frame did not decode to a forget request" ]
  let cases : List CheckCase :=
    derivedCases ++
      [ checkEq "forget phase unchanged" Phase.initialized (Session.phase result.state)
      , checkEq "forget pending unchanged" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ]
  { name := "FS14", cases }

-- FS15 ------------------------------------------------------------------------------------------

def fs15Group : CheckGroup :=
  let unique : UInt64 := 1511
  let st0 := initializedState {}
  let bytes := encodeRequest (mkRequest unique 51
    (RequestBody.batchForget sampleBatchIn sampleForgetOnes))
  let result := Session.onMessage st0 bytes
  let derivedCases : List CheckCase :=
    match decodeRequest bytes with
    | .ok { body := .batchForget _ items, .. } =>
      [ checkEq "batchForget items fixture" sampleForgetOnes items
      , checkEq "batchForget action" ([Action.batchForget items] : List Action)
          result.actions
      ]
    | _ => [ failCase "batchForget frame decode" "frame did not decode to a batch forget" ]
  let cases : List CheckCase :=
    derivedCases ++
      [ checkEq "batchForget phase unchanged" Phase.initialized
          (Session.phase result.state)
      , checkEq "batchForget pending unchanged" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ]
  { name := "FS15", cases }

-- FS16 ------------------------------------------------------------------------------------------

def fs16Group : CheckGroup :=
  let target : UInt64 := 1611
  let interruptUnique : UInt64 := 1612
  let st0 := initializedState {}
  let interceptReq := mkRequest target 61 (RequestBody.getattr sampleGetattrIn)
  let st1 := (Session.onMessage st0 (encodeRequest interceptReq)).state
  let bytes := encodeRequest
    (mkRequest interruptUnique 61 (RequestBody.interrupt { unique := target }))
  let result := Session.onMessage st1 bytes
  let derivedCases : List CheckCase :=
    match decodeRequest bytes with
    | .ok { body := .interrupt interrupt, .. } =>
      [ checkEq "interrupt target fixture" target interrupt.unique
      , checkEq "interrupt action" ([Action.interrupt interrupt.unique] : List Action)
          result.actions
      ]
    | _ => [ failCase "interrupt frame decode" "frame did not decode to an interrupt" ]
  let cases : List CheckCase :=
    [ checkEq "pending before interrupt" [target] (Session.pendingUniques st1) ] ++
    derivedCases ++
      [ checkEq "interrupt keeps target pending" [target]
          (Session.pendingUniques result.state)
      , checkEq "interrupt phase unchanged" Phase.initialized
          (Session.phase result.state)
      ]
  { name := "FS16", cases }

-- FS17 ------------------------------------------------------------------------------------------

def interruptMissCases (label : String) (st : State) (interruptUnique target : UInt64) :
    List CheckCase :=
  let bytes := encodeRequest
    (mkRequest interruptUnique 71 (RequestBody.interrupt { unique := target }))
  let result := Session.onMessage st bytes
  match decodeRequest bytes with
  | .ok { header, body := .interrupt _ } =>
    [ checkEq s!"{label} reply"
        ([Action.reply header.unique (errReply .again)] : List Action) result.actions
    , checkEq s!"{label} phase unchanged" (Session.phase st) (Session.phase result.state)
    , checkEq s!"{label} pending unchanged" (Session.pendingUniques st)
        (Session.pendingUniques result.state)
    ]
  | _ => [ failCase s!"{label} interrupt decode" "frame did not decode to an interrupt" ]

def fs17Group : CheckGroup :=
  let st0 := initializedState {}
  let neverDispatchedCases := interruptMissCases "absent target" st0 1711 9876
  let settledTarget : UInt64 := 1712
  let settledSt1 :=
    (Session.onMessage st0 (encodeRequest (mkRequest settledTarget 72
      (RequestBody.getattr sampleGetattrIn)))).state
  let settledResult := Session.onReply settledSt1 settledTarget (okReply Reply.empty)
  let settledCases :=
    [ checkEq "settled target pending empty" ([] : List UInt64)
        (Session.pendingUniques settledResult.state) ] ++
    interruptMissCases "settled target" settledResult.state 1713 settledTarget
  { name := "FS17", cases := neverDispatchedCases ++ settledCases }

-- FS18 ------------------------------------------------------------------------------------------

def fs18Group : CheckGroup :=
  let unique1 : UInt64 := 1811
  let unique2 : UInt64 := 1812
  let destroyUnique : UInt64 := 1813
  let st0 := initializedState {}
  let st1 := (Session.onMessage st0
    (encodeRequest (mkRequest unique1 81 (RequestBody.getattr sampleGetattrIn)))).state
  let st2 := (Session.onMessage st1
    (encodeRequest (mkRequest unique2 82 (RequestBody.statfs)))).state
  let bytes := encodeRequest (mkRequest destroyUnique 0 RequestBody.destroy)
  let result := Session.onMessage st2 bytes
  let expectedActions : List Action :=
    [ Action.reply destroyUnique (okReply Reply.empty), Action.close ]
  { name := "FS18"
    cases :=
      [ checkEq "destroy setup pending" [unique1, unique2] (Session.pendingUniques st2)
      , checkEq "destroy actions" expectedActions result.actions
      , checkEq "destroy clears pending" ([] : List UInt64)
          (Session.pendingUniques result.state)
      , checkEq "destroy phase destroyed" Phase.destroyed (Session.phase result.state)
      ] }

-- FS19 ------------------------------------------------------------------------------------------

def fs19Group : CheckGroup :=
  let pendingUnique : UInt64 := 1911
  let destroyUnique : UInt64 := 1912
  let msgUnique : UInt64 := 1913
  let st0 := initializedState {}
  let st1 := (Session.onMessage st0
    (encodeRequest (mkRequest pendingUnique 91 (RequestBody.getattr sampleGetattrIn)))).state
  let destroyResult := Session.onMessage st1
    (encodeRequest (mkRequest destroyUnique 0 RequestBody.destroy))
  let destroyed := destroyResult.state
  let msgResult := Session.onMessage destroyed
    (encodeRequest (mkRequest msgUnique 92 (RequestBody.getattr sampleGetattrIn)))
  let replyResult := Session.onReply destroyed pendingUnique (okReply Reply.empty)
  let arbitraryResult := Session.onReply destroyed 8888 (errReply .noent)
  let setupCase := checkEq "destroyed setup phase" Phase.destroyed (Session.phase destroyed)
  { name := "FS19"
    cases :=
      [ setupCase
      , checkEq "destroyed message actions empty" ([] : List Action) msgResult.actions
      , checkEq "destroyed message phase" Phase.destroyed (Session.phase msgResult.state)
      , checkEq "destroyed message pending empty" ([] : List UInt64)
          (Session.pendingUniques msgResult.state)
      , checkEq "destroyed pending reply actions empty" ([] : List Action)
          replyResult.actions
      , checkEq "destroyed pending reply phase" Phase.destroyed
          (Session.phase replyResult.state)
      , checkEq "destroyed pending reply pending empty" ([] : List UInt64)
          (Session.pendingUniques replyResult.state)
      , checkEq "destroyed arbitrary reply actions empty" ([] : List Action)
          arbitraryResult.actions
      , checkEq "destroyed arbitrary reply phase" Phase.destroyed
          (Session.phase arbitraryResult.state)
      , checkEq "destroyed arbitrary reply pending empty" ([] : List UInt64)
          (Session.pendingUniques arbitraryResult.state)
      ] }

-- FS20 ------------------------------------------------------------------------------------------

def hasDispatch (actions : List Action) : Bool :=
  actions.any fun a =>
    match a with
    | .dispatch _ => true
    | _ => false

def hasReply (actions : List Action) : Bool :=
  actions.any fun a =>
    match a with
    | .reply _ _ => true
    | _ => false

def fs20Group : CheckGroup :=
  let unique : UInt64 := 2011
  let nodeid : UInt64 := 201
  let st0 := initializedState {}
  let accessBytes := encodeRequest (mkRequest unique nodeid (RequestBody.access sampleAccessIn))
  let decodedAccessRequest := canonRequest unique nodeid 1000 1000 4321 opcodeAccess
    accessInSize 0 (RequestBody.access sampleAccessIn)
  let decodeCase : CheckCase :=
    match decodeRequest accessBytes with
    | .ok request => checkEq "ACCESS decoded request" decodedAccessRequest request
    | .error err => failCase "ACCESS decoded request" s!"decode error {repr err}"
  let first := Session.onMessage st0 accessBytes
  let dupBytes := encodeRequest
    (mkRequest unique 202 (RequestBody.access { mask := 0xdeadbeef, padding := 0x12345678 }))
  let second := Session.onMessage first.state dupBytes
  let replied := Session.onReply second.state unique (okReply Reply.empty)
  let emptyReplyBytes := encodeReply unique (okReply Reply.empty)
  let replyHeaderCase : CheckCase :=
    match decodeOutHeader emptyReplyBytes 0 with
    | .ok header =>
      checkEq "ACCESS empty reply out header"
        { len := UInt32.ofNat outHeaderSize, error := 0, unique } header
    | .error err => failCase "ACCESS empty reply out header" s!"decode error {repr err}"
  { name := "FS20"
    cases :=
      [ decodeCase
      , checkEq "ACCESS first actions" ([Action.dispatch decodedAccessRequest] : List Action)
          first.actions
      , checkBool "ACCESS first no reply" (!hasReply first.actions)
      , checkEq "ACCESS first pending" [unique] (Session.pendingUniques first.state)
      , checkEq "ACCESS first phase" Phase.initialized (Session.phase first.state)
      , checkEq "ACCESS duplicate actions"
          ([Action.reply unique (.error .inval)] : List Action) second.actions
      , checkBool "ACCESS duplicate no dispatch" (!hasDispatch second.actions)
      , checkEq "ACCESS duplicate pending" [unique] (Session.pendingUniques second.state)
      , checkEq "ACCESS duplicate phase" Phase.initialized (Session.phase second.state)
      , checkEq "ACCESS onReply actions"
          ([Action.reply unique (okReply Reply.empty)] : List Action) replied.actions
      , checkEq "ACCESS onReply pending" ([] : List UInt64)
          (Session.pendingUniques replied.state)
      , checkEq "ACCESS onReply phase" Phase.initialized (Session.phase replied.state)
      , checkEq "ACCESS empty reply length" outHeaderSize emptyReplyBytes.size
      , replyHeaderCase
      , checkEq "ACCESS empty reply payload empty" ([] : List UInt8)
          (emptyReplyBytes.extract outHeaderSize emptyReplyBytes.size).toList
      ] }

-- FS21 ------------------------------------------------------------------------------------------

def fs21Group : CheckGroup :=
  let unique : UInt64 := 2111
  let cfg : Config := { supportedFlags2 := passthroughFlags2 ||| 0x4, maxStackDepth := 8 }
  let kernelInit : InitIn :=
    { major := 7, minor := 50, maxReadahead := 8192, flags := 0x7, flags2 := 0x34 }
  let expectedFlags2 := kernelInit.flags2 &&& cfg.supportedFlags2
  let expectedOut : InitOut :=
    { major := 7
      minor := min kernelInit.minor kernelMinorVersion
      maxReadahead := min kernelInit.maxReadahead cfg.maxReadahead
      flags := kernelInit.flags &&& cfg.supportedFlags
      maxBackground := cfg.maxBackground
      congestionThreshold := cfg.congestionThreshold
      maxWrite := cfg.maxWrite
      timeGran := cfg.timeGran
      maxPages := cfg.maxPages
      mapAlignment := 0
      flags2 := expectedFlags2
      maxStackDepth := cfg.maxStackDepth
      requestTimeout := 0 }
  let result := Session.onMessage (Session.init cfg)
    (encodeRequest (mkRequest unique 0 (RequestBody.init kernelInit)))
  let expectedActions : List Action :=
    [ Action.reply unique (okReply (Reply.init expectedOut)) ]
  let observedOutCases : List CheckCase :=
    match result.actions with
    | [Action.reply u (.ok (.init out))] =>
      [ checkEq "INIT configured replied unique" unique u
      , checkEq "INIT configured flags2 intersection" expectedFlags2 out.flags2
      , checkEq "INIT configured maxStackDepth carry" cfg.maxStackDepth out.maxStackDepth
      ]
    | _ => [ failCase "INIT configured reply shape" s!"observed {repr result.actions}" ]
  let unique2 : UInt64 := 2112
  let defaultCfg : Config := {}
  let defaultKernelInit : InitIn :=
    { major := 7, minor := 50, maxReadahead := 8192, flags := 0x7, flags2 := 0x34 }
  let defaultExpectedOut : InitOut :=
    { major := 7
      minor := min defaultKernelInit.minor kernelMinorVersion
      maxReadahead := min defaultKernelInit.maxReadahead defaultCfg.maxReadahead
      flags := defaultKernelInit.flags &&& defaultCfg.supportedFlags
      maxBackground := defaultCfg.maxBackground
      congestionThreshold := defaultCfg.congestionThreshold
      maxWrite := defaultCfg.maxWrite
      timeGran := defaultCfg.timeGran
      maxPages := defaultCfg.maxPages
      mapAlignment := 0
      flags2 := defaultKernelInit.flags2 &&& defaultCfg.supportedFlags2
      maxStackDepth := defaultCfg.maxStackDepth
      requestTimeout := 0 }
  let defaultResult := Session.onMessage (Session.init defaultCfg)
    (encodeRequest (mkRequest unique2 0 (RequestBody.init defaultKernelInit)))
  let defaultExpectedActions : List Action :=
    [ Action.reply unique2 (okReply (Reply.init defaultExpectedOut)) ]
  let defaultObservedCases : List CheckCase :=
    match defaultResult.actions with
    | [Action.reply u (.ok (.init out))] =>
      [ checkEq "INIT default replied unique" unique2 u
      , checkEq "INIT default flags2 intersection" (0 : UInt32) out.flags2
      , checkEq "INIT default maxStackDepth carry" (0 : UInt32) out.maxStackDepth
      ]
    | _ => [ failCase "INIT default reply shape" s!"observed {repr defaultResult.actions}" ]
  { name := "FS21"
    cases :=
      [ checkEq "INIT configured intersection value" (0x24 : UInt32) expectedFlags2
      , checkEq "INIT configured reply action" expectedActions result.actions
      , checkEq "INIT configured phase initialized" Phase.initialized
          (Session.phase result.state)
      , checkEq "INIT configured pending empty" ([] : List UInt64)
          (Session.pendingUniques result.state)
      ] ++ observedOutCases ++
      [ checkEq "INIT default reply action" defaultExpectedActions defaultResult.actions
      , checkEq "INIT default phase initialized" Phase.initialized
          (Session.phase defaultResult.state)
      , checkEq "INIT default pending empty" ([] : List UInt64)
          (Session.pendingUniques defaultResult.state)
      ] ++ defaultObservedCases }

-- FS22 ------------------------------------------------------------------------------------------

def fs22Group : CheckGroup :=
  let st0 := initializedState {}
  let uniqueShort : UInt64 := 2211
  let uniqueLong : UInt64 := 2212
  let shortBody := ByteArray.mk (Array.replicate 7 (0 : UInt8))
  let longBody := ByteArray.mk (Array.replicate 9 (0 : UInt8))
  let shortFrame := frameOf opcodeAccess uniqueShort shortBody
  let longFrame := frameOf opcodeAccess uniqueLong longBody
  let shortDecoded := decodeRequest shortFrame
  let longDecoded := decodeRequest longFrame
  let shortResult := Session.onMessage st0 shortFrame
  let longResult := Session.onMessage st0 longFrame
  { name := "FS22"
    cases :=
      [ checkTruncatedAt "ACCESS short body truncated" (inHeaderSize + accessInSize)
          shortFrame.size shortDecoded
      , checkMalformed "ACCESS overlong body malformed" longDecoded
      , checkEq "ACCESS short body reply actions"
          ([Action.reply uniqueShort (.error .inval)] : List Action) shortResult.actions
      , checkBool "ACCESS short body no dispatch" (!hasDispatch shortResult.actions)
      , checkEq "ACCESS short body phase initialized" Phase.initialized
          (Session.phase shortResult.state)
      , checkEq "ACCESS short body pending unchanged" (Session.pendingUniques st0)
          (Session.pendingUniques shortResult.state)
      , checkEq "ACCESS overlong body reply actions"
          ([Action.reply uniqueLong (.error .inval)] : List Action) longResult.actions
      , checkBool "ACCESS overlong body no dispatch" (!hasDispatch longResult.actions)
      , checkEq "ACCESS overlong body phase initialized" Phase.initialized
          (Session.phase longResult.state)
      , checkEq "ACCESS overlong body pending unchanged" (Session.pendingUniques st0)
          (Session.pendingUniques longResult.state)
      ] }

-- NN notifications ------------------------------------------------------------------------------

def notificationGroup : CheckGroup :=
  let stInit := initializedState {}
  let initMinor (kernelMinor : UInt32) : State :=
    let root : InitIn := { sampleInitIn with minor := kernelMinor }
    (Session.onMessage (Session.init {})
      (encodeRequest (mkRequest 1 0 (RequestBody.init root)))).state
  let st11 := initMinor 11
  let stUninit := Session.init {}
  let stDestroyed :=
    (Session.onMessage stInit
      (encodeRequest (mkRequest 2 0 RequestBody.destroy))).state
  let entryInvalidation : Invalidation := .entry 7 "name".toUTF8
  let inodeInvalidation : Invalidation := .inode 9 4 16
  let entryFrame := Session.notificationFrame stInit entryInvalidation
  let inodeFrame := Session.notificationFrame stInit inodeInvalidation
  let frameHeaderCase (label : String) (frame : Except NotificationError ByteArray)
      (code : UInt32) (payloadSize : Nat) : CheckCase :=
    match frame with
    | .ok bytes =>
      match decodeOutHeader bytes 0 with
      | .ok header =>
        checkEq label
          ({ len := UInt32.ofNat (outHeaderSize + payloadSize)
             error := Int32.ofUInt32 code, unique := 0 } : OutHeader)
          header
      | .error err => failCase label s!"header decode error {repr err}"
    | .error err => failCase label s!"notification error {repr err}"
  let decodedCase (label : String) (frame : Except NotificationError ByteArray)
      (expected : Invalidation) : CheckCase :=
    match frame with
    | .ok bytes => checkEq label (Except.ok expected) (decodeNotification bytes)
    | .error err => failCase label s!"notification error {repr err}"
  let getattrBytes := encodeRequest (mkRequest 5 6 (RequestBody.getattr sampleGetattrIn))
  let controlStep := Session.onMessage stInit getattrBytes
  let notifiedStep :=
    let _ := Session.notificationFrame stInit entryInvalidation
    Session.onMessage stInit getattrBytes
  { name := "NN"
    cases :=
      [ checkBool "notificationsNegotiated initialized minor 45"
          (Session.notificationsNegotiated stInit)
      , checkBool "notificationsNegotiated uninitialized"
          (!Session.notificationsNegotiated stUninit)
      , checkBool "notificationsNegotiated minor 11"
          (!Session.notificationsNegotiated st11)
      , checkBool "notificationsNegotiated destroyed"
          (!Session.notificationsNegotiated stDestroyed)
      , checkExceptByteEq "notification uninitialized unavailable"
          (Except.error NotificationError.unavailable : Except NotificationError ByteArray)
          (Session.notificationFrame stUninit entryInvalidation)
      , checkExceptByteEq "notification destroyed unavailable"
          (Except.error NotificationError.unavailable : Except NotificationError ByteArray)
          (Session.notificationFrame stDestroyed entryInvalidation)
      , checkExceptByteEq "notification minor 11 protocolUnsupported"
          (Except.error NotificationError.protocolUnsupported :
            Except NotificationError ByteArray)
          (Session.notificationFrame st11 entryInvalidation)
      , checkEq "notification rejection keeps uninitialized phase" Phase.uninitialized
          (Session.phase stUninit)
      , checkEq "notification rejection keeps initialized phase" Phase.initialized
          (Session.phase stInit)
      , checkEq "notification rejection keeps minor-11 phase" Phase.initialized
          (Session.phase st11)
      , checkEq "notification rejection keeps destroyed phase" Phase.destroyed
          (Session.phase stDestroyed)
      , checkEq "notification rejection keeps pending uniques"
          ([] : List UInt64) (Session.pendingUniques stInit)
      , frameHeaderCase "notification entry frame header" entryFrame
          notifyInvalEntry (invalEntryOutSize + 5)
      , frameHeaderCase "notification inode frame header" inodeFrame
          notifyInvalInode invalInodeOutSize
      , decodedCase "notification entry frame round-trips" entryFrame entryInvalidation
      , decodedCase "notification inode frame round-trips" inodeFrame inodeInvalidation
      , checkExceptByteEq "notification repeated entry frame identical" entryFrame
          (Session.notificationFrame stInit entryInvalidation)
      , checkEq "notification emission keeps phase" Phase.initialized
          (Session.phase stInit)
      , checkEq "notification emission keeps pending uniques"
          ([] : List UInt64) (Session.pendingUniques stInit)
      , checkExceptByteEq "notification invalid parent refused"
          (Except.error (NotificationError.invalid .zeroParent) :
            Except NotificationError ByteArray)
          (Session.notificationFrame stInit (.entry 0 "name".toUTF8))
      , checkExceptByteEq "notification invalid empty name refused"
          (Except.error (NotificationError.invalid .emptyName) :
            Except NotificationError ByteArray)
          (Session.notificationFrame stInit (.entry 7 (ByteArray.mk #[])))
      , checkExceptByteEq "notification invalid ino refused"
          (Except.error (NotificationError.invalid .zeroIno) :
            Except NotificationError ByteArray)
          (Session.notificationFrame stInit (.inode 0 0 0))
      , checkEq "notification emission leaves request dispatch unchanged"
          controlStep.actions notifiedStep.actions
      , checkEq "notification emission leaves request pending unchanged"
          controlStep.state.pending notifiedStep.state.pending
      ] }
-- WS helpers ------------------------------------------------------------------------------------

def wsBodyKnown : RequestBody → Bool
  | .unknown _ => false
  | _ => true

def wsRequest (unique nodeid : UInt64) (body : RequestBody) : Request :=
  { header :=
      { len := 0, opcode := 0, unique, nodeid, uid := 1000, gid := 1001, pid := 1002,
        totalExtlen := 0, padding := 0 }
    body }

def wsFrame (unique nodeid : UInt64) (body : RequestBody) : ByteArray :=
  encodeRequest (wsRequest unique nodeid body)

def wsRawFrame (opcode : UInt32) (unique nodeid : UInt64) (body : ByteArray) : ByteArray :=
  let header := encodeInHeader
    { len := UInt32.ofNat (inHeaderSize + body.size), opcode, unique, nodeid,
      uid := 1000, gid := 1001, pid := 1002, totalExtlen := 0, padding := 0 }
  header.append body

def wsDecoded (bytes : ByteArray) : Request :=
  match decodeRequest bytes with
  | .ok request => request
  | .error _ => wsRequest 0 0 (RequestBody.unknown 0)

def wsWriteIn : WriteIn :=
  { fh := 0x0102030405060708, offset := 0x1112131415161718, size := 0x21222324,
    writeFlags := 0x31323334, lockOwner := 0x4142434445464748, flags := 0x51525354,
    padding := 0x61626364 }

def wsWriteOut : WriteOut := { size := 0x11223344, padding := 0x55667788 }

def wsSetattrIn : SetattrIn :=
  { valid := 0x11223344, padding := 0x55667788, fh := 0x0102030405060708,
    size := 0x1112131415161718, lockOwner := 0x2122232425262728,
    atime := 0x3132333435363738, mtime := 0x4142434445464748,
    ctime := 0x5152535455565758, atimensec := 0x61626364,
    mtimensec := 0x71727374, ctimensec := 0x81828384, mode := 0x91929394,
    unused4 := 0xa1a2a3a4, uid := 0xb1b2b3b4, gid := 0xc1c2c3c4,
    unused5 := 0xd1d2d3d4 }

def wsCreateIn : CreateIn :=
  { flags := 0x11223344, mode := 0x55667788, umask := 0x99aabbcc,
    openFlags := 0xddeeff00 }

def wsMkdirIn : MkdirIn := { mode := 0x11223344, umask := 0x55667788 }

def wsRenameIn : RenameIn := { newdir := 0x0102030405060708 }

def wsRename2In : Rename2In :=
  { newdir := 0x0102030405060708, flags := 0x11223344, padding := 0x55667788 }

def wsFlushIn : FlushIn :=
  { fh := 0x0102030405060708, unused := 0x11223344, padding := 0x55667788,
    lockOwner := 0x2122232425262728 }

def wsFsyncIn : FsyncIn :=
  { fh := 0x0102030405060708, fsyncFlags := 0x11223344, padding := 0x55667788 }

def wsWriteData : ByteArray := bytesOf [0x10, 0x20, 0x30, 0x40, 0x55]

def wsWriteInWithData : WriteIn :=
  { wsWriteIn with size := UInt32.ofNat wsWriteData.size }

def wsInitSecond : InitIn :=
  { major := 7, minor := 40, maxReadahead := 1234, flags := 1, flags2 := 2 }

-- WS1 -------------------------------------------------------------------------------------------

def ws1DispatchCases (st : State) (pending : List UInt64)
    (steps : List (String × UInt64 × UInt64 × RequestBody × RequestBody))
    (acc : List CheckCase) : List CheckCase :=
  match steps with
  | [] => acc
  | (label, unique, nodeid, body, expectedBody) :: rest =>
    let frame := wsFrame unique nodeid body
    let decoded := wsDecoded frame
    let result := Session.onMessage st frame
    let newPending := pending ++ [unique]
    let dispatched : Request :=
      match result.actions with
      | [Action.dispatch request] => request
      | _ => wsRequest 0 0 (RequestBody.unknown 0)
    let cAction := checkEq s!"{label} dispatch action"
      ([Action.dispatch decoded] : List Action) result.actions
    let cHeader : CheckCase :=
      match decodeInHeader frame with
      | .ok frameHeader =>
        checkEq s!"{label} dispatched header equals frame header" frameHeader dispatched.header
      | .error err => failCase s!"{label} dispatched header equals frame header" s!"decode error {repr err}"
    let cDecoded := checkEq s!"{label} dispatched request equals decoded request"
      decoded dispatched
    let cKnown := checkBool s!"{label} dispatched body not unknown" (wsBodyKnown dispatched.body)
    let cTyped := checkEq s!"{label} typed body sample" expectedBody dispatched.body
    let cPending := checkEq s!"{label} pending after step" newPending
      (Session.pendingUniques result.state)
    let cPhase := checkEq s!"{label} phase initialized" Phase.initialized
      (Session.phase result.state)
    ws1DispatchCases result.state newPending rest
      (acc ++ [cAction, cHeader, cDecoded, cKnown, cTyped, cPending, cPhase])

def ws1Group : CheckGroup :=
  let steps : List (String × UInt64 × UInt64 × RequestBody × RequestBody) :=
    [ ("SETATTR", 3101, 401, RequestBody.setattr wsSetattrIn, RequestBody.setattr wsSetattrIn)
    , ("WRITE", 3102, 402, RequestBody.write wsWriteInWithData wsWriteData,
        RequestBody.write wsWriteInWithData wsWriteData)
    , ("CREATE", 3103, 403, RequestBody.create wsCreateIn "hello".toUTF8,
        RequestBody.create wsCreateIn "hello".toUTF8)
    , ("MKDIR", 3104, 404, RequestBody.mkdir wsMkdirIn "dir".toUTF8,
        RequestBody.mkdir wsMkdirIn "dir".toUTF8)
    , ("UNLINK", 3105, 405, RequestBody.unlink "a".toUTF8,
        RequestBody.unlink "a".toUTF8)
    , ("RMDIR", 3106, 406, RequestBody.rmdir "a".toUTF8,
        RequestBody.rmdir "a".toUTF8)
    , ("RENAME", 3107, 407, RequestBody.rename wsRenameIn "old".toUTF8 "new".toUTF8,
        RequestBody.rename wsRenameIn "old".toUTF8 "new".toUTF8)
    , ("RENAME2", 3108, 408, RequestBody.rename2 wsRename2In "old".toUTF8 "new".toUTF8,
        RequestBody.rename2 wsRename2In "old".toUTF8 "new".toUTF8)
    , ("FLUSH", 3109, 409, RequestBody.flush wsFlushIn, RequestBody.flush wsFlushIn)
    , ("FSYNC", 3110, 410, RequestBody.fsync wsFsyncIn, RequestBody.fsync wsFsyncIn)
    ]
  let cases := ws1DispatchCases (initializedState {}) [] steps []
  { name := "WS1", cases }

-- WS2 -------------------------------------------------------------------------------------------

def ws2NewOpDuplicateCases (st : State) (pending : List UInt64)
    (ops : List (String × UInt64 × UInt64 × RequestBody)) (acc : List CheckCase) :
    List CheckCase :=
  match ops with
  | [] => acc
  | (label, unique, nodeid, body) :: rest =>
    let frame := wsFrame unique nodeid body
    let result := Session.onMessage st frame
    let cAction := checkEq s!"{label} duplicate reply EINVAL"
      ([Action.reply unique (errReply .inval)] : List Action) result.actions
    let cNoDispatch := checkBool s!"{label} duplicate no dispatch" (!hasDispatch result.actions)
    let cPending := checkEq s!"{label} duplicate pending unchanged" pending
      (Session.pendingUniques result.state)
    let cPhase := checkEq s!"{label} duplicate phase initialized" Phase.initialized
      (Session.phase result.state)
    ws2NewOpDuplicateCases st pending rest (acc ++ [cAction, cNoDispatch, cPending, cPhase])

def ws2Group : CheckGroup :=
  let st0 := initializedState {}
  let getattrFrame := wsFrame 3201 520 (RequestBody.getattr sampleGetattrIn)
  let setup := Session.onMessage st0 getattrFrame
  let decodedGetattr := wsDecoded getattrFrame
  let setupCases : List CheckCase :=
    [ checkEq "GETATTR setup dispatch" ([Action.dispatch decodedGetattr] : List Action)
        setup.actions
    , checkEq "GETATTR setup pending" [3201] (Session.pendingUniques setup.state)
    , checkEq "GETATTR setup phase" Phase.initialized (Session.phase setup.state)
    ]
  let dupGetattr := Session.onMessage setup.state
    (wsFrame 3201 521 (RequestBody.getattr sampleGetattrIn))
  let dupGetattrCases : List CheckCase :=
    [ checkEq "duplicate GETATTR reply EINVAL"
        ([Action.reply 3201 (errReply .inval)] : List Action) dupGetattr.actions
    , checkBool "duplicate GETATTR no dispatch" (!hasDispatch dupGetattr.actions)
    , checkEq "duplicate GETATTR pending unchanged" [3201]
        (Session.pendingUniques dupGetattr.state)
    , checkEq "duplicate GETATTR phase initialized" Phase.initialized
        (Session.phase dupGetattr.state)
    ]
  let duplicateOps : List (String × UInt64 × UInt64 × RequestBody) :=
    [ ("SETATTR", 3201, 531, RequestBody.setattr wsSetattrIn)
    , ("WRITE", 3201, 532, RequestBody.write wsWriteInWithData wsWriteData)
    , ("CREATE", 3201, 533, RequestBody.create wsCreateIn "hello".toUTF8)
    , ("MKDIR", 3201, 534, RequestBody.mkdir wsMkdirIn "dir".toUTF8)
    , ("UNLINK", 3201, 535, RequestBody.unlink "a".toUTF8)
    , ("RMDIR", 3201, 536, RequestBody.rmdir "a".toUTF8)
    , ("RENAME", 3201, 537, RequestBody.rename wsRenameIn "old".toUTF8 "new".toUTF8)
    , ("RENAME2", 3201, 538, RequestBody.rename2 wsRename2In "old".toUTF8 "new".toUTF8)
    , ("FLUSH", 3201, 539, RequestBody.flush wsFlushIn)
    , ("FSYNC", 3201, 540, RequestBody.fsync wsFsyncIn)
    ]
  let writeFrame := wsFrame 3202 541 (RequestBody.write wsWriteInWithData wsWriteData)
  let writeDispatch := Session.onMessage st0 writeFrame
  let decodedWrite := wsDecoded writeFrame
  let writeSetupCases : List CheckCase :=
    [ checkEq "WRITE new pending dispatch" ([Action.dispatch decodedWrite] : List Action)
        writeDispatch.actions
    , checkEq "WRITE new pending list" [3202] (Session.pendingUniques writeDispatch.state)
    , checkEq "WRITE new pending phase" Phase.initialized (Session.phase writeDispatch.state)
    ]
  let setattrDup := Session.onMessage writeDispatch.state
    (wsFrame 3202 542 (RequestBody.setattr wsSetattrIn))
  let setattrDupCases : List CheckCase :=
    [ checkEq "SETATTR duplicate over WRITE pending reply EINVAL"
        ([Action.reply 3202 (errReply .inval)] : List Action) setattrDup.actions
    , checkBool "SETATTR duplicate over WRITE no dispatch" (!hasDispatch setattrDup.actions)
    , checkEq "SETATTR duplicate over WRITE pending unchanged" [3202]
        (Session.pendingUniques setattrDup.state)
    , checkEq "SETATTR duplicate over WRITE phase initialized" Phase.initialized
        (Session.phase setattrDup.state)
    ]
  let cases := setupCases ++ dupGetattrCases ++
    ws2NewOpDuplicateCases setup.state [3201] duplicateOps [] ++
    writeSetupCases ++ setattrDupCases
  { name := "WS2", cases }

-- WS3 -------------------------------------------------------------------------------------------

def ws3MalformedCases (label : String) (frame : ByteArray) (unique : UInt64) (st : State) :
    List CheckCase :=
  let result := Session.onMessage st frame
  [ checkEq s!"{label} session reply EINVAL"
      ([Action.reply unique (errReply .inval)] : List Action) result.actions
  , checkBool s!"{label} session no dispatch" (!hasDispatch result.actions)
  , checkEq s!"{label} session pending unchanged" (Session.pendingUniques st)
      (Session.pendingUniques result.state)
  , checkEq s!"{label} session phase initialized" Phase.initialized
      (Session.phase result.state)
  ]

def ws3Group : CheckGroup :=
  let st0 := initializedState {}
  let bodyA := ByteArray.mk (Array.replicate 39 (0 : UInt8))
  let frameA := wsRawFrame opcodeWrite 3301 601 bodyA
  let bodyB := (encodeWriteIn wsWriteInWithData).append (bytesOf [0x10, 0x20])
  let frameB := wsRawFrame opcodeWrite 3302 602 bodyB
  let bodyC := (encodeWriteIn { wsWriteIn with size := 2 }).append
    (bytesOf [0x10, 0x20, 0x30, 0x40, 0x55])
  let frameC := wsRawFrame opcodeWrite 3303 603 bodyC
  let writeCases : List CheckCase :=
    [ checkEq "WRITE short body frame size" 79 frameA.size
    , checkTruncatedAt "WRITE short body truncated" 80 79 (decodeRequest frameA)
    ] ++ ws3MalformedCases "WRITE short body" frameA 3301 st0 ++
    [ checkEq "WRITE short data body size" 42 bodyB.size
    , checkEq "WRITE short data frame size" 82 frameB.size
    , checkMalformed "WRITE short data malformed" (decodeRequest frameB)
    ] ++ ws3MalformedCases "WRITE short data" frameB 3302 st0 ++
    [ checkEq "WRITE long data body size" 45 bodyC.size
    , checkEq "WRITE long data frame size" 85 frameC.size
    , checkMalformed "WRITE long data malformed" (decodeRequest frameC)
    ] ++ ws3MalformedCases "WRITE long data" frameC 3303 st0
  let getattrShort := wsRawFrame opcodeGetattr 3311 611
    (ByteArray.mk (Array.replicate 15 (0 : UInt8)))
  let getattrLong := wsRawFrame opcodeGetattr 3312 612
    (ByteArray.mk (Array.replicate 17 (0 : UInt8)))
  let lookupNoNul := wsRawFrame opcodeLookup 3313 613 (bytesOf [97, 98, 99])
  let controlCases : List CheckCase :=
    [ checkEq "GETATTR malformed short frame size" 55 getattrShort.size
    , checkTruncatedAt "GETATTR short body truncated" 56 55 (decodeRequest getattrShort)
    ] ++ ws3MalformedCases "GETATTR short body" getattrShort 3311 st0 ++
    [ checkEq "GETATTR malformed long frame size" 57 getattrLong.size
    , checkMalformed "GETATTR overlong body malformed" (decodeRequest getattrLong)
    ] ++ ws3MalformedCases "GETATTR long body" getattrLong 3312 st0 ++
    [ checkMalformed "LOOKUP missing NUL malformed" (decodeRequest lookupNoNul)
    ] ++ ws3MalformedCases "LOOKUP missing NUL" lookupNoNul 3313 st0
  { name := "WS3", cases := writeCases ++ controlCases }

-- WS4 -------------------------------------------------------------------------------------------

def ws4Dispatch (st : State) (pending : List UInt64)
    (ops : List (String × UInt64 × UInt64 × RequestBody × RequestBody))
    (acc : List CheckCase) : State × List UInt64 × List CheckCase :=
  match ops with
  | [] => (st, pending, acc)
  | (label, unique, nodeid, body, expectedBody) :: rest =>
    let frame := wsFrame unique nodeid body
    let decoded := wsDecoded frame
    let result := Session.onMessage st frame
    let newPending := pending ++ [unique]
    let dispatched : Request :=
      match result.actions with
      | [Action.dispatch request] => request
      | _ => wsRequest 0 0 (RequestBody.unknown 0)
    let cAction := checkEq s!"{label} dispatch"
      ([Action.dispatch decoded] : List Action) result.actions
    let cBody := checkEq s!"{label} typed body" expectedBody dispatched.body
    let cPending := checkEq s!"{label} pending" newPending
      (Session.pendingUniques result.state)
    let cPhase := checkEq s!"{label} phase" Phase.initialized
      (Session.phase result.state)
    ws4Dispatch result.state newPending rest (acc ++ [cAction, cBody, cPending, cPhase])

def ws4SettleEmpty (st : State) (pending : List UInt64) (uniques : List UInt64)
    (acc : List CheckCase) : State × List CheckCase :=
  match uniques with
  | [] => (st, acc)
  | u :: rest =>
    let result := Session.onReply st u (okReply Reply.empty)
    let expectedPending := pending.filter (fun x => x != u)
    let cAction := checkEq s!"onReply {u} empty action"
      ([Action.reply u (okReply Reply.empty)] : List Action) result.actions
    let cPending := checkEq s!"onReply {u} empty pending" expectedPending
      (Session.pendingUniques result.state)
    let cPhase := checkEq s!"onReply {u} empty phase" Phase.initialized
      (Session.phase result.state)
    ws4SettleEmpty result.state expectedPending rest (acc ++ [cAction, cPending, cPhase])

def ws4Group : CheckGroup :=
  let st0 := initializedState {}
  let ops : List (String × UInt64 × UInt64 × RequestBody × RequestBody) :=
    [ ("SETATTR", 3401, 601, RequestBody.setattr wsSetattrIn, RequestBody.setattr wsSetattrIn)
    , ("MKDIR", 3402, 602, RequestBody.mkdir wsMkdirIn "dir".toUTF8,
        RequestBody.mkdir wsMkdirIn "dir".toUTF8)
    , ("UNLINK", 3403, 603, RequestBody.unlink "a".toUTF8,
        RequestBody.unlink "a".toUTF8)
    , ("RMDIR", 3404, 604, RequestBody.rmdir "a".toUTF8,
        RequestBody.rmdir "a".toUTF8)
    , ("RENAME", 3405, 605, RequestBody.rename wsRenameIn "old".toUTF8 "new".toUTF8,
        RequestBody.rename wsRenameIn "old".toUTF8 "new".toUTF8)
    , ("RENAME2", 3406, 606, RequestBody.rename2 wsRename2In "old".toUTF8 "new".toUTF8,
        RequestBody.rename2 wsRename2In "old".toUTF8 "new".toUTF8)
    , ("FLUSH", 3407, 607, RequestBody.flush wsFlushIn, RequestBody.flush wsFlushIn)
    , ("FSYNC", 3408, 608, RequestBody.fsync wsFsyncIn, RequestBody.fsync wsFsyncIn)
    ]
  let (stDispatch, pendingDispatch, dispatchCases) := ws4Dispatch st0 [] ops []
  let expectedDispatchPending : List UInt64 :=
    [3401, 3402, 3403, 3404, 3405, 3406, 3407, 3408]
  let dispatchPendingCase := checkEq "dispatch pending order" expectedDispatchPending
    pendingDispatch
  let r3402 := Session.onReply stDispatch 3402 (okReply (Reply.entry sampleEntryOut))
  let st3402 := r3402.state
  let cases3402 : List CheckCase :=
    [ checkEq "onReply 3402 entry action"
        ([Action.reply 3402 (okReply (Reply.entry sampleEntryOut))] : List Action)
        r3402.actions
    , checkEq "onReply 3402 pending removes only 3402"
        [3401, 3403, 3404, 3405, 3406, 3407, 3408] (Session.pendingUniques st3402)
    , checkEq "onReply 3402 phase initialized" Phase.initialized (Session.phase st3402)
    ]
  let r3401 := Session.onReply st3402 3401 (okReply (Reply.attr sampleAttrOut))
  let st3401 := r3401.state
  let cases3401 : List CheckCase :=
    [ checkEq "onReply 3401 attr action"
        ([Action.reply 3401 (okReply (Reply.attr sampleAttrOut))] : List Action)
        r3401.actions
    , checkEq "onReply 3401 pending removes only 3401"
        [3403, 3404, 3405, 3406, 3407, 3408] (Session.pendingUniques st3401)
    , checkEq "onReply 3401 phase initialized" Phase.initialized (Session.phase st3401)
    ]
  let dup3402 := Session.onReply st3401 3402 (okReply Reply.empty)
  let unknown3499 := Session.onReply dup3402.state 3499 (errReply .noent)
  let strayCases : List CheckCase :=
    [ checkEq "settled onReply 3402 emits nothing" ([] : List Action) dup3402.actions
    , checkEq "settled onReply 3402 pending unchanged"
        (Session.pendingUniques st3401) (Session.pendingUniques dup3402.state)
    , checkEq "settled onReply 3402 phase unchanged"
        (Session.phase st3401) (Session.phase dup3402.state)
    , checkEq "unknown onReply 3499 emits nothing" ([] : List Action) unknown3499.actions
    , checkEq "unknown onReply 3499 pending unchanged"
        (Session.pendingUniques dup3402.state) (Session.pendingUniques unknown3499.state)
    , checkEq "unknown onReply 3499 phase unchanged"
        (Session.phase dup3402.state) (Session.phase unknown3499.state)
    ]
  let (stSettled, settleCases) := ws4SettleEmpty st3401
    [3403, 3404, 3405, 3406, 3407, 3408] [3403, 3404, 3405, 3406, 3407, 3408] []
  let flushFrame := wsFrame 3409 619 (RequestBody.flush wsFlushIn)
  let decodedFlush := wsDecoded flushFrame
  let flushDispatch := Session.onMessage stSettled flushFrame
  let r3409 := Session.onReply flushDispatch.state 3409 (errReply .rofs)
  let flushCases : List CheckCase :=
    [ checkEq "FLUSH 3409 dispatch" ([Action.dispatch decodedFlush] : List Action)
        flushDispatch.actions
    , checkEq "FLUSH 3409 pending" [3409] (Session.pendingUniques flushDispatch.state)
    , checkEq "FLUSH 3409 phase" Phase.initialized (Session.phase flushDispatch.state)
    , checkEq "onReply 3409 error action"
        ([Action.reply 3409 (errReply .rofs)] : List Action) r3409.actions
    , checkEq "onReply 3409 pending empty" ([] : List UInt64)
        (Session.pendingUniques r3409.state)
    , checkEq "onReply 3409 phase initialized" Phase.initialized
        (Session.phase r3409.state)
    ]
  let attrReplyBytes := encodeReply 3401 (okReply (Reply.attr sampleAttrOut))
  let entryReplyBytes := encodeReply 3402 (okReply (Reply.entry sampleEntryOut))
  let emptyReplyBytes := encodeReply 3403 (okReply Reply.empty)
  let errorReplyBytes := encodeReply 3409 (errReply .rofs)
  let attrHeaderCase : CheckCase :=
    match decodeOutHeader attrReplyBytes 0 with
    | .ok header =>
      checkEq "attr reply out header"
        { len := UInt32.ofNat (outHeaderSize + attrOutSize), error := 0, unique := 3401 } header
    | .error err => failCase "attr reply out header" s!"decode error {repr err}"
  let entryHeaderCase : CheckCase :=
    match decodeOutHeader entryReplyBytes 0 with
    | .ok header =>
      checkEq "entry reply out header"
        { len := UInt32.ofNat (outHeaderSize + entryOutSize), error := 0, unique := 3402 } header
    | .error err => failCase "entry reply out header" s!"decode error {repr err}"
  let emptyHeaderCase : CheckCase :=
    match decodeOutHeader emptyReplyBytes 0 with
    | .ok header =>
      checkEq "empty reply out header"
        { len := UInt32.ofNat outHeaderSize, error := 0, unique := 3403 } header
    | .error err => failCase "empty reply out header" s!"decode error {repr err}"
  let errorHeaderCase : CheckCase :=
    match decodeOutHeader errorReplyBytes 0 with
    | .ok header =>
      checkEq "error reply out header"
        { len := UInt32.ofNat outHeaderSize, error := -30, unique := 3409 } header
    | .error err => failCase "error reply out header" s!"decode error {repr err}"
  let framingCases : List CheckCase :=
    [ checkEq "attr reply length" (outHeaderSize + attrOutSize) attrReplyBytes.size
    , attrHeaderCase
    , checkEq "attr reply payload"
        (encodeAttrOut sampleAttrOut).toList
        (attrReplyBytes.extract outHeaderSize attrReplyBytes.size).toList
    , checkEq "entry reply length" (outHeaderSize + entryOutSize) entryReplyBytes.size
    , entryHeaderCase
    , checkEq "entry reply payload"
        (encodeEntryOut sampleEntryOut).toList
        (entryReplyBytes.extract outHeaderSize entryReplyBytes.size).toList
    , checkEq "empty reply length" outHeaderSize emptyReplyBytes.size
    , emptyHeaderCase
    , checkEq "empty reply payload empty" ([] : List UInt8)
        (emptyReplyBytes.extract outHeaderSize emptyReplyBytes.size).toList
    , checkEq "error reply length" outHeaderSize errorReplyBytes.size
    , errorHeaderCase
    , checkEq "error reply payload empty" ([] : List UInt8)
        (errorReplyBytes.extract outHeaderSize errorReplyBytes.size).toList
    ]
  let cases := dispatchCases ++ [dispatchPendingCase] ++ cases3402 ++ cases3401 ++
    strayCases ++ settleCases ++ flushCases ++ framingCases
  { name := "WS4", cases }

-- WS5 -------------------------------------------------------------------------------------------

def ws5Group : CheckGroup :=
  let st0 := initializedState {}
  let writeFrame := wsFrame 3501 701 (RequestBody.write wsWriteInWithData wsWriteData)
  let decodedWrite := wsDecoded writeFrame
  let writeStep := Session.onMessage st0 writeFrame
  let createFrame := wsFrame 3502 702 (RequestBody.create wsCreateIn "hello".toUTF8)
  let decodedCreate := wsDecoded createFrame
  let createStep := Session.onMessage writeStep.state createFrame
  let r3501 := Session.onReply createStep.state 3501 (okReply (Reply.write wsWriteOut))
  let dup3501 := Session.onReply r3501.state 3501 (okReply Reply.empty)
  let r3502 := Session.onReply dup3501.state 3502
    (okReply (Reply.create sampleEntryOut sampleOpenOut))
  let unknown3599 := Session.onReply r3502.state 3599 (okReply Reply.empty)
  let sessionCases : List CheckCase :=
    [ checkEq "WRITE dispatch" ([Action.dispatch decodedWrite] : List Action)
        writeStep.actions
    , checkEq "WRITE pending" [3501] (Session.pendingUniques writeStep.state)
    , checkEq "WRITE phase initialized" Phase.initialized (Session.phase writeStep.state)
    , checkEq "CREATE dispatch" ([Action.dispatch decodedCreate] : List Action)
        createStep.actions
    , checkEq "CREATE pending" [3501, 3502] (Session.pendingUniques createStep.state)
    , checkEq "CREATE phase initialized" Phase.initialized (Session.phase createStep.state)
    , checkEq "onReply 3501 write action"
        ([Action.reply 3501 (okReply (Reply.write wsWriteOut))] : List Action)
        r3501.actions
    , checkEq "onReply 3501 pending removes only 3501" [3502]
        (Session.pendingUniques r3501.state)
    , checkEq "onReply 3501 phase initialized" Phase.initialized
        (Session.phase r3501.state)
    , checkEq "duplicate onReply 3501 emits nothing" ([] : List Action) dup3501.actions
    , checkEq "duplicate onReply 3501 pending unchanged" [3502]
        (Session.pendingUniques dup3501.state)
    , checkEq "duplicate onReply 3501 phase initialized" Phase.initialized
        (Session.phase dup3501.state)
    , checkEq "onReply 3502 create action"
        ([Action.reply 3502 (okReply (Reply.create sampleEntryOut sampleOpenOut))] : List Action)
        r3502.actions
    , checkEq "onReply 3502 pending empty" ([] : List UInt64)
        (Session.pendingUniques r3502.state)
    , checkEq "onReply 3502 phase initialized" Phase.initialized
        (Session.phase r3502.state)
    , checkEq "unknown onReply 3599 emits nothing" ([] : List Action) unknown3599.actions
    , checkEq "unknown onReply 3599 pending empty" ([] : List UInt64)
        (Session.pendingUniques unknown3599.state)
    , checkEq "unknown onReply 3599 phase initialized" Phase.initialized
        (Session.phase unknown3599.state)
    ]
  let writeReplyBytes := encodeReply 3501 (okReply (Reply.write wsWriteOut))
  let createReplyBytes := encodeReply 3502
    (okReply (Reply.create sampleEntryOut sampleOpenOut))
  let writeHeaderCase : CheckCase :=
    match decodeOutHeader writeReplyBytes 0 with
    | .ok header =>
      checkEq "WRITE reply out header"
        { len := UInt32.ofNat (outHeaderSize + writeOutSize), error := 0, unique := 3501 }
        header
    | .error err => failCase "WRITE reply out header" s!"decode error {repr err}"
  let writePayload := writeReplyBytes.extract outHeaderSize writeReplyBytes.size
  let writeDecodeCase : CheckCase :=
    match decodeWriteOut writePayload 0 with
    | .ok got => checkEq "WRITE payload decodes sample" wsWriteOut got
    | .error err => failCase "WRITE payload decodes sample" s!"decode error {repr err}"
  let createHeaderCase : CheckCase :=
    match decodeOutHeader createReplyBytes 0 with
    | .ok header =>
      checkEq "CREATE reply out header"
        { len := UInt32.ofNat (outHeaderSize + entryOutSize + openOutSize), error := 0,
          unique := 3502 } header
    | .error err => failCase "CREATE reply out header" s!"decode error {repr err}"
  let createPayload := createReplyBytes.extract outHeaderSize createReplyBytes.size
  let createEntryCase : CheckCase :=
    match decodeEntryOut createPayload 0 with
    | .ok got => checkEq "CREATE payload entry decodes sample" sampleEntryOut got
    | .error err => failCase "CREATE payload entry decodes sample" s!"decode error {repr err}"
  let createOpenCase : CheckCase :=
    match decodeOpenOut createPayload entryOutSize with
    | .ok got => checkEq "CREATE payload open decodes sample" sampleOpenOut got
    | .error err => failCase "CREATE payload open decodes sample" s!"decode error {repr err}"
  let framingCases : List CheckCase :=
    [ checkEq "WRITE reply length" (outHeaderSize + writeOutSize) writeReplyBytes.size
    , writeHeaderCase
    , checkEq "WRITE reply payload length" writeOutSize writePayload.size
    , checkEq "WRITE reply payload encodeWriteOut"
        (encodeWriteOut wsWriteOut).toList writePayload.toList
    , writeDecodeCase
    , checkEq "CREATE reply length"
        (outHeaderSize + entryOutSize + openOutSize) createReplyBytes.size
    , createHeaderCase
    , checkEq "CREATE reply payload length" (entryOutSize + openOutSize)
        createPayload.size
    , checkEq "CREATE reply payload entry plus open"
        ((encodeEntryOut sampleEntryOut).append (encodeOpenOut sampleOpenOut)).toList
        createPayload.toList
    , createEntryCase
    , createOpenCase
    ]
  { name := "WS5", cases := sessionCases ++ framingCases }

-- WS6 -------------------------------------------------------------------------------------------

def ws6Group : CheckGroup :=
  let writeFrame3601 := wsFrame 3601 801
    (RequestBody.write wsWriteInWithData wsWriteData)
  let decodedWrite := wsDecoded writeFrame3601
  let preInitResult := Session.onMessage (Session.init {})
    (wsFrame 3600 800 (RequestBody.write wsWriteInWithData wsWriteData))
  let preInitCases : List CheckCase :=
    [ checkEq "pre-INIT WRITE reply EIO"
        ([Action.reply 3600 (errReply .io)] : List Action) preInitResult.actions
    , checkBool "pre-INIT WRITE no dispatch" (!hasDispatch preInitResult.actions)
    , checkEq "pre-INIT WRITE phase uninitialized" Phase.uninitialized
        (Session.phase preInitResult.state)
    , checkEq "pre-INIT WRITE pending empty" ([] : List UInt64)
        (Session.pendingUniques preInitResult.state)
    ]
  let writeStep := Session.onMessage (initializedState {}) writeFrame3601
  let dispatchCases : List CheckCase :=
    [ checkEq "WRITE 3601 dispatch" ([Action.dispatch decodedWrite] : List Action)
        writeStep.actions
    , checkEq "WRITE 3601 pending" [3601] (Session.pendingUniques writeStep.state)
    , checkEq "WRITE 3601 phase initialized" Phase.initialized
        (Session.phase writeStep.state)
    ]
  let interruptStep := Session.onMessage writeStep.state
    (wsFrame 3602 802 (RequestBody.interrupt { unique := 3601 }))
  let interruptCases : List CheckCase :=
    [ checkEq "INTERRUPT pending target action" ([Action.interrupt 3601] : List Action)
        interruptStep.actions
    , checkEq "INTERRUPT pending unchanged" [3601]
        (Session.pendingUniques interruptStep.state)
    , checkEq "INTERRUPT phase initialized" Phase.initialized
        (Session.phase interruptStep.state)
    ]
  let forgetStep := Session.onMessage interruptStep.state
    (wsFrame 3603 3604 (RequestBody.forget { nlookup := 7 }))
  let forgetCases : List CheckCase :=
    [ checkEq "FORGET action" ([Action.forget 3604 7] : List Action) forgetStep.actions
    , checkEq "FORGET pending unchanged" [3601] (Session.pendingUniques forgetStep.state)
    , checkEq "FORGET phase initialized" Phase.initialized (Session.phase forgetStep.state)
    ]
  let secondInitStep := Session.onMessage forgetStep.state
    (wsFrame 3605 803 (RequestBody.init wsInitSecond))
  let secondInitCases : List CheckCase :=
    [ checkEq "second INIT reply EIO"
        ([Action.reply 3605 (errReply .io)] : List Action) secondInitStep.actions
    , checkBool "second INIT no dispatch" (!hasDispatch secondInitStep.actions)
    , checkEq "second INIT pending unchanged" [3601]
        (Session.pendingUniques secondInitStep.state)
    , checkEq "second INIT phase initialized" Phase.initialized
        (Session.phase secondInitStep.state)
    , checkEq "second INIT config unchanged" forgetStep.state.config
        secondInitStep.state.config
    ]
  let destroyStep := Session.onMessage secondInitStep.state
    (wsFrame 3606 804 RequestBody.destroy)
  let destroyCases : List CheckCase :=
    [ checkEq "DESTROY actions"
        ([Action.reply 3606 (okReply Reply.empty), Action.close] : List Action)
        destroyStep.actions
    , checkEq "DESTROY pending empty" ([] : List UInt64)
        (Session.pendingUniques destroyStep.state)
    , checkEq "DESTROY phase destroyed" Phase.destroyed
        (Session.phase destroyStep.state)
    ]
  let postWrite := Session.onMessage destroyStep.state
    (wsFrame 3607 805 (RequestBody.write wsWriteInWithData wsWriteData))
  let postReply := Session.onReply destroyStep.state 3601 (okReply Reply.empty)
  let postCases : List CheckCase :=
    [ checkEq "post-DESTROY WRITE actions empty" ([] : List Action) postWrite.actions
    , checkEq "post-DESTROY WRITE pending empty" ([] : List UInt64)
        (Session.pendingUniques postWrite.state)
    , checkEq "post-DESTROY WRITE phase destroyed" Phase.destroyed
        (Session.phase postWrite.state)
    , checkEq "post-DESTROY onReply actions empty" ([] : List Action) postReply.actions
    , checkEq "post-DESTROY onReply pending empty" ([] : List UInt64)
        (Session.pendingUniques postReply.state)
    , checkEq "post-DESTROY onReply phase destroyed" Phase.destroyed
        (Session.phase postReply.state)
    ]
  { name := "WS6"
    cases := preInitCases ++ dispatchCases ++ interruptCases ++ forgetCases ++
      secondInitCases ++ destroyCases ++ postCases }

-- XS helpers ------------------------------------------------------------------------------------

def xsZeroBytes (n : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (0 : UInt8))

def xsReadlinkBody : ByteArray := ByteArray.mk #[]

def xsSymlinkBody : ByteArray :=
  bytesOf [97, 0, 98, 0]

def xsMknodBody : ByteArray :=
  (xsZeroBytes 16).append (bytesOf [110, 0])

def xsLinkBody : ByteArray :=
  (xsZeroBytes 8).append (bytesOf [108, 0])

def xsSetxattrBody : ByteArray :=
  ((bytesOf [1, 0, 0, 0]).append (xsZeroBytes 12)).append (bytesOf [97, 0, 85])

def xsGetxattrBody : ByteArray :=
  (xsZeroBytes 8).append (bytesOf [97, 0])

def xsListxattrBody : ByteArray := xsZeroBytes 8
def xsRemovexattrBody : ByteArray := bytesOf [97, 0]
def xsFsyncdirBody : ByteArray := xsZeroBytes 16
def xsFallocateBody : ByteArray := xsZeroBytes 32
def xsReaddirplusBody : ByteArray := xsZeroBytes 40
def xsLseekBody : ByteArray := xsZeroBytes 24
def xsCopyFileRangeBody : ByteArray := xsZeroBytes 56
def xsStatxBody : ByteArray := xsZeroBytes 24

def xsExtendedOps : List (String × UInt32 × ByteArray) :=
  [ ("READLINK", 5, xsReadlinkBody)
  , ("SYMLINK", 6, xsSymlinkBody)
  , ("MKNOD", 8, xsMknodBody)
  , ("LINK", 13, xsLinkBody)
  , ("SETXATTR", 21, xsSetxattrBody)
  , ("GETXATTR", 22, xsGetxattrBody)
  , ("LISTXATTR", 23, xsListxattrBody)
  , ("REMOVEXATTR", 24, xsRemovexattrBody)
  , ("FSYNCDIR", 30, xsFsyncdirBody)
  , ("FALLOCATE", 43, xsFallocateBody)
  , ("READDIRPLUS", 44, xsReaddirplusBody)
  , ("LSEEK", 46, xsLseekBody)
  , ("COPY_FILE_RANGE", 47, xsCopyFileRangeBody)
  , ("STATX", 52, xsStatxBody)
  ]

def xsSetxattrNegotiatedInitBytes : ByteArray :=
  encodeRequest (mkRequest 1 0
    (.init { major := 7, minor := 50, maxReadahead := 262144, flags := Fuse.setxattrExt, flags2 := 0 }))

def xsSetxattrNegotiatedState : State :=
  (Session.onMessage (Session.init { supportedFlags := Fuse.setxattrExt })
    xsSetxattrNegotiatedInitBytes).state

-- WS7 -------------------------------------------------------------------------------------------

def ws7GuardCases (st : State)
    (ops : List (String × UInt32 × UInt64 × UInt64)) (acc : List CheckCase) : List CheckCase :=
  match ops with
  | [] => acc
  | (label, opcode, unique, nodeid) :: rest =>
    let frame := wsRawFrame opcode unique nodeid (bytesOf [0x78, 0x00])
    let decodeCase : CheckCase :=
      match decodeRequest frame with
      | .ok request =>
        checkEq s!"{label} decode unknown body" (RequestBody.unknown opcode) request.body
      | .error err => failCase s!"{label} decode unknown body" s!"decode error {repr err}"
    let result := Session.onMessage st frame
    let cAction := checkEq s!"{label} session reply ENOSYS"
      ([Action.reply unique (errReply .nosys)] : List Action) result.actions
    let cNoDispatch := checkBool s!"{label} session no dispatch" (!hasDispatch result.actions)
    let cPending := checkEq s!"{label} pending unchanged" (Session.pendingUniques st)
      (Session.pendingUniques result.state)
    let cPhase := checkEq s!"{label} phase initialized" Phase.initialized
      (Session.phase result.state)
    ws7GuardCases st rest (acc ++ [decodeCase, cAction, cNoDispatch, cPending, cPhase])

def ws7Group : CheckGroup :=
  let st0 := initializedState {}
  let guards : List (String × UInt32 × UInt64 × UInt64) :=
    [ ("opcode 31", 31, 3701, 901)
    , ("opcode 32", 32, 3702, 902)
    , ("opcode 33", 33, 3703, 903)
    , ("opcode 37", 37, 3704, 904)
    , ("opcode 39", 39, 3705, 905)
    , ("opcode 40", 40, 3706, 906)
    , ("opcode 48", 48, 3707, 907)
    , ("opcode 49", 49, 3708, 908)
    , ("opcode 50", 50, 3709, 909)
    , ("opcode 51", 51, 3710, 910)
    ]
  let guardCases := ws7GuardCases st0 guards []
  let linkFrame := wsRawFrame 13 3711 911 xsLinkBody
  let decodedLink := wsDecoded linkFrame
  let pairedDecodeCase : CheckCase :=
    match decodeRequest linkFrame with
    | .ok request =>
      if wsBodyKnown request.body then
        { label := "paired LINK body not unknown", passed := true, detail := "" }
      else
        { label := "paired LINK body not unknown", passed := false,
          detail := s!"observed body {repr request.body}" }
    | .error err =>
      { label := "paired LINK body not unknown", passed := false,
        detail := s!"decode error {repr err}" }
  let linkStep := Session.onMessage st0 linkFrame
  let pairedCases : List CheckCase :=
    [ pairedDecodeCase
    , checkEq "paired LINK decoded header unique" 3711 decodedLink.header.unique
    , checkEq "paired LINK decoded header opcode" (13 : UInt32) decodedLink.header.opcode
    , checkEq "paired LINK dispatch" ([Action.dispatch decodedLink] : List Action)
        linkStep.actions
    , checkBool "paired LINK no reply" (!hasReply linkStep.actions)
    , checkEq "paired LINK pending" [3711] (Session.pendingUniques linkStep.state)
    , checkEq "paired LINK phase initialized" Phase.initialized
        (Session.phase linkStep.state)
    ]
  { name := "WS7", cases := guardCases ++ pairedCases }

def xs1DispatchSteps (st : State) (pending : List UInt64)
    (ops : List (String × UInt32 × ByteArray)) (nextUnique nextNodeid : UInt64)
    (acc : List CheckCase) : State × List CheckCase :=
  match ops with
  | [] => (st, acc)
  | (label, opcode, body) :: rest =>
    let unique := nextUnique
    let nodeid := nextNodeid
    let frame := wsRawFrame opcode unique nodeid body
    let result := Session.onMessage st frame
    let dispatched : Request :=
      match result.actions with
      | [Action.dispatch request] => request
      | _ => wsRequest 0 0 (RequestBody.unknown 0)
    let newPending := pending ++ [unique]
    let actionCase : CheckCase :=
      match result.actions with
      | [Action.dispatch _] =>
        { label := s!"{label} single dispatch", passed := true, detail := "" }
      | other =>
        { label := s!"{label} single dispatch", passed := false,
          detail := s!"expected one dispatch, observed {repr other}" }
    let uniqueCase := checkEq s!"{label} dispatched header unique" unique
      dispatched.header.unique
    let opcodeCase := checkEq s!"{label} dispatched header opcode" opcode
      dispatched.header.opcode
    let nodeidCase := checkEq s!"{label} dispatched header nodeid" nodeid
      dispatched.header.nodeid
    let bodyCase := checkBool s!"{label} dispatched body not unknown"
      (wsBodyKnown dispatched.body)
    let pendingCase := checkEq s!"{label} pending after dispatch" newPending
      (Session.pendingUniques result.state)
    let phaseCase := checkEq s!"{label} phase initialized" Phase.initialized
      (Session.phase result.state)
    xs1DispatchSteps result.state newPending rest (nextUnique + (1 : UInt64))
      (nextNodeid + (1 : UInt64))
      (acc ++ [actionCase, uniqueCase, opcodeCase, nodeidCase, bodyCase, pendingCase,
        phaseCase])

def xs1Group : CheckGroup :=
  let pending : List UInt64 :=
    [5101, 5102, 5103, 5104, 5105, 5106, 5107, 5108, 5109, 5110, 5111, 5112, 5113, 5114]
  let (dispatchedState, stepCases) :=
    xs1DispatchSteps xsSetxattrNegotiatedState [] xsExtendedOps 5101 601 []
  let pendingBeforeReplyCase := checkEq "pending before onReply" pending
    (Session.pendingUniques dispatchedState)
  let settleUnique : UInt64 := 5107
  let settleResult : Except Errno Reply := okReply Reply.empty
  let replyStep := Session.onReply dispatchedState settleUnique settleResult
  let pendingAfterReply : List UInt64 :=
    [5101, 5102, 5103, 5104, 5105, 5106, 5108, 5109, 5110, 5111, 5112, 5113, 5114]
  let replyCases : List CheckCase :=
    [ checkEq "onReply emits reply for settled unique"
        ([Action.reply settleUnique settleResult] : List Action) replyStep.actions
    , checkEq "onReply removes only settled unique" pendingAfterReply
        (Session.pendingUniques replyStep.state)
    , checkEq "onReply phase initialized" Phase.initialized
        (Session.phase replyStep.state)
    ]
  let unknownUnique : UInt64 := 5199
  let unknownFrame := wsRawFrame 99 unknownUnique 699 (bytesOf [0x78, 0x00])
  let unknownStep := Session.onMessage replyStep.state unknownFrame
  let unknownCases : List CheckCase :=
    [ checkEq "unknown opcode reply ENOSYS"
        ([Action.reply unknownUnique (errReply .nosys)] : List Action)
        unknownStep.actions
    , checkBool "unknown opcode no dispatch" (!hasDispatch unknownStep.actions)
    , checkEq "unknown opcode pending unchanged" pendingAfterReply
        (Session.pendingUniques unknownStep.state)
    , checkEq "unknown opcode phase initialized" Phase.initialized
        (Session.phase unknownStep.state)
    ]
  { name := "XS1"
    cases := stepCases ++ [pendingBeforeReplyCase] ++ replyCases ++ unknownCases }

def xs2Specs : List (String × UInt32 × ByteArray × Option (Nat × Nat)) :=
  [ ("short LINK fixed struct", 13, xsZeroBytes 7, some (48, 47))
  , ("short LSEEK fixed struct", 46, xsZeroBytes 23, some (64, 63))
  , ("short COPY_FILE_RANGE fixed struct", 47, xsZeroBytes 55, some (96, 95))
  , ("short FALLOCATE fixed struct", 43, xsZeroBytes 31, some (72, 71))
  , ("short FSYNCDIR fixed struct", 30, xsZeroBytes 15, some (56, 55))
  , ("short READDIRPLUS fixed struct", 44, xsZeroBytes 39, some (80, 79))
  , ("short GETXATTR fixed struct", 22, xsZeroBytes 7, some (48, 47))
  , ("short MKNOD fixed struct", 8, xsZeroBytes 15, some (56, 55))
  , ("short LISTXATTR fixed struct", 23, xsZeroBytes 7, some (48, 47))
  , ("short STATX fixed struct", 52, xsZeroBytes 23, some (64, 63))
  , ("short SETXATTR fixed struct", 21, xsZeroBytes 7, some (48, 47))
  , ("READLINK non-empty body", 5, bytesOf [1], none)
  , ("SYMLINK missing name terminator", 6, bytesOf [97], none)
  , ("SYMLINK empty name", 6, bytesOf [0], none)
  , ("SYMLINK missing target terminator", 6, bytesOf [97, 0, 98], none)
  , ("SYMLINK empty target", 6, bytesOf [97, 0, 0], none)
  , ("SYMLINK trailing bytes after target", 6, bytesOf [97, 0, 98, 0, 120], none)
  , ("MKNOD missing name", 8, xsZeroBytes 16, none)
  , ("MKNOD empty name", 8, (xsZeroBytes 16).append (bytesOf [0]), none)
  , ("MKNOD trailing name bytes", 8,
      (xsZeroBytes 16).append (bytesOf [97, 0, 120]), none)
  , ("LINK missing name", 13, xsZeroBytes 8, none)
  , ("LINK empty name", 13, (xsZeroBytes 8).append (bytesOf [0]), none)
  , ("LINK trailing name bytes", 13,
      (xsZeroBytes 8).append (bytesOf [97, 0, 120]), none)
  , ("GETXATTR missing name", 22, xsZeroBytes 8, none)
  , ("GETXATTR empty name", 22, (xsZeroBytes 8).append (bytesOf [0]), none)
  , ("GETXATTR trailing name bytes", 22,
      (xsZeroBytes 8).append (bytesOf [97, 0, 120]), none)
  , ("SETXATTR missing name", 21, xsZeroBytes 16, none)
  , ("SETXATTR empty name", 21, (xsZeroBytes 16).append (bytesOf [0]), none)
  , ("SETXATTR declared size mismatch", 21,
      ((bytesOf [5, 0, 0, 0]).append (xsZeroBytes 12)).append
        (bytesOf [97, 0, 17, 34]), none)
  , ("SETXATTR trailing bytes after value", 21,
      (((bytesOf [1, 0, 0, 0]).append (xsZeroBytes 12)).append
        (bytesOf [97, 0, 85, 102])), none)
  , ("REMOVEXATTR missing name terminator", 24, bytesOf [97], none)
  , ("REMOVEXATTR empty name", 24, bytesOf [0], none)
  , ("REMOVEXATTR empty body", 24, ByteArray.mk #[], none)
  , ("overlong LISTXATTR body", 23, xsZeroBytes 9, none)
  , ("overlong FSYNCDIR body", 30, xsZeroBytes 17, none)
  , ("overlong FALLOCATE body", 43, xsZeroBytes 33, none)
  , ("overlong READDIRPLUS body", 44, xsZeroBytes 41, none)
  , ("overlong LSEEK body", 46, xsZeroBytes 25, none)
  , ("overlong COPY_FILE_RANGE body", 47, xsZeroBytes 57, none)
  , ("overlong STATX body", 52, xsZeroBytes 25, none)
  ]

def xs2MalformedCases (st : State) (nextUnique nextNodeid : UInt64)
    (specs : List (String × UInt32 × ByteArray × Option (Nat × Nat)))
    (acc : List CheckCase) : List CheckCase :=
  match specs with
  | [] => acc
  | (label, opcode, body, trunc) :: rest =>
    let unique := nextUnique
    let frame := wsRawFrame opcode unique nextNodeid body
    let decodeCase : CheckCase :=
      match trunc with
      | some (needed, available) =>
        checkTruncatedAt s!"{label} decode truncated" needed available (decodeRequest frame)
      | none =>
        checkMalformed s!"{label} decode malformed" (decodeRequest frame)
    let sessionCases := ws3MalformedCases label frame unique st
    xs2MalformedCases st (nextUnique + (1 : UInt64)) (nextNodeid + (1 : UInt64))
      rest (acc ++ [decodeCase] ++ sessionCases)

def xs2Group : CheckGroup :=
  let st0 := initializedState {}
  { name := "XS2", cases := xs2MalformedCases st0 5201 701 xs2Specs [] }

-- XS3 / XS4 SETXATTR negotiation helpers and scenarios -------------------------------------------

def setxattrExtFlag : UInt32 := 536870912

def setxattrExtInitBytes (unique : UInt64) (flags : UInt32) : ByteArray :=
  encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := 50, maxReadahead := 262144, flags := flags, flags2 := 0 }))

def setxattrNegotiatedState (supportedFlags initFlags : UInt32) : State :=
  (Session.onMessage (Session.init { supportedFlags := supportedFlags })
    (setxattrExtInitBytes 1 initFlags)).state

def setxattrInitFlagsOf (step : StepResult) : Option UInt32 :=
  match step.actions with
  | [Action.reply _ (.ok (.init out))] => some out.flags
  | _ => none

def setxattrCompatBody (flags : UInt32) (name value : ByteArray) : ByteArray :=
  ((encodeGetxattrIn { size := UInt32.ofNat value.size, padding := flags }).append
    (name.append (bytesOf [0]))).append value

def setxattrExtendedBody (flags : UInt32) (name value : ByteArray) : ByteArray :=
  ((encodeSetxattrIn { size := UInt32.ofNat value.size, flags := flags, setxattrFlags := 0, padding := 0 }).append
    (name.append (bytesOf [0]))).append value

def checkByteOptionEq (label : String) (expected observed : Option ByteArray) : CheckCase :=
  if expected == observed then
    { label, passed := true, detail := "" }
  else
    { label, passed := false
      detail := s!"expected {repr (expected.map (fun bytes => bytes.toList))}, observed {repr (observed.map (fun bytes => bytes.toList))}" }

def setxattrDispatchedBody? (actions : List Action) : Option RequestBody :=
  match actions with
  | [Action.dispatch request] => some request.body
  | _ => none

def setxattrParts? (body? : Option RequestBody) :
    Option (SetxattrIn × ByteArray × ByteArray) :=
  match body? with
  | some (.setxattr s name value) => some (s, name, value)
  | _ => none

def setxattrDispatchCases (label : String) (step : StepResult)
    (expectedHeader : SetxattrIn) (expectedName expectedValue : ByteArray)
    (unique nodeid : UInt64) : List CheckCase :=
  let parts? := setxattrParts? (setxattrDispatchedBody? step.actions)
  let request? :=
    match step.actions with
    | [Action.dispatch request] => some request
    | _ => none
  let expectedBody : RequestBody :=
    .setxattr expectedHeader expectedName expectedValue
  [ (match setxattrDispatchedBody? step.actions with
      | some body =>
        checkEq s!"{label} dispatched body" (some expectedBody) (some body)
      | none =>
        failCase s!"{label} single dispatch"
          s!"expected one dispatch, observed {repr step.actions}")
  , checkEq s!"{label} dispatched SetxattrIn fields" (some expectedHeader)
      (parts?.map (fun p => p.1))
  , checkByteOptionEq s!"{label} dispatched name" (some expectedName)
      (parts?.map (fun p => p.2.1))
  , checkByteOptionEq s!"{label} dispatched value" (some expectedValue)
      (parts?.map (fun p => p.2.2))
  , checkEq s!"{label} dispatched header unique" (some unique)
      (request?.map (fun r => r.header.unique))
  , checkEq s!"{label} dispatched header opcode" (some (21 : UInt32))
      (request?.map (fun r => r.header.opcode))
  , checkEq s!"{label} dispatched header nodeid" (some nodeid)
      (request?.map (fun r => r.header.nodeid))
  , checkBool s!"{label} emits no reply" (!hasReply step.actions)
  , checkEq s!"{label} pending records unique" [unique]
      (Session.pendingUniques step.state)
  , checkEq s!"{label} phase initialized" Phase.initialized
      (Session.phase step.state)
  ]

def setxattrRefusalCases (label : String) (step : StepResult) (unique : UInt64) :
    List CheckCase :=
  [ checkEq s!"{label} reply EINVAL"
      ([Action.reply unique (errReply .inval)] : List Action) step.actions
  , checkBool s!"{label} emits no dispatch" (!hasDispatch step.actions)
  , checkEq s!"{label} pending unchanged" ([] : List UInt64)
      (Session.pendingUniques step.state)
  , checkEq s!"{label} phase initialized" Phase.initialized
      (Session.phase step.state)
  ]

def xs3Group : CheckGroup :=
  let xattrName : ByteArray := "user.smoke".toUTF8
  let xattrValue : ByteArray := bytesOf [0x76, 0x61, 0x6c]
  let compatHeader : SetxattrIn :=
    { size := 3, flags := 0, setxattrFlags := 0, padding := 0 }
  let legacyStep := Session.onMessage (setxattrNegotiatedState 0 0)
    (wsRawFrame 21 6001 1 (setxattrCompatBody 0 xattrName xattrValue))
  let legacyCases := setxattrDispatchCases "legacy compat SETXATTR >=8 name"
    legacyStep compatHeader xattrName xattrValue 6001 1
  let dispatched? :=
    match legacyStep.actions with
    | [Action.dispatch request] => some request
    | _ => none
  let rootAttr : Fuse.Projection.NodeAttr :=
    { ino := 1, size := 0, mode := 0o777, nlink := 2, uid := 1000, gid := 1001,
      mtime := 0, mtimeNsec := 0 }
  let mem0 : Fuse.Mem.State :=
    Fuse.Mem.putBaseEntry Fuse.Mem.empty
      { path := [], kind := .directory, attr := rootAttr,
        openPolicy := .allow, writable := true }
  let (memApplied, setResult) :=
    match dispatched? with
    | some request => Fuse.Mem.handleRequest mem0 request
    | none => (mem0, (Except.error Errno.inval : Except Errno Reply))
  let getRequest := wsRequest 6002 1
    (RequestBody.getxattr { size := 3, padding := 0 } xattrName)
  let (_, getResult) := Fuse.Mem.handleRequest memApplied getRequest
  let memCases : List CheckCase :=
    [ checkEq "legacy SETXATTR applied to Mem succeeds"
        (Except.ok Reply.empty) setResult
    , checkEq "legacy GETXATTR returns exact value"
        (Except.ok (.data xattrValue)) getResult
    ]
  let extendedStep := Session.onMessage
    (setxattrNegotiatedState setxattrExtFlag setxattrExtFlag)
    (wsRawFrame 21 6003 1 (setxattrExtendedBody 0 xattrName xattrValue))
  let extendedCases := setxattrDispatchCases "negotiated extended SETXATTR"
    extendedStep compatHeader xattrName xattrValue 6003 1
  let shortName : ByteArray := "u".toUTF8
  let shortStep := Session.onMessage (setxattrNegotiatedState 0 0)
    (wsRawFrame 21 6004 1 (setxattrCompatBody 0 shortName xattrValue))
  let shortCases := setxattrDispatchCases "short-name compat SETXATTR"
    shortStep compatHeader shortName xattrValue 6004 1
  { name := "XS3"
    cases := legacyCases ++ memCases ++ extendedCases ++ shortCases }

def xs4Group : CheckGroup :=
  let xattrName : ByteArray := "user.smoke".toUTF8
  let legacyMismatchName : ByteArray := "user.smo".toUTF8
  let xattrValue : ByteArray := bytesOf [0x76, 0x61, 0x6c]
  let shortName : ByteArray := "u".toUTF8
  let compatHeader : SetxattrIn :=
    { size := 3, flags := 0, setxattrFlags := 0, padding := 0 }
  let noOffer := Session.onMessage
    (Session.init { supportedFlags := setxattrExtFlag })
    (setxattrExtInitBytes 6101 0)
  let offer := Session.onMessage
    (Session.init { supportedFlags := setxattrExtFlag })
    (setxattrExtInitBytes 6102 setxattrExtFlag)
  let unsupported := Session.onMessage
    (Session.init { supportedFlags := 0 })
    (setxattrExtInitBytes 6103 setxattrExtFlag)
  let initControl : List CheckCase :=
    [ checkEq "INIT reply flags omit unoffered extension" (some (0 : UInt32))
        (setxattrInitFlagsOf noOffer)
    , checkEq "INIT reply flags carry negotiated extension"
        (some setxattrExtFlag) (setxattrInitFlagsOf offer)
    , checkEq "INIT reply flags omit unsupported extension" (some (0 : UInt32))
        (setxattrInitFlagsOf unsupported)
    ]
  let negotiatedState := setxattrNegotiatedState setxattrExtFlag setxattrExtFlag
  let plainState := setxattrNegotiatedState 0 0
  let extendedControlStep := Session.onMessage negotiatedState
    (wsRawFrame 21 6111 1 (setxattrExtendedBody 0 xattrName xattrValue))
  let extendedControlCases := setxattrDispatchCases
    "negotiated extended layout control" extendedControlStep compatHeader xattrName
    xattrValue 6111 1
  let mismatchNegotiatedLegacyStep := Session.onMessage negotiatedState
    (wsRawFrame 21 6112 1 (setxattrCompatBody 0 legacyMismatchName xattrValue))
  let mismatchNegotiatedLegacyCases := setxattrRefusalCases
    "negotiated extension with legacy frame" mismatchNegotiatedLegacyStep 6112
  let mismatchPlainExtendedStep := Session.onMessage plainState
    (wsRawFrame 21 6113 1 (setxattrExtendedBody 0 xattrName xattrValue))
  let mismatchPlainExtendedCases := setxattrRefusalCases
    "unnegotiated session with extended frame" mismatchPlainExtendedStep 6113
  let shortCompatStep := Session.onMessage plainState
    (wsRawFrame 21 6114 1 (setxattrCompatBody 0 shortName xattrValue))
  let shortCompatCases := setxattrDispatchCases
    "short-name legacy compat control" shortCompatStep compatHeader shortName
    xattrValue 6114 1
  { name := "XS4"
    cases := initControl ++ extendedControlCases ++ mismatchNegotiatedLegacyCases ++
      mismatchPlainExtendedCases ++ shortCompatCases }

-- XS5 ------------------------------------------------------------------------------------------

def xs5Group : CheckGroup :=
  let fresh := Session.init {}
  let initState (supported initFlags : UInt32) : State :=
    (Session.onMessage (Session.init { supportedFlags := supported })
      (encodeRequest (mkRequest 1 0
        (.init { major := 7, minor := 50, maxReadahead := 262144, flags := initFlags, flags2 := 0 })))).state
  let noOffer := initState Fuse.setxattrExt 0
  let offeredStep := Session.onMessage
    (Session.init { supportedFlags := Fuse.setxattrExt })
    (encodeRequest (mkRequest 1 0
      (.init { major := 7, minor := 50, maxReadahead := 262144, flags := Fuse.setxattrExt, flags2 := 0 })))
  let offered := offeredStep.state
  let unsupported := initState 0 Fuse.setxattrExt
  let offeredReplyFlags : Option UInt32 :=
    match offeredStep.actions with
    | [Action.reply _ (.ok (.init out))] => some out.flags
    | _ => none
  { name := "XS5"
    cases :=
      [ checkEq "State.negotiatedFlags is 0 before INIT" (0 : UInt32)
          fresh.negotiatedFlags
      , checkEq "State.negotiatedFlags omits unoffered extension" (0 : UInt32)
          noOffer.negotiatedFlags
      , checkEq "State.negotiatedFlags carries negotiated extension"
          Fuse.setxattrExt offered.negotiatedFlags
      , checkEq "State.negotiatedFlags omits unsupported extension" (0 : UInt32)
          unsupported.negotiatedFlags
      , checkEq "INIT reply flags carry negotiated extension"
          (some Fuse.setxattrExt) offeredReplyFlags
      ] }

def main : IO Unit := do
  let groups :=
    [ fs1Group, fs2Group, fs3Group, fs4Group, fs5Group, fs6Group, fs7Group
    , fs8Group, fs9Group, fs10Group, fs11Group, fs12Group, fs13Group, fs14Group
    , fs15Group, fs16Group, fs17Group, fs18Group, fs19Group
    , fs20Group, fs21Group, fs22Group, notificationGroup
    , ws1Group, ws2Group, ws3Group, ws4Group, ws5Group, ws6Group, ws7Group
    , xs1Group, xs2Group, xs3Group, xs4Group, xs5Group
    ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseSessionCheck

def main : IO Unit := FuseSessionCheck.main
