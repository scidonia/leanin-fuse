import Fuse
import Std

/-!
# `FuseNotificationCheck`

Executable checks for kernel invalidation notifications: the C fixture compiled against
the active `<linux/fuse.h>` is the independent layout authority for the payload structs, constants,
and assembled unique-0 frames; Lean checks cover framing, malformed inputs, request validation,
session gating, state immutability, and the zero-validity staleness policy. Run as
`lake env lean --run tests/FuseNotificationCheck.lean`.
-/

namespace FuseNotificationCheck

open Fuse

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

def parseLine (line : String) : Option (String × String) :=
  match line.splitOn "=" with
  | [k, v] => some (k, v)
  | _ => none

def lookup? : List (String × String) → String → Option String
  | [], _ => none
  | (k, v) :: rest, key => if k == key then some v else lookup? rest key

def hexNibble (c : Char) : Option Nat :=
  let n := c.toNat
  if n ≥ 48 && n ≤ 57 then some (n - 48)
  else if n ≥ 97 && n ≤ 102 then some (n - 97 + 10)
  else if n ≥ 65 && n ≤ 70 then some (n - 65 + 10)
  else none

def hexToBytes (s : String) : Option ByteArray := do
  let rec go : List Char → Option (List UInt8)
    | [] => some []
    | a :: b :: rest => do
        let hi ← hexNibble a
        let lo ← hexNibble b
        let tail ← go rest
        pure (UInt8.ofNat (hi * 16 + lo) :: tail)
    | [_] => none
  let xs ← go s.toList
  pure (ByteArray.mk xs.toArray)

def runAbiFixture : IO (List (String × String)) := do
  let script :=
    "set -euo pipefail; tmp=$(mktemp); trap 'rm -f \"$tmp\"' EXIT; " ++
    "gcc -std=c11 -Wall -Wextra -o \"$tmp\" tests/abi/fuse_abi.c; \"$tmp\""
  let out ← IO.Process.output { cmd := "bash", args := #["-c", script] }
  if out.exitCode != 0 then
    throw (IO.userError s!"ABI fixture failed ({out.exitCode}): {out.stderr}")
  pure ((out.stdout.splitOn "\n").filterMap parseLine)

def fixtureBytes (pairs : List (String × String)) (key : String) : Option ByteArray :=
  (lookup? pairs key).bind hexToBytes

def decodeCheck [BEq α] [Repr α] (pairs : List (String × String)) (key : String)
    (decode : ByteArray → Except Fuse.DecodeError α) (expected : α) : CheckCase :=
  match fixtureBytes pairs key with
  | none =>
    { label := s!"decode {key}", passed := false, detail := s!"fixture {key} missing or malformed" }
  | some bytes =>
    match decode bytes with
    | .ok actual => checkEq s!"decode {key}" expected actual
    | .error err => { label := s!"decode {key}", passed := false, detail := s!"decode error {repr err}" }

def encodeCheck (pairs : List (String × String)) (key : String) (encode : α → ByteArray)
    (sample : α) : CheckCase :=
  match fixtureBytes pairs key with
  | none =>
    { label := s!"encode {key}", passed := false, detail := s!"fixture {key} missing or malformed" }
  | some bytes => checkEq s!"encode {key}" bytes.toList (encode sample).toList

def sizeCheck (pairs : List (String × String)) (key : String) (expected : Nat) : CheckCase :=
  match lookup? pairs s!"size.{key}" with
  | none => { label := s!"size {key}", passed := false, detail := "missing size line" }
  | some s =>
    match s.toNat? with
    | none => { label := s!"size {key}", passed := false, detail := s!"not a number: {s}" }
    | some actual => checkEq s!"size {key}" expected actual

def natFixtureCheck (pairs : List (String × String)) (label : String) (key : String)
    (expected : Nat) : CheckCase :=
  match lookup? pairs key with
  | none => { label, passed := false, detail := s!"missing {key} line" }
  | some s =>
    match s.toNat? with
    | none => { label, passed := false, detail := s!"{key} is not a number: {s}" }
    | some actual => checkEq label expected actual

def constCheck (pairs : List (String × String)) (key : String) (operand : String)
    (expected : Nat) : CheckCase :=
  let label := s!"{key} equals {operand}"
  match lookup? pairs key with
  | none =>
    { label := label, passed := false, detail := s!"fixture {key} missing; {operand} = {expected}" }
  | some s =>
    match s.toNat? with
    | none =>
      { label := label, passed := false
        detail := s!"fixture {key} is not a number: {s}; {operand} = {expected}" }
    | some actual => checkEq label expected actual

def checkMalformed (label : String) (result : Except Fuse.DecodeError α) : CheckCase :=
  match result with
  | .error (.malformed _) => { label, passed := true, detail := "" }
  | .error (.truncated _ _) =>
    { label, passed := false, detail := "expected malformed, observed truncated" }
  | .ok _ => { label, passed := false, detail := "expected malformed, observed ok" }

def truncatedAtCheck (label : String) (expectedNeeded expectedAvailable : Nat)
    (result : Except Fuse.DecodeError α) : CheckCase :=
  match result with
  | .error (.truncated needed available) =>
    if needed == expectedNeeded && available == expectedAvailable then
      { label, passed := true, detail := "" }
    else
      { label, passed := false
        detail := s!"expected truncated needed={expectedNeeded} available={expectedAvailable}, " ++
          s!"observed needed={needed} available={available}" }
  | .error (.malformed reason) =>
    { label, passed := false, detail := s!"expected truncated, observed malformed ({reason})" }
  | .ok _ => { label, passed := false, detail := "expected truncated, observed ok" }

-- wire layouts and fixture agreement -----------------------------------------------------------

def sampleInvalInodeOut : InvalInodeOut :=
  { ino := 0x0102030405060708, off := -2, len := 0x1122334455667788 }

def sampleInvalEntryOut : InvalEntryOut :=
  { parent := 0x2122232425262728, namelen := 3, flags := 0x31323334 }

def sampleInvalInodeFramePayload : InvalInodeOut :=
  { ino := 0x0102030405060708, off := 0x1112131415161718, len := 0x1122334455667788 }

def sampleInodeInvalidation : Invalidation :=
  .inode 0x0102030405060708 0x1112131415161718 0x1122334455667788

def sampleEntryInvalidation : Invalidation :=
  .entry 0x2122232425262728 "abc".toUTF8

def encodeNotificationForCase (pairs : List (String × String)) (key : String)
    (invalidation : Invalidation) : CheckCase :=
  match fixtureBytes pairs key with
  | none =>
    { label := s!"encode frame {key}", passed := false,
      detail := s!"fixture {key} missing or malformed" }
  | some bytes =>
    match encodeNotification invalidation with
    | .ok encoded => checkEq s!"encode frame {key}" bytes.toList encoded.toList
    | .error err =>
      { label := s!"encode frame {key}", passed := false, detail := s!"error {repr err}" }

def wireGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "wire and fixture"
    cases :=
      [ sizeCheck pairs "fuse_notify_inval_inode_out" invalInodeOutSize
      , sizeCheck pairs "fuse_notify_inval_entry_out" invalEntryOutSize
      , checkEq "invalInodeOutSize is 24" 24 invalInodeOutSize
      , checkEq "invalEntryOutSize is 16" 16 invalEntryOutSize
      , natFixtureCheck pairs "offset inode.ino" "offset.fuse_notify_inval_inode_out.ino" 0
      , natFixtureCheck pairs "offset inode.off" "offset.fuse_notify_inval_inode_out.off" 8
      , natFixtureCheck pairs "offset inode.len" "offset.fuse_notify_inval_inode_out.len" 16
      , natFixtureCheck pairs "offset entry.parent" "offset.fuse_notify_inval_entry_out.parent" 0
      , natFixtureCheck pairs "offset entry.namelen"
          "offset.fuse_notify_inval_entry_out.namelen" 8
      , natFixtureCheck pairs "offset entry.flags" "offset.fuse_notify_inval_entry_out.flags" 12
      , constCheck pairs "const.FUSE_NOTIFY_INVAL_INODE" "notifyInvalInode.toNat"
          notifyInvalInode.toNat
      , constCheck pairs "const.FUSE_NOTIFY_INVAL_ENTRY" "notifyInvalEntry.toNat"
          notifyInvalEntry.toNat
      , checkEq "notifyInvalInode is 2" (2 : UInt32) notifyInvalInode
      , checkEq "notifyInvalEntry is 3" (3 : UInt32) notifyInvalEntry
      , decodeCheck pairs "hex.fuse_notify_inval_inode_out"
          (decodeInvalInodeOut · 0) sampleInvalInodeOut
      , encodeCheck pairs "hex.fuse_notify_inval_inode_out"
          encodeInvalInodeOut sampleInvalInodeOut
      , decodeCheck pairs "hex.fuse_notify_inval_entry_out"
          (decodeInvalEntryOut · 0) sampleInvalEntryOut
      , encodeCheck pairs "hex.fuse_notify_inval_entry_out"
          encodeInvalEntryOut sampleInvalEntryOut
      , decodeCheck pairs "hex.fuse_notify_inval_inode_frame" decodeNotification
          sampleInodeInvalidation
      , encodeNotificationForCase pairs "hex.fuse_notify_inval_inode_frame"
          sampleInodeInvalidation
      , decodeCheck pairs "hex.fuse_notify_inval_entry_frame" decodeNotification
          sampleEntryInvalidation
      , encodeNotificationForCase pairs "hex.fuse_notify_inval_entry_frame"
          sampleEntryInvalidation
      ] }

-- framing, round-trip, malformed frames --------------------------------------------------------

def sampleFrame (len : Nat) (error : Int32) (unique : UInt64) (payload : ByteArray) :
    ByteArray :=
  (encodeOutHeader { len := UInt32.ofNat len, error, unique }).append payload

def zeroBytes (n : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (0 : UInt8))

def inodePayload : ByteArray := encodeInvalInodeOut sampleInvalInodeFramePayload

def entryPayloadWith (namelen : UInt32) (nameBytes : ByteArray) : ByteArray :=
  (encodeInvalEntryOut
    { parent := 0x2122232425262728, namelen, flags := 0 }).append nameBytes

def entryPayloadWithNul (namelen : UInt32) (nameBytes : ByteArray) : ByteArray :=
  (entryPayloadWith namelen nameBytes).append (ByteArray.mk #[(0 : UInt8)])

def framingGroup : CheckGroup :=
  let entryInvalidation : Invalidation := .entry 0x2122232425262728 "name".toUTF8
  let inodeInvalidation : Invalidation :=
    .inode 0x0102030405060708 0x1112131415161718 0x1122334455667788
  let entryEncoded := encodeNotification entryInvalidation
  let inodeEncoded := encodeNotification inodeInvalidation
  let headerCheck (label : String) (encoded : Except InvalidationError ByteArray)
      (expectedCode : UInt32) (expectedPayload : ByteArray) : CheckCase :=
    match encoded with
    | .error err => failCase label s!"encode error {repr err}"
    | .ok bytes =>
      match decodeOutHeader bytes 0 with
      | .error err => failCase label s!"header decode error {repr err}"
      | .ok header =>
        let expected : OutHeader :=
          { len := UInt32.ofNat (outHeaderSize + expectedPayload.size)
            error := Int32.ofUInt32 expectedCode, unique := 0 }
        if header == expected &&
            (bytes.extract outHeaderSize bytes.size).toList == expectedPayload.toList then
          { label, passed := true, detail := "" }
        else
          failCase label s!"header {repr header}, expected {repr expected}"
  let entryPayloadCase : CheckCase :=
    match entryEncoded with
    | .ok bytes =>
      match decodeInvalEntryOut bytes outHeaderSize with
      | .ok struct =>
        if struct == { parent := 0x2122232425262728, namelen := 4, flags := 0 } &&
            (bytes.extract (outHeaderSize + invalEntryOutSize) bytes.size).toList ==
              ((entryPayloadWithNul 4 "name".toUTF8).extract invalEntryOutSize
                (invalEntryOutSize + 5)).toList then
          { label := "entry payload binds namelen and trailing name bytes and NUL", passed := true, detail := "" }
        else
          failCase "entry payload binds namelen and trailing name bytes and NUL"
            s!"struct {repr struct}, bytes {repr bytes.toList}"
      | .error err => failCase "entry payload binds namelen and trailing name bytes and NUL"
          s!"decode error {repr err}"
    | .error err => failCase "entry payload binds namelen and trailing name bytes and NUL"
        s!"encode error {repr err}"
  let inodePayloadCase : CheckCase :=
    match inodeEncoded with
    | .ok bytes =>
      checkEq "inode payload binds struct" (Except.ok sampleInvalInodeFramePayload)
        (decodeInvalInodeOut bytes outHeaderSize)
    | .error err => failCase "inode payload binds struct" s!"encode error {repr err}"
  { name := "framing and malformed"
    cases :=
      [ headerCheck "entry frame header is unique-0 code 3 len 16+21" entryEncoded
          notifyInvalEntry (entryPayloadWithNul 4 "name".toUTF8)
      , headerCheck "inode frame header is unique-0 code 2 len 16+24" inodeEncoded
          notifyInvalInode inodePayload
      , entryPayloadCase
      , inodePayloadCase
      , checkEq "entry frame round-trips" (Except.ok entryInvalidation)
          (match entryEncoded with
           | .ok bytes => decodeNotification bytes
           | .error _ => .error (.malformed "encode failed"))
      , checkEq "inode frame round-trips" (Except.ok inodeInvalidation)
          (match inodeEncoded with
           | .ok bytes => decodeNotification bytes
           | .error _ => .error (.malformed "encode failed"))
      , truncatedAtCheck "notification header truncated" outHeaderSize 15
          (decodeNotification (zeroBytes 15))
      , truncatedAtCheck "inode payload truncated" (outHeaderSize + invalInodeOutSize) 26
          (decodeNotification (sampleFrame 26 (Int32.ofUInt32 notifyInvalInode) 0
            (zeroBytes 10)))
      , truncatedAtCheck "entry struct truncated" (outHeaderSize + invalEntryOutSize) 24
          (decodeNotification (sampleFrame 24 (Int32.ofUInt32 notifyInvalEntry) 0
            (zeroBytes 8)))
      , checkMalformed "wrong unique refused"
          (decodeNotification (sampleFrame 40 (Int32.ofUInt32 notifyInvalInode) 7 inodePayload))
      , checkMalformed "declared len mismatch refused"
          (decodeNotification (sampleFrame 41 (Int32.ofUInt32 notifyInvalInode) 0 inodePayload))
      , checkMalformed "unknown notify code 1 refused"
          (decodeNotification (sampleFrame 40 (Int32.ofUInt32 1) 0 inodePayload))
      , checkMalformed "unknown notify code 99 refused"
          (decodeNotification (sampleFrame 40 (Int32.ofUInt32 99) 0 inodePayload))
      , checkMalformed "inode payload extra byte refused"
          (decodeNotification (sampleFrame 41 (Int32.ofUInt32 notifyInvalInode) 0
            (inodePayload.append (ByteArray.mk #[0]))))
      , truncatedAtCheck "entry missing trailing NUL refused" 36 35
          (decodeNotification (sampleFrame 35 (Int32.ofUInt32 notifyInvalEntry) 0
            (entryPayloadWith 3 "abc".toUTF8)))
      , truncatedAtCheck "entry namelen larger than supplied bytes" 37 35
          (decodeNotification (sampleFrame 35 (Int32.ofUInt32 notifyInvalEntry) 0
            (entryPayloadWith 4 "abc".toUTF8)))
      , checkMalformed "entry non-NUL trailing byte refused"
          (decodeNotification (sampleFrame 36 (Int32.ofUInt32 notifyInvalEntry) 0
            (entryPayloadWith 3 "abcx".toUTF8)))
      ] }

-- validation and adapter-facing emission -------------------------------------------------------

def validationGroup : CheckGroup :=
  let st45 :=
    let root : InitIn :=
      { major := 7, minor := 45, maxReadahead := 8192, flags := 0, flags2 := 0 }
    (Session.onMessage (Session.init {})
      (encodeRequest
        { header :=
            { len := 0, opcode := 0, unique := 1, nodeid := 0, uid := 0, gid := 0, pid := 0,
              totalExtlen := 0, padding := 0 }
          body := .init root })).state
  let longName : ByteArray := ByteArray.mk (Array.replicate 256 (97 : UInt8))
  let maxName : ByteArray := ByteArray.mk (Array.replicate 255 (97 : UInt8))
  let entryRequest : Invalidation := .entry 7 "name".toUTF8
  let inodeRequest : Invalidation := .inode 9 0 0
  let validChecks (label : String) (invalidation : Invalidation)
      (payloadSize : Nat) (code : UInt32) : List CheckCase :=
    let validateCase : CheckCase :=
      match validateInvalidation invalidation with
      | .ok validated => checkEq s!"{label} validates to input" invalidation validated.invalidation
      | .error err => failCase s!"{label} validates to input" s!"error {repr err}"
    let encodeCases : List CheckCase :=
      match encodeNotification invalidation with
      | .error err => [failCase s!"{label} encodes" s!"error {repr err}"]
      | .ok bytes =>
        let headerCase : CheckCase :=
          match decodeOutHeader bytes 0 with
          | .ok header =>
            checkEq s!"{label} header unique-0 code {code} len {outHeaderSize + payloadSize}"
              ({ len := UInt32.ofNat (outHeaderSize + payloadSize)
                 error := Int32.ofUInt32 code, unique := 0 } : OutHeader)
              header
          | .error err => failCase s!"{label} header" s!"decode error {repr err}"
        let lengthCase :=
          checkEq s!"{label} encoded length" (outHeaderSize + payloadSize) bytes.size
        let decodeCase :=
          checkEq s!"{label} decodes to input"
            (Except.ok invalidation : Except DecodeError Invalidation)
            (decodeNotification bytes)
        [headerCase, lengthCase, decodeCase]
    validateCase :: encodeCases
  let rejected (label : String) (invalidation : Invalidation)
      (expected : InvalidationError) : List CheckCase :=
    [ checkExceptByteEq s!"{label} encode error"
        (Except.error expected : Except InvalidationError ByteArray)
        (encodeNotification invalidation)
    , checkExceptByteEq s!"{label} validate error"
        (Except.error expected : Except InvalidationError ValidatedInvalidation)
        (validateInvalidation invalidation)
    ]
  let frameOfSession (label : String) (invalidation : Invalidation)
      (payloadSize : Nat) (code : UInt32) : List CheckCase :=
    let first := Session.notificationFrame st45 invalidation
    let second := Session.notificationFrame st45 invalidation
    match first, second with
    | .error e, _ => [failCase s!"{label} session frame" s!"error {repr e}"]
    | _, .error e => [failCase s!"{label} session repeated frame" s!"error {repr e}"]
    | .ok bytes, .ok repeated =>
      let matchesEncode : CheckCase :=
        match encodeNotification invalidation with
        | .ok expected =>
          checkEq s!"{label} equals encodeNotification" expected.toList bytes.toList
        | .error e => failCase s!"{label} equals encodeNotification" s!"error {repr e}"
      let headerCase : CheckCase :=
        match decodeOutHeader bytes 0 with
        | .ok header =>
          checkEq s!"{label} header unique-0 code {code} len {outHeaderSize + payloadSize}"
            ({ len := UInt32.ofNat (outHeaderSize + payloadSize)
               error := Int32.ofUInt32 code, unique := 0 } : OutHeader)
            header
        | .error e => failCase s!"{label} header" s!"decode error {repr e}"
      [ matchesEncode
      , headerCase
      , checkEq s!"{label} repeated call identical" bytes.toList repeated.toList
      , checkEq s!"{label} decode binds operands"
          (Except.ok invalidation : Except DecodeError Invalidation)
          (decodeNotification bytes)
      ]
  let validCases :=
    validChecks "valid entry name" entryRequest 21 notifyInvalEntry ++
    validChecks "valid entry ab-less" (.entry 7 "ab-less".toUTF8) 24 notifyInvalEntry ++
    validChecks "valid entry 255-byte name" (.entry 7 maxName) 272 notifyInvalEntry ++
    validChecks "valid inode len 0" inodeRequest 24 notifyInvalInode ++
    validChecks "valid inode large range"
      (.inode 9 0x0011223344556677 0x0102030405060708) 24 notifyInvalInode
  let invalidCases :=
    rejected "zero parent" (.entry 0 "name".toUTF8) .zeroParent ++
    rejected "empty name" (.entry 7 (ByteArray.mk #[])) .emptyName ++
    rejected "NUL in name" (.entry 7 (ByteArray.mk #[97, 0, 98])) .nameContainsNul ++
    rejected "slash in name" (.entry 7 "a/b".toUTF8) .nameContainsSlash ++
    rejected "256-byte name" (.entry 7 longName) (.nameTooLong 256) ++
    rejected "zero ino" (.inode 0 0 0) .zeroIno ++
    rejected "negative off" (.inode 9 (-1) 0) (.negativeOffset (-1)) ++
    rejected "negative len" (.inode 9 0 (-1)) (.negativeLength (-1))
  let sessionCases :=
    frameOfSession "session entry frame" entryRequest 21 notifyInvalEntry ++
    frameOfSession "session inode frame" inodeRequest 24 notifyInvalInode ++
    [ checkEq "session emission keeps phase" Session.Phase.initialized
        (Session.phase st45)
    , checkEq "session emission keeps pending uniques" ([] : List UInt64)
        (Session.pendingUniques st45)
    ]
  { name := "validation and emission"
    cases := validCases ++ invalidCases ++ sessionCases }

-- staleness policy -----------------------------------------------------------------------------

def stalenessGroup : CheckGroup :=
  let sampleAttr : Attr :=
    { ino := 1, size := 2, blocks := 3, atime := 4, mtime := 5, ctime := 6,
      atimensec := 7, mtimensec := 8, ctimensec := 9, mode := 10, nlink := 11,
      uid := 12, gid := 13, rdev := 14, blksize := 15, flags := 16 }
  let entry : EntryOut :=
    { nodeid := 31, generation := 32, entryValid := 100, attrValid := 200,
      entryValidNsec := 300, attrValidNsec := 400, attr := sampleAttr }
  let attr : AttrOut :=
    { attrValid := 500, attrValidNsec := 600, dummy := 43, attr := sampleAttr }
  let policy := Session.zeroValidityPolicy
  let appliedEntry := Session.applyEntryValidity policy entry
  let appliedAttr := Session.applyAttrValidity policy attr
  { name := "staleness policy"
    cases :=
      [ checkEq "zero policy entryValid" (0 : UInt64) policy.entryValid
      , checkEq "zero policy entryValidNsec" (0 : UInt32) policy.entryValidNsec
      , checkEq "zero policy attrValid" (0 : UInt64) policy.attrValid
      , checkEq "zero policy attrValidNsec" (0 : UInt32) policy.attrValidNsec
      , checkEq "entry validity fields zeroed"
          ({ nodeid := 31, generation := 32, entryValid := 0, attrValid := 0,
             entryValidNsec := 0, attrValidNsec := 0, attr := sampleAttr } : EntryOut)
          appliedEntry
      , checkEq "entry nodeid preserved" (31 : UInt64) appliedEntry.nodeid
      , checkEq "entry attr preserved" sampleAttr appliedEntry.attr
      , checkEq "attr validity fields zeroed"
          ({ attrValid := 0, attrValidNsec := 0, dummy := 43, attr := sampleAttr } : AttrOut)
          appliedAttr
      , checkEq "attr dummy preserved" (43 : UInt32) appliedAttr.dummy
      , checkEq "attr payload preserved" sampleAttr appliedAttr.attr
      ] }

-- session gating -------------------------------------------------------------------------------

def initWithMinor (kernelMinor : UInt32) : Session.State :=
  let root : InitIn :=
    { major := 7, minor := kernelMinor, maxReadahead := 8192, flags := 0, flags2 := 0 }
  (Session.onMessage (Session.init {})
    (encodeRequest
      { header :=
          { len := 0, opcode := 0, unique := 1, nodeid := 0, uid := 0, gid := 0, pid := 0,
            totalExtlen := 0, padding := 0 }
        body := .init root })).state

def destroyedOf (state : Session.State) : Session.State :=
  (Session.onMessage state
    (encodeRequest
      { header :=
          { len := 0, opcode := 0, unique := 2, nodeid := 0, uid := 0, gid := 0, pid := 0,
            totalExtlen := 0, padding := 0 }
        body := .destroy })).state

def gatingGroup : CheckGroup :=
  let invalidUninit := Session.init {}
  let st11 := initWithMinor 11
  let st12 := initWithMinor 12
  let st45 := initWithMinor 45
  let stDestroyed := destroyedOf st45
  let request : Invalidation := .entry 7 "name".toUTF8
  let refusal (label : String) (state : Session.State) (expected : Session.NotificationError) :
      CheckCase :=
    checkExceptByteEq label
      (Except.error expected : Except Session.NotificationError ByteArray)
      (Session.notificationFrame state request)
  let accepted (label : String) (state : Session.State) : CheckCase :=
    checkBool label
      (match Session.notificationFrame state request with | .ok _ => true | .error _ => false)
  { name := "session gating"
    cases :=
      [ checkBool "notificationsNegotiated false before INIT"
          (!Session.notificationsNegotiated invalidUninit)
      , checkBool "notificationsNegotiated false minor 11"
          (!Session.notificationsNegotiated st11)
      , checkBool "notificationsNegotiated true minor 12"
          (Session.notificationsNegotiated st12)
      , checkBool "notificationsNegotiated true minor 45"
          (Session.notificationsNegotiated st45)
      , checkBool "notificationsNegotiated false destroyed"
          (!Session.notificationsNegotiated stDestroyed)
      , refusal "uninitialized session unavailable" invalidUninit .unavailable
      , refusal "destroyed session unavailable" stDestroyed .unavailable
      , refusal "minor 11 protocolUnsupported" st11 .protocolUnsupported
      , accepted "minor 12 accepted" st12
      , accepted "minor 45 accepted" st45
      , checkEq "destroyed phase persisted" Session.Phase.destroyed
          (Session.phase stDestroyed)
      , checkEq "uninitialized phase persisted" Session.Phase.uninitialized
          (Session.phase invalidUninit)
      , checkEq "minor 11 phase persisted" Session.Phase.initialized
          (Session.phase st11)
      , checkEq "emission leaves pending uniques empty" ([] : List UInt64)
          (Session.pendingUniques st45)
      ] }

def requestBytes (unique : UInt64) (body : RequestBody) : ByteArray :=
  encodeRequest
    { header :=
        { len := 0, opcode := 0, unique, nodeid := 5, uid := 0, gid := 0, pid := 0,
          totalExtlen := 0, padding := 0 }
      body }

def decodeRequestOrUnknown (bytes : ByteArray) : Request :=
  match decodeRequest bytes with
  | .ok request => request
  | .error _ =>
    { header :=
        { len := 0, opcode := 0, unique := 0, nodeid := 0, uid := 0, gid := 0, pid := 0,
          totalExtlen := 0, padding := 0 }
      body := .unknown 0 }

def interleavedGroup : CheckGroup :=
  let ctlInit := initWithMinor 45
  let notifyInit := initWithMinor 45
  let entryInv : Invalidation := .entry 7 "name".toUTF8
  let inodeInv : Invalidation := .inode 9 0 0
  let getattrBytes := requestBytes 10 (.getattr { getattrFlags := 1, dummy := 2, fh := 3 })
  let lookupBytes := requestBytes 11 (.lookup "child".toUTF8)
  let getattrRequest := decodeRequestOrUnknown getattrBytes
  let lookupRequest := decodeRequestOrUnknown lookupBytes
  let frameChecks (label : String) (frame : Except Session.NotificationError ByteArray)
      (invalidation : Invalidation) (code : UInt32) (payloadSize : Nat) : List CheckCase :=
    match frame with
    | .error err => [failCase label s!"notification error {repr err}"]
    | .ok bytes =>
      let headerCase : CheckCase :=
        match decodeOutHeader bytes 0 with
        | .ok header =>
          checkEq s!"{label} header unique-0"
            ({ len := UInt32.ofNat (outHeaderSize + payloadSize)
               error := Int32.ofUInt32 code, unique := 0 } : OutHeader)
            header
        | .error err => failCase s!"{label} header" s!"decode error {repr err}"
      [ headerCase
      , checkEq s!"{label} length binds frame size" (outHeaderSize + payloadSize) bytes.size
      , checkEq s!"{label} decoded payload equals request"
          (Except.ok invalidation : Except DecodeError Invalidation)
          (decodeNotification bytes)
      ]
  let notifyEntry1 := Session.notificationFrame notifyInit entryInv
  let notifyInode1 := Session.notificationFrame notifyInit inodeInv
  let ctlGetattr := Session.onMessage ctlInit getattrBytes
  let notifiedGetattr := Session.onMessage notifyInit getattrBytes
  let ctlReply := Session.onReply ctlGetattr.state 10 (.ok .empty)
  let notifiedReply := Session.onReply notifiedGetattr.state 10 (.ok .empty)
  let notifyEntry2 := Session.notificationFrame notifiedReply.state entryInv
  let ctlLookup := Session.onMessage ctlReply.state lookupBytes
  let notifiedLookup := Session.onMessage notifiedReply.state lookupBytes
  let phasesOf (st1 st2 st3 : Session.State) : List Session.Phase :=
    [Session.phase st1, Session.phase st2, Session.phase st3]
  let pendingOf (st1 st2 st3 : Session.State) : List (List UInt64) :=
    [Session.pendingUniques st1, Session.pendingUniques st2, Session.pendingUniques st3]
  let controlActions := ctlGetattr.actions ++ ctlReply.actions ++ ctlLookup.actions
  let notifiedActions :=
    notifiedGetattr.actions ++ notifiedReply.actions ++ notifiedLookup.actions
  { name := "interleaved emission"
    cases :=
      frameChecks "NN5 first entry frame" notifyEntry1 entryInv notifyInvalEntry 21 ++
      frameChecks "NN5 inode frame" notifyInode1 inodeInv notifyInvalInode 24 ++
      frameChecks "NN5 repeated entry frame" notifyEntry2 entryInv notifyInvalEntry 21 ++
      [ checkEq "NN5 GETATTR dispatch action"
          ([Session.Action.dispatch getattrRequest] : List Session.Action)
          notifiedGetattr.actions
      , checkEq "NN5 GETATTR dispatch matches control"
          ctlGetattr.actions notifiedGetattr.actions
      , checkEq "NN5 GETATTR pending is [10]" ([10] : List UInt64)
          (Session.pendingUniques notifiedGetattr.state)
      , checkEq "NN5 reply action"
          ([Session.Action.reply 10 (.ok .empty)] : List Session.Action)
          notifiedReply.actions
      , checkEq "NN5 reply matches control" ctlReply.actions notifiedReply.actions
      , checkEq "NN5 reply clears pending" ([] : List UInt64)
          (Session.pendingUniques notifiedReply.state)
      , checkEq "NN5 LOOKUP dispatch action"
          ([Session.Action.dispatch lookupRequest] : List Session.Action)
          notifiedLookup.actions
      , checkEq "NN5 LOOKUP dispatch matches control"
          ctlLookup.actions notifiedLookup.actions
      , checkEq "NN5 LOOKUP pending is [11]" ([11] : List UInt64)
          (Session.pendingUniques notifiedLookup.state)
      , checkEq "NN5 full action stream equals notification-free"
          controlActions notifiedActions
      , checkEq "NN5 phase sequence equals notification-free"
          (phasesOf ctlGetattr.state ctlReply.state ctlLookup.state)
          (phasesOf notifiedGetattr.state notifiedReply.state notifiedLookup.state)
      , checkEq "NN5 pending sequence equals notification-free"
          (pendingOf ctlGetattr.state ctlReply.state ctlLookup.state)
          (pendingOf notifiedGetattr.state notifiedReply.state notifiedLookup.state)
      , checkEq "NN5 phase sequence is initialized throughout"
          ([Session.Phase.initialized, Session.Phase.initialized,
            Session.Phase.initialized] : List Session.Phase)
          (phasesOf notifiedGetattr.state notifiedReply.state notifiedLookup.state)
      , checkEq "NN5 pending sequence is [10], [], [11]"
          ([[10], [], [11]] : List (List UInt64))
          (pendingOf notifiedGetattr.state notifiedReply.state notifiedLookup.state)
      , checkEq "NN5 emission keeps phase initialized before GETATTR"
          Session.Phase.initialized (Session.phase notifyInit)
      , checkEq "NN5 emission keeps pending empty before GETATTR"
          ([] : List UInt64) (Session.pendingUniques notifyInit)
      , checkEq "NN5 emission keeps phase initialized after reply"
          Session.Phase.initialized (Session.phase notifiedReply.state)
      , checkEq "NN5 emission keeps pending empty after reply"
          ([] : List UInt64) (Session.pendingUniques notifiedReply.state)
      ] }

def main : IO Unit := do
  let pairs ← runAbiFixture
  let groups :=
    [ wireGroup pairs
    , framingGroup
    , validationGroup
    , stalenessGroup
    , gatingGroup
    , interleavedGroup
    ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseNotificationCheck

def main : IO Unit := FuseNotificationCheck.main
