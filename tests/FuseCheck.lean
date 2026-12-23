import Fuse.Wire
import Fuse.Op
import Std

/-!
# `fuse-check`

Executable checks for the pure `Fuse.Wire` codecs. The kernel ABI authority is the C fixture under
`tests/abi/fuse_abi.c`: it is compiled against the active `<linux/fuse.h>`, and its printed sizes
and sample bytes are compared with `Fuse.Wire`'s decoders and encoders. The Lean round-trip and
malformed-input checks are additional evidence, not the layout authority.
-/

namespace FuseCheck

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
  | none => { label := s!"decode {key}", passed := false, detail := s!"fixture {key} missing or malformed" }
  | some bytes =>
    match decode bytes with
    | .ok actual => checkEq s!"decode {key}" expected actual
    | .error err => { label := s!"decode {key}", passed := false, detail := s!"decode error {repr err}" }

def encodeCheck (pairs : List (String × String)) (key : String) (encode : α → ByteArray) (sample : α) :
    CheckCase :=
  match fixtureBytes pairs key with
  | none => { label := s!"encode {key}", passed := false, detail := s!"fixture {key} missing or malformed" }
  | some bytes => checkEq s!"encode {key}" bytes.toList (encode sample).toList

def sampleAttr : Fuse.Attr :=
  { ino := 0x0102030405060708
    size := 0x1112131415161718
    blocks := 0x2122232425262728
    atime := 0x3132333435363738
    mtime := 0x4142434445464748
    ctime := 0x5152535455565758
    atimensec := 0x61626364
    mtimensec := 0x71727374
    ctimensec := 0x81828384
    mode := 0x91929394
    nlink := 0xa1a2a3a4
    uid := 0xb1b2b3b4
    gid := 0xc1c2c3c4
    rdev := 0xd1d2d3d4
    blksize := 0xe1e2e3e4
    flags := 0xf1f2f3f4 }

def sampleInHeader : Fuse.InHeader :=
  { len := 0x11223344, opcode := 1, unique := 0x0102030405060708,
    nodeid := 0x1112131415161718, uid := 0x21222324, gid := 0x31323334,
    pid := 0x41424344, totalExtlen := 0x5152, padding := 0x6162 }

def sampleOutHeader : Fuse.OutHeader :=
  { len := 0x11223344, error := -2, unique := 0x0102030405060708 }

def sampleEntryOut : Fuse.EntryOut :=
  { nodeid := 0x0102030405060708, generation := 0x1112131415161718,
    entryValid := 0x2122232425262728, attrValid := 0x3132333435363738,
    entryValidNsec := 0x41424344, attrValidNsec := 0x51525354, attr := sampleAttr }

def sampleAttrOut : Fuse.AttrOut :=
  { attrValid := 0x2122232425262728, attrValidNsec := 0x41424344,
    dummy := 0x51525354, attr := sampleAttr }

def sampleOpenIn : Fuse.OpenIn := { flags := 0x11223344, openFlags := 0x55667788 }

def sampleOpenOut : Fuse.OpenOut :=
  { fh := 0x0102030405060708, openFlags := 0x11223344, backingId := -2 }

def sampleReadIn : Fuse.ReadIn :=
  { fh := 0x0102030405060708, offset := 0x1112131415161718, size := 0x21222324,
    readFlags := 0x31323334, lockOwner := 0x4142434445464748, flags := 0x51525354,
    padding := 0x61626364 }

def sampleReleaseIn : Fuse.ReleaseIn :=
  { fh := 0x0102030405060708, flags := 0x11223344, releaseFlags := 0x55667788,
    lockOwner := 0x2122232425262728 }

def sampleForgetIn : Fuse.ForgetIn := { nlookup := 0x0102030405060708 }

def sampleForgetOne : Fuse.ForgetOne :=
  { nodeid := 0x0102030405060708, nlookup := 0x1112131415161718 }

def sampleBatchForgetIn : Fuse.BatchForgetIn :=
  { count := 0x11223344, dummy := 0x55667788 }

def sampleInterruptIn : Fuse.InterruptIn := { unique := 0x0102030405060708 }

def sampleGetattrIn : Fuse.GetattrIn :=
  { getattrFlags := 0x11223344, dummy := 0x55667788, fh := 0x0102030405060708 }

def sampleAccessIn : Fuse.AccessIn :=
  { mask := 0x11223344, padding := 0x55667788 }

def sampleInitIn : Fuse.InitIn :=
  { major := 7, minor := 45, maxReadahead := 0x11223344, flags := 0x55667788,
    flags2 := 0x99aabbcc }

def sampleInitOut : Fuse.InitOut :=
  { major := 7, minor := 45, maxReadahead := 0x11223344, flags := 0x55667788,
    maxBackground := 0x1122, congestionThreshold := 0x3344, maxWrite := 0x5566778a,
    timeGran := 0x99aabbcc, maxPages := 0x1123, mapAlignment := 0x3345,
    flags2 := 0x55667789, maxStackDepth := 0x99aabbcd, requestTimeout := 0x1124 }

def sampleKStatfs : Fuse.KStatfs :=
  { blocks := 0x0102030405060708, bfree := 0x1112131415161718,
    bavail := 0x2122232425262728, files := 0x3132333435363738,
    ffree := 0x4142434445464748, bsize := 0x11223344, namelen := 0x55667788,
    frsize := 0x99aabbcc, padding := 0xddeeff00 }

def sampleStatfsOut : Fuse.StatfsOut := { st := sampleKStatfs }

def sampleInvalInodeOut : Fuse.InvalInodeOut :=
  { ino := 0x0102030405060708, off := -2, len := 0x1122334455667788 }

def sampleInvalEntryOut : Fuse.InvalEntryOut :=
  { parent := 0x2122232425262728, namelen := 3, flags := 0x31323334 }

def sampleInodeInvalidation : Fuse.Invalidation :=
  .inode 0x0102030405060708 0x1112131415161718 0x1122334455667788

def sampleEntryInvalidation : Fuse.Invalidation :=
  .entry 0x2122232425262728 "abc".toUTF8

def sampleDirent : Fuse.Dirent :=
  { ino := 0x0102030405060708, off := 0x1112131415161718,
    direntType := 0x21222324, name := "abc".toUTF8 }

def checkTruncated (label : String) (result : Except Fuse.DecodeError α) : CheckCase :=
  match result with
  | .error (.truncated _ _) => { label, passed := true, detail := "" }
  | .error (.malformed _) =>
    { label, passed := false, detail := "expected truncated, observed malformed" }
  | .ok _ => { label, passed := false, detail := "expected truncated, observed ok" }

def encodeNotificationCheck (pairs : List (String × String)) (key : String)
    (invalidation : Fuse.Invalidation) : CheckCase :=
  match fixtureBytes pairs key with
  | none =>
    { label := s!"encode {key}", passed := false,
      detail := s!"fixture {key} missing or malformed" }
  | some bytes =>
    match Fuse.encodeNotification invalidation with
    | .ok encoded => checkEq s!"encode {key}" bytes.toList encoded.toList
    | .error err =>
      { label := s!"encode {key}", passed := false, detail := s!"encode error {repr err}" }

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
  | none => { label := label, passed := false, detail := s!"missing {key} line" }
  | some s =>
    match s.toNat? with
    | none => { label := label, passed := false, detail := s!"{key} is not a number: {s}" }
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
    | some actual =>
      if actual == expected then
        { label := label, passed := true, detail := "" }
      else
        { label := label, passed := false, detail := s!"{key} = {actual}, {operand} = {expected}" }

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

def sampleGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "wire samples"
    cases :=
      [ decodeCheck pairs "hex.fuse_in_header" (decodeInHeader · 0) sampleInHeader
      , encodeCheck pairs "hex.fuse_in_header" encodeInHeader sampleInHeader
      , decodeCheck pairs "hex.fuse_out_header" (decodeOutHeader · 0) sampleOutHeader
      , encodeCheck pairs "hex.fuse_out_header" encodeOutHeader sampleOutHeader
      , decodeCheck pairs "hex.fuse_attr" (decodeAttr · 0) sampleAttr
      , encodeCheck pairs "hex.fuse_attr" encodeAttr sampleAttr
      , decodeCheck pairs "hex.fuse_entry_out" (decodeEntryOut · 0) sampleEntryOut
      , encodeCheck pairs "hex.fuse_entry_out" encodeEntryOut sampleEntryOut
      , decodeCheck pairs "hex.fuse_attr_out" (decodeAttrOut · 0) sampleAttrOut
      , encodeCheck pairs "hex.fuse_attr_out" encodeAttrOut sampleAttrOut
      , decodeCheck pairs "hex.fuse_open_in" (decodeOpenIn · 0) sampleOpenIn
      , encodeCheck pairs "hex.fuse_open_in" encodeOpenIn sampleOpenIn
      , decodeCheck pairs "hex.fuse_open_out" (decodeOpenOut · 0) sampleOpenOut
      , encodeCheck pairs "hex.fuse_open_out" encodeOpenOut sampleOpenOut
      , decodeCheck pairs "hex.fuse_read_in" (decodeReadIn · 0) sampleReadIn
      , encodeCheck pairs "hex.fuse_read_in" encodeReadIn sampleReadIn
      , decodeCheck pairs "hex.fuse_release_in" (decodeReleaseIn · 0) sampleReleaseIn
      , encodeCheck pairs "hex.fuse_release_in" encodeReleaseIn sampleReleaseIn
      , decodeCheck pairs "hex.fuse_forget_in" (decodeForgetIn · 0) sampleForgetIn
      , encodeCheck pairs "hex.fuse_forget_in" encodeForgetIn sampleForgetIn
      , decodeCheck pairs "hex.fuse_forget_one" (decodeForgetOne · 0) sampleForgetOne
      , encodeCheck pairs "hex.fuse_forget_one" encodeForgetOne sampleForgetOne
      , decodeCheck pairs "hex.fuse_batch_forget_in" (decodeBatchForgetIn · 0) sampleBatchForgetIn
      , encodeCheck pairs "hex.fuse_batch_forget_in" encodeBatchForgetIn sampleBatchForgetIn
      , decodeCheck pairs "hex.fuse_interrupt_in" (decodeInterruptIn · 0) sampleInterruptIn
      , encodeCheck pairs "hex.fuse_interrupt_in" encodeInterruptIn sampleInterruptIn
      , decodeCheck pairs "hex.fuse_getattr_in" (decodeGetattrIn · 0) sampleGetattrIn
      , encodeCheck pairs "hex.fuse_getattr_in" encodeGetattrIn sampleGetattrIn
      , decodeCheck pairs "hex.fuse_init_in" (decodeInitIn · 0) sampleInitIn
      , encodeCheck pairs "hex.fuse_init_in" encodeInitIn sampleInitIn
      , decodeCheck pairs "hex.fuse_init_out" (decodeInitOut · 0) sampleInitOut
      , encodeCheck pairs "hex.fuse_init_out" encodeInitOut sampleInitOut
      , decodeCheck pairs "hex.fuse_kstatfs" (decodeKStatfs · 0) sampleKStatfs
      , encodeCheck pairs "hex.fuse_kstatfs" encodeKStatfs sampleKStatfs
      , decodeCheck pairs "hex.fuse_statfs_out" (decodeStatfsOut · 0) sampleStatfsOut
      , encodeCheck pairs "hex.fuse_statfs_out" encodeStatfsOut sampleStatfsOut
      ] }

def abiSizeGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "kernel ABI sizes"
    cases :=
      [ sizeCheck pairs "fuse_in_header" inHeaderSize
      , sizeCheck pairs "fuse_out_header" outHeaderSize
      , sizeCheck pairs "fuse_attr" attrSize
      , sizeCheck pairs "fuse_entry_out" entryOutSize
      , sizeCheck pairs "fuse_attr_out" attrOutSize
      , sizeCheck pairs "fuse_open_in" openInSize
      , sizeCheck pairs "fuse_open_out" openOutSize
      , sizeCheck pairs "fuse_read_in" readInSize
      , sizeCheck pairs "fuse_release_in" releaseInSize
      , sizeCheck pairs "fuse_forget_in" forgetInSize
      , sizeCheck pairs "fuse_forget_one" 16
      , sizeCheck pairs "fuse_batch_forget_in" batchForgetInSize
      , sizeCheck pairs "fuse_interrupt_in" interruptInSize
      , sizeCheck pairs "fuse_getattr_in" getattrInSize
      , sizeCheck pairs "fuse_init_in" initInSize
      , sizeCheck pairs "fuse_init_out" initOutSize
      , sizeCheck pairs "fuse_kstatfs" kstatfsSize
      , sizeCheck pairs "fuse_statfs_out" statfsOutSize
      , sizeCheck pairs "fuse_dirent" direntHeaderSize
      ] }

def notificationGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "notifications"
    cases :=
      [ sizeCheck pairs "fuse_notify_inval_inode_out" invalInodeOutSize
      , sizeCheck pairs "fuse_notify_inval_entry_out" invalEntryOutSize
      , natFixtureCheck pairs "offset inval_inode_out ino"
          "offset.fuse_notify_inval_inode_out.ino" 0
      , natFixtureCheck pairs "offset inval_inode_out off"
          "offset.fuse_notify_inval_inode_out.off" 8
      , natFixtureCheck pairs "offset inval_inode_out len"
          "offset.fuse_notify_inval_inode_out.len" 16
      , natFixtureCheck pairs "offset inval_entry_out parent"
          "offset.fuse_notify_inval_entry_out.parent" 0
      , natFixtureCheck pairs "offset inval_entry_out namelen"
          "offset.fuse_notify_inval_entry_out.namelen" 8
      , natFixtureCheck pairs "offset inval_entry_out flags"
          "offset.fuse_notify_inval_entry_out.flags" 12
      , constCheck pairs "const.FUSE_NOTIFY_INVAL_INODE" "notifyInvalInode.toNat"
          notifyInvalInode.toNat
      , constCheck pairs "const.FUSE_NOTIFY_INVAL_ENTRY" "notifyInvalEntry.toNat"
          notifyInvalEntry.toNat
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
      , encodeNotificationCheck pairs "hex.fuse_notify_inval_inode_frame"
          sampleInodeInvalidation
      , decodeCheck pairs "hex.fuse_notify_inval_entry_frame" decodeNotification
          sampleEntryInvalidation
      , encodeNotificationCheck pairs "hex.fuse_notify_inval_entry_frame"
          sampleEntryInvalidation
      , checkTruncated "inval_inode_out shorter than 24"
          (decodeInvalInodeOut (ByteArray.mk (Array.replicate 23 (0 : UInt8))) 0)
      , checkTruncated "inval_entry_out shorter than 16"
          (decodeInvalEntryOut (ByteArray.mk (Array.replicate 15 (0 : UInt8))) 0)
      , checkTruncated "notification frame shorter than header"
          (decodeNotification (ByteArray.mk (Array.replicate 15 (0 : UInt8))))
      ] }

def malformedGroup : CheckGroup :=
  let shortAccess := ByteArray.mk (Array.replicate 7 (0 : UInt8))
  { name := "malformed inputs"
    cases :=
      [ checkTruncated "empty in_header" (decodeInHeader (ByteArray.mk #[]) 0)
      , checkTruncated "short in_header"
          (decodeInHeader (ByteArray.mk (Array.replicate 39 (0 : UInt8))) 0)
      , checkTruncated "out_header past end"
          (decodeOutHeader (ByteArray.mk (Array.replicate 16 (0 : UInt8))) 1)
      , checkTruncated "init_in shorter than 16"
          (decodeInitIn (ByteArray.mk (Array.replicate 15 (0 : UInt8))) 0)
      , checkTruncated "dirent name past end"
          (decodeDirent ((encodeDirent sampleDirent).extract 0 26) 0)
      , truncatedAtCheck "access_in shorter than 8" accessInSize shortAccess.size
          (decodeAccessIn shortAccess 0)
      ] }

def fs23Group (pairs : List (String × String)) : CheckGroup :=
  { name := "FS23"
    cases :=
      [ decodeCheck pairs "hex.fuse_access_in" (decodeAccessIn · 0) sampleAccessIn
      , encodeCheck pairs "hex.fuse_access_in" encodeAccessIn sampleAccessIn
      , sizeCheck pairs "fuse_access_in" accessInSize
      , natFixtureCheck pairs "offset fuse_access_in mask" "offset.fuse_access_in.mask" 0
      , natFixtureCheck pairs "offset fuse_access_in padding" "offset.fuse_access_in.padding" 4
      , natFixtureCheck pairs "offset fuse_open_out backing_id"
          "offset.fuse_open_out.backing_id" 12
      , natFixtureCheck pairs "offset fuse_init_out flags2" "offset.fuse_init_out.flags2" 32
      , natFixtureCheck pairs "offset fuse_init_out max_stack_depth"
          "offset.fuse_init_out.max_stack_depth" 36
      , natFixtureCheck pairs "offset fuse_init_in flags2" "offset.fuse_init_in.flags2" 16
      , constCheck pairs "const.FUSE_ACCESS" "opcodeAccess.toNat" opcodeAccess.toNat
      , constCheck pairs "const.FUSE_PASSTHROUGH_FLAGS2" "passthroughFlags2.toNat"
          passthroughFlags2.toNat
      ] }

def direntGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "dirent"
    cases :=
      [ encodeCheck pairs "hex.fuse_dirent" encodeDirent sampleDirent
      , match fixtureBytes pairs "hex.fuse_dirent" with
        | none => { label := "decode hex.fuse_dirent", passed := false, detail := "missing" }
        | some bytes =>
          match decodeDirent bytes 0 with
          | .ok (d, consumed) =>
            if d == sampleDirent && consumed == Fuse.direntSize 3 then
              { label := "decode hex.fuse_dirent", passed := true, detail := "" }
            else
              { label := "decode hex.fuse_dirent", passed := false,
                detail := s!"observed {repr d}, consumed {consumed}" }
          | .error e => { label := "decode hex.fuse_dirent", passed := false, detail := s!"{repr e}" }
      ] }

def main : IO Unit := do
  let pairs ← runAbiFixture
  let groups :=
    [ sampleGroup pairs
    , abiSizeGroup pairs
    , notificationGroup pairs
    , direntGroup pairs
    , { name := "compat and malformed"
        cases :=
          [ checkEq "init_in 16-byte compat"
              (Except.ok ({ sampleInitIn with flags2 := 0 } : InitIn))
              (decodeInitIn ((encodeInitIn sampleInitIn).extract 0 16) 0)
          ] }
    , malformedGroup
    , fs23Group pairs
    ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseCheck

def main : IO Unit := FuseCheck.main
