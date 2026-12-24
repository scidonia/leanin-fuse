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

def sampleWriteIn : Fuse.WriteIn :=
  { fh := 0x0102030405060708, offset := 0x1112131415161718, size := 0x21222324,
    writeFlags := 0x31323334, lockOwner := 0x4142434445464748, flags := 0x51525354,
    padding := 0x61626364 }

def sampleWriteOut : Fuse.WriteOut :=
  { size := 0x11223344, padding := 0x55667788 }

def sampleSetattrIn : Fuse.SetattrIn :=
  { valid := 0x11223344, padding := 0x55667788, fh := 0x0102030405060708,
    size := 0x1112131415161718, lockOwner := 0x2122232425262728,
    atime := 0x3132333435363738, mtime := 0x4142434445464748,
    ctime := 0x5152535455565758, atimensec := 0x61626364,
    mtimensec := 0x71727374, ctimensec := 0x81828384, mode := 0x91929394,
    unused4 := 0xa1a2a3a4, uid := 0xb1b2b3b4, gid := 0xc1c2c3c4,
    unused5 := 0xd1d2d3d4 }

def sampleCreateIn : Fuse.CreateIn :=
  { flags := 0x11223344, mode := 0x55667788, umask := 0x99aabbcc,
    openFlags := 0xddeeff00 }

def sampleMkdirIn : Fuse.MkdirIn := { mode := 0x11223344, umask := 0x55667788 }

def sampleRenameIn : Fuse.RenameIn := { newdir := 0x0102030405060708 }

def sampleRename2In : Fuse.Rename2In :=
  { newdir := 0x0102030405060708, flags := 0x11223344, padding := 0x55667788 }

def sampleFlushIn : Fuse.FlushIn :=
  { fh := 0x0102030405060708, unused := 0x11223344, padding := 0x55667788,
    lockOwner := 0x2122232425262728 }

def sampleFsyncIn : Fuse.FsyncIn :=
  { fh := 0x0102030405060708, fsyncFlags := 0x11223344, padding := 0x55667788 }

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

def zeroBytes (n : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (0 : UInt8))

def roundTripCheck [BEq α] [Repr α] (label : String)
    (decode : ByteArray → Except Fuse.DecodeError α) (encode : α → ByteArray)
    (sample : α) : CheckCase :=
  checkEq label (Except.ok sample) (decode (encode sample))

def hexFixtureSizeCheck (pairs : List (String × String)) (hexKey sizeKey : String) :
    CheckCase :=
  let label := s!"hex length {hexKey}"
  match fixtureBytes pairs hexKey with
  | none => { label, passed := false, detail := s!"fixture {hexKey} missing or malformed" }
  | some bytes =>
    match lookup? pairs sizeKey with
    | none => { label, passed := false, detail := s!"missing {sizeKey} line" }
    | some s =>
      match s.toNat? with
      | none => { label, passed := false, detail := s!"{sizeKey} is not a number: {s}" }
      | some expected => checkEq label expected bytes.size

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

def s1WireLayoutsGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "S1 wire layouts"
    cases :=
      [ sizeCheck pairs "fuse_write_in" writeInSize
      , natFixtureCheck pairs "offset fuse_write_in fh" "offset.fuse_write_in.fh" 0
      , natFixtureCheck pairs "offset fuse_write_in offset" "offset.fuse_write_in.offset" 8
      , natFixtureCheck pairs "offset fuse_write_in size" "offset.fuse_write_in.size" 16
      , natFixtureCheck pairs "offset fuse_write_in write_flags"
          "offset.fuse_write_in.write_flags" 20
      , natFixtureCheck pairs "offset fuse_write_in lock_owner"
          "offset.fuse_write_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_write_in flags" "offset.fuse_write_in.flags" 32
      , natFixtureCheck pairs "offset fuse_write_in padding" "offset.fuse_write_in.padding" 36
      , decodeCheck pairs "hex.fuse_write_in" (decodeWriteIn · 0) sampleWriteIn
      , encodeCheck pairs "hex.fuse_write_in" encodeWriteIn sampleWriteIn
      , roundTripCheck "round-trip WriteIn" (decodeWriteIn · 0) encodeWriteIn sampleWriteIn
      , sizeCheck pairs "fuse_write_out" writeOutSize
      , natFixtureCheck pairs "offset fuse_write_out.size" "offset.fuse_write_out.size" 0
      , natFixtureCheck pairs "offset fuse_write_out.padding"
          "offset.fuse_write_out.padding" 4
      , decodeCheck pairs "hex.fuse_write_out" (decodeWriteOut · 0) sampleWriteOut
      , encodeCheck pairs "hex.fuse_write_out" encodeWriteOut sampleWriteOut
      , roundTripCheck "round-trip WriteOut" (decodeWriteOut · 0) encodeWriteOut
          sampleWriteOut
      , sizeCheck pairs "fuse_setattr_in" setattrInSize
      , natFixtureCheck pairs "offset fuse_setattr_in.valid"
          "offset.fuse_setattr_in.valid" 0
      , natFixtureCheck pairs "offset fuse_setattr_in.padding"
          "offset.fuse_setattr_in.padding" 4
      , natFixtureCheck pairs "offset fuse_setattr_in.fh" "offset.fuse_setattr_in.fh" 8
      , natFixtureCheck pairs "offset fuse_setattr_in.size" "offset.fuse_setattr_in.size" 16
      , natFixtureCheck pairs "offset fuse_setattr_in.lock_owner"
          "offset.fuse_setattr_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_setattr_in.atime"
          "offset.fuse_setattr_in.atime" 32
      , natFixtureCheck pairs "offset fuse_setattr_in.mtime"
          "offset.fuse_setattr_in.mtime" 40
      , natFixtureCheck pairs "offset fuse_setattr_in.ctime"
          "offset.fuse_setattr_in.ctime" 48
      , natFixtureCheck pairs "offset fuse_setattr_in.atimensec"
          "offset.fuse_setattr_in.atimensec" 56
      , natFixtureCheck pairs "offset fuse_setattr_in.mtimensec"
          "offset.fuse_setattr_in.mtimensec" 60
      , natFixtureCheck pairs "offset fuse_setattr_in.ctimensec"
          "offset.fuse_setattr_in.ctimensec" 64
      , natFixtureCheck pairs "offset fuse_setattr_in.mode" "offset.fuse_setattr_in.mode" 68
      , natFixtureCheck pairs "offset fuse_setattr_in.unused4"
          "offset.fuse_setattr_in.unused4" 72
      , natFixtureCheck pairs "offset fuse_setattr_in.uid" "offset.fuse_setattr_in.uid" 76
      , natFixtureCheck pairs "offset fuse_setattr_in.gid" "offset.fuse_setattr_in.gid" 80
      , natFixtureCheck pairs "offset fuse_setattr_in.unused5"
          "offset.fuse_setattr_in.unused5" 84
      , decodeCheck pairs "hex.fuse_setattr_in" (decodeSetattrIn · 0) sampleSetattrIn
      , encodeCheck pairs "hex.fuse_setattr_in" encodeSetattrIn sampleSetattrIn
      , roundTripCheck "round-trip SetattrIn" (decodeSetattrIn · 0) encodeSetattrIn
          sampleSetattrIn
      , sizeCheck pairs "fuse_create_in" createInSize
      , natFixtureCheck pairs "offset fuse_create_in.flags"
          "offset.fuse_create_in.flags" 0
      , natFixtureCheck pairs "offset fuse_create_in.mode" "offset.fuse_create_in.mode" 4
      , natFixtureCheck pairs "offset fuse_create_in.umask" "offset.fuse_create_in.umask" 8
      , natFixtureCheck pairs "offset fuse_create_in.open_flags"
          "offset.fuse_create_in.open_flags" 12
      , decodeCheck pairs "hex.fuse_create_in" (decodeCreateIn · 0) sampleCreateIn
      , encodeCheck pairs "hex.fuse_create_in" encodeCreateIn sampleCreateIn
      , roundTripCheck "round-trip CreateIn" (decodeCreateIn · 0) encodeCreateIn
          sampleCreateIn
      , sizeCheck pairs "fuse_mkdir_in" mkdirInSize
      , natFixtureCheck pairs "offset fuse_mkdir_in.mode" "offset.fuse_mkdir_in.mode" 0
      , natFixtureCheck pairs "offset fuse_mkdir_in.umask" "offset.fuse_mkdir_in.umask" 4
      , decodeCheck pairs "hex.fuse_mkdir_in" (decodeMkdirIn · 0) sampleMkdirIn
      , encodeCheck pairs "hex.fuse_mkdir_in" encodeMkdirIn sampleMkdirIn
      , roundTripCheck "round-trip MkdirIn" (decodeMkdirIn · 0) encodeMkdirIn sampleMkdirIn
      , sizeCheck pairs "fuse_rename_in" renameInSize
      , natFixtureCheck pairs "offset fuse_rename_in.newdir"
          "offset.fuse_rename_in.newdir" 0
      , decodeCheck pairs "hex.fuse_rename_in" (decodeRenameIn · 0) sampleRenameIn
      , encodeCheck pairs "hex.fuse_rename_in" encodeRenameIn sampleRenameIn
      , roundTripCheck "round-trip RenameIn" (decodeRenameIn · 0) encodeRenameIn
          sampleRenameIn
      , sizeCheck pairs "fuse_rename2_in" rename2InSize
      , natFixtureCheck pairs "offset fuse_rename2_in.newdir"
          "offset.fuse_rename2_in.newdir" 0
      , natFixtureCheck pairs "offset fuse_rename2_in.flags"
          "offset.fuse_rename2_in.flags" 8
      , natFixtureCheck pairs "offset fuse_rename2_in.padding"
          "offset.fuse_rename2_in.padding" 12
      , decodeCheck pairs "hex.fuse_rename2_in" (decodeRename2In · 0) sampleRename2In
      , encodeCheck pairs "hex.fuse_rename2_in" encodeRename2In sampleRename2In
      , roundTripCheck "round-trip Rename2In" (decodeRename2In · 0) encodeRename2In
          sampleRename2In
      , sizeCheck pairs "fuse_flush_in" flushInSize
      , natFixtureCheck pairs "offset fuse_flush_in.fh" "offset.fuse_flush_in.fh" 0
      , natFixtureCheck pairs "offset fuse_flush_in.unused" "offset.fuse_flush_in.unused" 8
      , natFixtureCheck pairs "offset fuse_flush_in.padding"
          "offset.fuse_flush_in.padding" 12
      , natFixtureCheck pairs "offset fuse_flush_in.lock_owner"
          "offset.fuse_flush_in.lock_owner" 16
      , decodeCheck pairs "hex.fuse_flush_in" (decodeFlushIn · 0) sampleFlushIn
      , encodeCheck pairs "hex.fuse_flush_in" encodeFlushIn sampleFlushIn
      , roundTripCheck "round-trip FlushIn" (decodeFlushIn · 0) encodeFlushIn sampleFlushIn
      , sizeCheck pairs "fuse_fsync_in" fsyncInSize
      , natFixtureCheck pairs "offset fuse_fsync_in.fh" "offset.fuse_fsync_in.fh" 0
      , natFixtureCheck pairs "offset fuse_fsync_in.fsync_flags"
          "offset.fuse_fsync_in.fsync_flags" 8
      , natFixtureCheck pairs "offset fuse_fsync_in.padding"
          "offset.fuse_fsync_in.padding" 12
      , decodeCheck pairs "hex.fuse_fsync_in" (decodeFsyncIn · 0) sampleFsyncIn
      , encodeCheck pairs "hex.fuse_fsync_in" encodeFsyncIn sampleFsyncIn
      , roundTripCheck "round-trip FsyncIn" (decodeFsyncIn · 0) encodeFsyncIn sampleFsyncIn
      ] }

def s1WireConstantsGroup : CheckGroup :=
  { name := "S1 wire constants"
    cases :=
      [ checkEq "writeInSize equals 40" 40 writeInSize
      , checkEq "writeOutSize equals 8" 8 writeOutSize
      , checkEq "setattrInSize equals 88" 88 setattrInSize
      , checkEq "createInSize equals 16" 16 createInSize
      , checkEq "mkdirInSize equals 8" 8 mkdirInSize
      , checkEq "renameInSize equals 8" 8 renameInSize
      , checkEq "rename2InSize equals 16" 16 rename2InSize
      , checkEq "flushInSize equals 24" 24 flushInSize
      , checkEq "fsyncInSize equals 16" 16 fsyncInSize
      , checkEq "oRDONLY equals 0" (0 : UInt32) oRDONLY
      , checkEq "oWRONLY equals 1" (1 : UInt32) oWRONLY
      , checkEq "oRDWR equals 2" (2 : UInt32) oRDWR
      , checkEq "oCREAT equals 0x40" (0x40 : UInt32) oCREAT
      , checkEq "oEXCL equals 0x80" (0x80 : UInt32) oEXCL
      , checkEq "oTRUNC equals 0x200" (0x200 : UInt32) oTRUNC
      , checkEq "oAPPEND equals 0x400" (0x400 : UInt32) oAPPEND
      , checkEq "oDIRECT equals 0x4000" (0x4000 : UInt32) oDIRECT
      , checkEq "oDIRECTORY equals 0x10000" (0x10000 : UInt32) oDIRECTORY
      , checkEq "oNOFOLLOW equals 0x20000" (0x20000 : UInt32) oNOFOLLOW
      , checkEq "oCLOEXEC equals 0x80000" (0x80000 : UInt32) oCLOEXEC
      , checkEq "fopenDirectIo equals 0x1" (0x1 : UInt32) fopenDirectIo
      , checkEq "fopenKeepCache equals 0x2" (0x2 : UInt32) fopenKeepCache
      , checkEq "fopenNonseekable equals 0x4" (0x4 : UInt32) fopenNonseekable
      , checkEq "fopenCacheDir equals 0x8" (0x8 : UInt32) fopenCacheDir
      , checkEq "fopenStream equals 0x10" (0x10 : UInt32) fopenStream
      , checkEq "fopenNoflush equals 0x20" (0x20 : UInt32) fopenNoflush
      , checkEq "fopenParallelDirectWrites equals 0x40"
          (0x40 : UInt32) fopenParallelDirectWrites
      , checkEq "fopenPassthrough equals 0x80" (0x80 : UInt32) fopenPassthrough
      , checkEq "fattrMode equals 1" (1 : UInt32) fattrMode
      , checkEq "fattrUid equals 2" (2 : UInt32) fattrUid
      , checkEq "fattrGid equals 4" (4 : UInt32) fattrGid
      , checkEq "fattrSize equals 8" (8 : UInt32) fattrSize
      , checkEq "fattrAtime equals 16" (16 : UInt32) fattrAtime
      , checkEq "fattrMtime equals 32" (32 : UInt32) fattrMtime
      , checkEq "fattrFh equals 64" (64 : UInt32) fattrFh
      , checkEq "fattrAtimeNow equals 128" (128 : UInt32) fattrAtimeNow
      , checkEq "fattrMtimeNow equals 256" (256 : UInt32) fattrMtimeNow
      , checkEq "fattrLockowner equals 512" (512 : UInt32) fattrLockowner
      , checkEq "fattrCtime equals 1024" (1024 : UInt32) fattrCtime
      , checkEq "fattrKillSuidgid equals 2048" (2048 : UInt32) fattrKillSuidgid
      , checkEq "renameNoreplace equals 1" (1 : UInt32) renameNoreplace
      , checkEq "renameExchange equals 2" (2 : UInt32) renameExchange
      , checkEq "renameWhiteout equals 4" (4 : UInt32) renameWhiteout
      , checkEq "passthroughFlags2 equals 32" (32 : UInt32) passthroughFlags2
      , checkBool "fopenPassthrough differs from passthroughFlags2"
          (fopenPassthrough != passthroughFlags2)
      ] }

def s1TruncatedGroup : CheckGroup :=
  { name := "S1 truncated decode"
    cases :=
      [ truncatedAtCheck "WriteIn length 0" 40 0 (decodeWriteIn (zeroBytes 0) 0)
      , truncatedAtCheck "WriteIn length 39" 40 39 (decodeWriteIn (zeroBytes 39) 0)
      , truncatedAtCheck "WriteIn offset 1" 41 40 (decodeWriteIn (zeroBytes 40) 1)
      , truncatedAtCheck "WriteOut length 0" 8 0 (decodeWriteOut (zeroBytes 0) 0)
      , truncatedAtCheck "WriteOut length 7" 8 7 (decodeWriteOut (zeroBytes 7) 0)
      , truncatedAtCheck "WriteOut offset 1" 9 8 (decodeWriteOut (zeroBytes 8) 1)
      , truncatedAtCheck "SetattrIn length 0" 88 0 (decodeSetattrIn (zeroBytes 0) 0)
      , truncatedAtCheck "SetattrIn length 87" 88 87 (decodeSetattrIn (zeroBytes 87) 0)
      , truncatedAtCheck "SetattrIn offset 1" 89 88 (decodeSetattrIn (zeroBytes 88) 1)
      , truncatedAtCheck "CreateIn length 0" 16 0 (decodeCreateIn (zeroBytes 0) 0)
      , truncatedAtCheck "CreateIn length 15" 16 15 (decodeCreateIn (zeroBytes 15) 0)
      , truncatedAtCheck "CreateIn offset 1" 17 16 (decodeCreateIn (zeroBytes 16) 1)
      , truncatedAtCheck "MkdirIn length 0" 8 0 (decodeMkdirIn (zeroBytes 0) 0)
      , truncatedAtCheck "MkdirIn length 7" 8 7 (decodeMkdirIn (zeroBytes 7) 0)
      , truncatedAtCheck "MkdirIn offset 1" 9 8 (decodeMkdirIn (zeroBytes 8) 1)
      , truncatedAtCheck "RenameIn length 0" 8 0 (decodeRenameIn (zeroBytes 0) 0)
      , truncatedAtCheck "RenameIn length 7" 8 7 (decodeRenameIn (zeroBytes 7) 0)
      , truncatedAtCheck "RenameIn offset 1" 9 8 (decodeRenameIn (zeroBytes 8) 1)
      , truncatedAtCheck "Rename2In length 0" 16 0 (decodeRename2In (zeroBytes 0) 0)
      , truncatedAtCheck "Rename2In length 15" 16 15 (decodeRename2In (zeroBytes 15) 0)
      , truncatedAtCheck "Rename2In offset 1" 17 16 (decodeRename2In (zeroBytes 16) 1)
      , truncatedAtCheck "FlushIn length 0" 24 0 (decodeFlushIn (zeroBytes 0) 0)
      , truncatedAtCheck "FlushIn length 23" 24 23 (decodeFlushIn (zeroBytes 23) 0)
      , truncatedAtCheck "FlushIn offset 1" 25 24 (decodeFlushIn (zeroBytes 24) 1)
      , truncatedAtCheck "FsyncIn length 0" 16 0 (decodeFsyncIn (zeroBytes 0) 0)
      , truncatedAtCheck "FsyncIn length 15" 16 15 (decodeFsyncIn (zeroBytes 15) 0)
      , truncatedAtCheck "FsyncIn offset 1" 17 16 (decodeFsyncIn (zeroBytes 16) 1)
      ] }

def s1AbiBindingsGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "S1 ABI bindings"
    cases :=
      [ sizeCheck pairs "fuse_write_in" 40
      , sizeCheck pairs "fuse_write_out" 8
      , sizeCheck pairs "fuse_setattr_in" 88
      , sizeCheck pairs "fuse_create_in" 16
      , sizeCheck pairs "fuse_mkdir_in" 8
      , sizeCheck pairs "fuse_rename_in" 8
      , sizeCheck pairs "fuse_rename2_in" 16
      , sizeCheck pairs "fuse_flush_in" 24
      , sizeCheck pairs "fuse_fsync_in" 16
      , natFixtureCheck pairs "offset fuse_write_in fh" "offset.fuse_write_in.fh" 0
      , natFixtureCheck pairs "offset fuse_write_in offset"
          "offset.fuse_write_in.offset" 8
      , natFixtureCheck pairs "offset fuse_write_in size" "offset.fuse_write_in.size" 16
      , natFixtureCheck pairs "offset fuse_write_in write_flags"
          "offset.fuse_write_in.write_flags" 20
      , natFixtureCheck pairs "offset fuse_write_in lock_owner"
          "offset.fuse_write_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_write_in flags" "offset.fuse_write_in.flags" 32
      , natFixtureCheck pairs "offset fuse_write_in padding"
          "offset.fuse_write_in.padding" 36
      , natFixtureCheck pairs "offset fuse_write_out.size"
          "offset.fuse_write_out.size" 0
      , natFixtureCheck pairs "offset fuse_write_out.padding"
          "offset.fuse_write_out.padding" 4
      , natFixtureCheck pairs "offset fuse_setattr_in.valid"
          "offset.fuse_setattr_in.valid" 0
      , natFixtureCheck pairs "offset fuse_setattr_in.padding"
          "offset.fuse_setattr_in.padding" 4
      , natFixtureCheck pairs "offset fuse_setattr_in.fh" "offset.fuse_setattr_in.fh" 8
      , natFixtureCheck pairs "offset fuse_setattr_in.size" "offset.fuse_setattr_in.size" 16
      , natFixtureCheck pairs "offset fuse_setattr_in.lock_owner"
          "offset.fuse_setattr_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_setattr_in.atime"
          "offset.fuse_setattr_in.atime" 32
      , natFixtureCheck pairs "offset fuse_setattr_in.mtime"
          "offset.fuse_setattr_in.mtime" 40
      , natFixtureCheck pairs "offset fuse_setattr_in.ctime"
          "offset.fuse_setattr_in.ctime" 48
      , natFixtureCheck pairs "offset fuse_setattr_in.atimensec"
          "offset.fuse_setattr_in.atimensec" 56
      , natFixtureCheck pairs "offset fuse_setattr_in.mtimensec"
          "offset.fuse_setattr_in.mtimensec" 60
      , natFixtureCheck pairs "offset fuse_setattr_in.ctimensec"
          "offset.fuse_setattr_in.ctimensec" 64
      , natFixtureCheck pairs "offset fuse_setattr_in.mode"
          "offset.fuse_setattr_in.mode" 68
      , natFixtureCheck pairs "offset fuse_setattr_in.unused4"
          "offset.fuse_setattr_in.unused4" 72
      , natFixtureCheck pairs "offset fuse_setattr_in.uid" "offset.fuse_setattr_in.uid" 76
      , natFixtureCheck pairs "offset fuse_setattr_in.gid" "offset.fuse_setattr_in.gid" 80
      , natFixtureCheck pairs "offset fuse_setattr_in.unused5"
          "offset.fuse_setattr_in.unused5" 84
      , natFixtureCheck pairs "offset fuse_create_in.flags"
          "offset.fuse_create_in.flags" 0
      , natFixtureCheck pairs "offset fuse_create_in.mode" "offset.fuse_create_in.mode" 4
      , natFixtureCheck pairs "offset fuse_create_in.umask" "offset.fuse_create_in.umask" 8
      , natFixtureCheck pairs "offset fuse_create_in.open_flags"
          "offset.fuse_create_in.open_flags" 12
      , natFixtureCheck pairs "offset fuse_mkdir_in.mode" "offset.fuse_mkdir_in.mode" 0
      , natFixtureCheck pairs "offset fuse_mkdir_in.umask" "offset.fuse_mkdir_in.umask" 4
      , natFixtureCheck pairs "offset fuse_rename_in.newdir"
          "offset.fuse_rename_in.newdir" 0
      , natFixtureCheck pairs "offset fuse_rename2_in.newdir"
          "offset.fuse_rename2_in.newdir" 0
      , natFixtureCheck pairs "offset fuse_rename2_in.flags"
          "offset.fuse_rename2_in.flags" 8
      , natFixtureCheck pairs "offset fuse_rename2_in.padding"
          "offset.fuse_rename2_in.padding" 12
      , natFixtureCheck pairs "offset fuse_flush_in.fh" "offset.fuse_flush_in.fh" 0
      , natFixtureCheck pairs "offset fuse_flush_in.unused" "offset.fuse_flush_in.unused" 8
      , natFixtureCheck pairs "offset fuse_flush_in.padding"
          "offset.fuse_flush_in.padding" 12
      , natFixtureCheck pairs "offset fuse_flush_in.lock_owner"
          "offset.fuse_flush_in.lock_owner" 16
      , natFixtureCheck pairs "offset fuse_fsync_in.fh" "offset.fuse_fsync_in.fh" 0
      , natFixtureCheck pairs "offset fuse_fsync_in.fsync_flags"
          "offset.fuse_fsync_in.fsync_flags" 8
      , natFixtureCheck pairs "offset fuse_fsync_in.padding"
          "offset.fuse_fsync_in.padding" 12
      , hexFixtureSizeCheck pairs "hex.fuse_write_in" "size.fuse_write_in"
      , hexFixtureSizeCheck pairs "hex.fuse_write_out" "size.fuse_write_out"
      , hexFixtureSizeCheck pairs "hex.fuse_setattr_in" "size.fuse_setattr_in"
      , hexFixtureSizeCheck pairs "hex.fuse_create_in" "size.fuse_create_in"
      , hexFixtureSizeCheck pairs "hex.fuse_mkdir_in" "size.fuse_mkdir_in"
      , hexFixtureSizeCheck pairs "hex.fuse_rename_in" "size.fuse_rename_in"
      , hexFixtureSizeCheck pairs "hex.fuse_rename2_in" "size.fuse_rename2_in"
      , hexFixtureSizeCheck pairs "hex.fuse_flush_in" "size.fuse_flush_in"
      , hexFixtureSizeCheck pairs "hex.fuse_fsync_in" "size.fuse_fsync_in"
      , sizeCheck pairs "fuse_in_header" 40
      , sizeCheck pairs "fuse_read_in" 40
      , hexFixtureSizeCheck pairs "hex.fuse_read_in" "size.fuse_read_in"
      , natFixtureCheck pairs "const FUSE_ACCESS" "const.FUSE_ACCESS" 34
      , natFixtureCheck pairs "const FUSE_PASSTHROUGH_FLAGS2"
          "const.FUSE_PASSTHROUGH_FLAGS2" 32
      ] }

def s1AbiConstantBindingsGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "S1 ABI constant bindings"
    cases :=
      [ natFixtureCheck pairs "const.FUSE_SETATTR" "const.FUSE_SETATTR" 4
      , natFixtureCheck pairs "const.FUSE_MKDIR" "const.FUSE_MKDIR" 9
      , natFixtureCheck pairs "const.FUSE_UNLINK" "const.FUSE_UNLINK" 10
      , natFixtureCheck pairs "const.FUSE_RMDIR" "const.FUSE_RMDIR" 11
      , natFixtureCheck pairs "const.FUSE_RENAME" "const.FUSE_RENAME" 12
      , natFixtureCheck pairs "const.FUSE_WRITE" "const.FUSE_WRITE" 16
      , natFixtureCheck pairs "const.FUSE_FSYNC" "const.FUSE_FSYNC" 20
      , natFixtureCheck pairs "const.FUSE_FLUSH" "const.FUSE_FLUSH" 25
      , natFixtureCheck pairs "const.FUSE_CREATE" "const.FUSE_CREATE" 35
      , natFixtureCheck pairs "const.FUSE_RENAME2" "const.FUSE_RENAME2" 45
      , natFixtureCheck pairs "const.FATTR_MODE" "const.FATTR_MODE" 1
      , natFixtureCheck pairs "const.FATTR_UID" "const.FATTR_UID" 2
      , natFixtureCheck pairs "const.FATTR_GID" "const.FATTR_GID" 4
      , natFixtureCheck pairs "const.FATTR_SIZE" "const.FATTR_SIZE" 8
      , natFixtureCheck pairs "const.FATTR_ATIME" "const.FATTR_ATIME" 16
      , natFixtureCheck pairs "const.FATTR_MTIME" "const.FATTR_MTIME" 32
      , natFixtureCheck pairs "const.FATTR_FH" "const.FATTR_FH" 64
      , natFixtureCheck pairs "const.FATTR_ATIME_NOW" "const.FATTR_ATIME_NOW" 128
      , natFixtureCheck pairs "const.FATTR_MTIME_NOW" "const.FATTR_MTIME_NOW" 256
      , natFixtureCheck pairs "const.FATTR_LOCKOWNER" "const.FATTR_LOCKOWNER" 512
      , natFixtureCheck pairs "const.FATTR_CTIME" "const.FATTR_CTIME" 1024
      , natFixtureCheck pairs "const.FATTR_KILL_SUIDGID" "const.FATTR_KILL_SUIDGID" 2048
      , natFixtureCheck pairs "const.FOPEN_DIRECT_IO" "const.FOPEN_DIRECT_IO" 1
      , natFixtureCheck pairs "const.FOPEN_KEEP_CACHE" "const.FOPEN_KEEP_CACHE" 2
      , natFixtureCheck pairs "const.FOPEN_NONSEEKABLE" "const.FOPEN_NONSEEKABLE" 4
      , natFixtureCheck pairs "const.FOPEN_CACHE_DIR" "const.FOPEN_CACHE_DIR" 8
      , natFixtureCheck pairs "const.FOPEN_STREAM" "const.FOPEN_STREAM" 16
      , natFixtureCheck pairs "const.FOPEN_NOFLUSH" "const.FOPEN_NOFLUSH" 32
      , natFixtureCheck pairs "const.FOPEN_PARALLEL_DIRECT_WRITES"
          "const.FOPEN_PARALLEL_DIRECT_WRITES" 64
      , natFixtureCheck pairs "const.FOPEN_PASSTHROUGH" "const.FOPEN_PASSTHROUGH" 128
      , natFixtureCheck pairs "const.RENAME_NOREPLACE" "const.RENAME_NOREPLACE" 1
      , natFixtureCheck pairs "const.RENAME_EXCHANGE" "const.RENAME_EXCHANGE" 2
      , natFixtureCheck pairs "const.RENAME_WHITEOUT" "const.RENAME_WHITEOUT" 4
      , natFixtureCheck pairs "const.O_RDONLY" "const.O_RDONLY" 0
      , natFixtureCheck pairs "const.O_WRONLY" "const.O_WRONLY" 1
      , natFixtureCheck pairs "const.O_RDWR" "const.O_RDWR" 2
      , natFixtureCheck pairs "const.O_CREAT" "const.O_CREAT" 64
      , natFixtureCheck pairs "const.O_EXCL" "const.O_EXCL" 128
      , natFixtureCheck pairs "const.O_TRUNC" "const.O_TRUNC" 512
      , natFixtureCheck pairs "const.O_APPEND" "const.O_APPEND" 1024
      , natFixtureCheck pairs "const.O_CLOEXEC" "const.O_CLOEXEC" 524288
      , natFixtureCheck pairs "const.O_DIRECTORY" "const.O_DIRECTORY" 65536
      , natFixtureCheck pairs "const.O_NOFOLLOW" "const.O_NOFOLLOW" 131072
      , natFixtureCheck pairs "const.O_DIRECT" "const.O_DIRECT" 16384
      , natFixtureCheck pairs "const.FUSE_PASSTHROUGH_FLAGS2"
          "const.FUSE_PASSTHROUGH_FLAGS2" 32
      , natFixtureCheck pairs "const.FUSE_ACCESS" "const.FUSE_ACCESS" 34
      ] }

def s1AbiComparisonGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "S1 ABI constant comparisons"
    cases :=
      [ sizeCheck pairs "fuse_write_in" writeInSize
      , sizeCheck pairs "fuse_write_out" writeOutSize
      , sizeCheck pairs "fuse_setattr_in" setattrInSize
      , sizeCheck pairs "fuse_create_in" createInSize
      , sizeCheck pairs "fuse_mkdir_in" mkdirInSize
      , sizeCheck pairs "fuse_rename_in" renameInSize
      , sizeCheck pairs "fuse_rename2_in" rename2InSize
      , sizeCheck pairs "fuse_flush_in" flushInSize
      , sizeCheck pairs "fuse_fsync_in" fsyncInSize
      , natFixtureCheck pairs "offset fuse_write_in fh" "offset.fuse_write_in.fh" 0
      , natFixtureCheck pairs "offset fuse_write_in offset"
          "offset.fuse_write_in.offset" 8
      , natFixtureCheck pairs "offset fuse_write_in size" "offset.fuse_write_in.size" 16
      , natFixtureCheck pairs "offset fuse_write_in write_flags"
          "offset.fuse_write_in.write_flags" 20
      , natFixtureCheck pairs "offset fuse_write_in lock_owner"
          "offset.fuse_write_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_write_in flags" "offset.fuse_write_in.flags" 32
      , natFixtureCheck pairs "offset fuse_write_in padding"
          "offset.fuse_write_in.padding" 36
      , natFixtureCheck pairs "offset fuse_write_out.size"
          "offset.fuse_write_out.size" 0
      , natFixtureCheck pairs "offset fuse_write_out.padding"
          "offset.fuse_write_out.padding" 4
      , natFixtureCheck pairs "offset fuse_setattr_in.valid"
          "offset.fuse_setattr_in.valid" 0
      , natFixtureCheck pairs "offset fuse_setattr_in.padding"
          "offset.fuse_setattr_in.padding" 4
      , natFixtureCheck pairs "offset fuse_setattr_in.fh" "offset.fuse_setattr_in.fh" 8
      , natFixtureCheck pairs "offset fuse_setattr_in.size" "offset.fuse_setattr_in.size" 16
      , natFixtureCheck pairs "offset fuse_setattr_in.lock_owner"
          "offset.fuse_setattr_in.lock_owner" 24
      , natFixtureCheck pairs "offset fuse_setattr_in.atime"
          "offset.fuse_setattr_in.atime" 32
      , natFixtureCheck pairs "offset fuse_setattr_in.mtime"
          "offset.fuse_setattr_in.mtime" 40
      , natFixtureCheck pairs "offset fuse_setattr_in.ctime"
          "offset.fuse_setattr_in.ctime" 48
      , natFixtureCheck pairs "offset fuse_setattr_in.atimensec"
          "offset.fuse_setattr_in.atimensec" 56
      , natFixtureCheck pairs "offset fuse_setattr_in.mtimensec"
          "offset.fuse_setattr_in.mtimensec" 60
      , natFixtureCheck pairs "offset fuse_setattr_in.ctimensec"
          "offset.fuse_setattr_in.ctimensec" 64
      , natFixtureCheck pairs "offset fuse_setattr_in.mode"
          "offset.fuse_setattr_in.mode" 68
      , natFixtureCheck pairs "offset fuse_setattr_in.unused4"
          "offset.fuse_setattr_in.unused4" 72
      , natFixtureCheck pairs "offset fuse_setattr_in.uid" "offset.fuse_setattr_in.uid" 76
      , natFixtureCheck pairs "offset fuse_setattr_in.gid" "offset.fuse_setattr_in.gid" 80
      , natFixtureCheck pairs "offset fuse_setattr_in.unused5"
          "offset.fuse_setattr_in.unused5" 84
      , natFixtureCheck pairs "offset fuse_create_in.flags"
          "offset.fuse_create_in.flags" 0
      , natFixtureCheck pairs "offset fuse_create_in.mode" "offset.fuse_create_in.mode" 4
      , natFixtureCheck pairs "offset fuse_create_in.umask" "offset.fuse_create_in.umask" 8
      , natFixtureCheck pairs "offset fuse_create_in.open_flags"
          "offset.fuse_create_in.open_flags" 12
      , natFixtureCheck pairs "offset fuse_mkdir_in.mode" "offset.fuse_mkdir_in.mode" 0
      , natFixtureCheck pairs "offset fuse_mkdir_in.umask" "offset.fuse_mkdir_in.umask" 4
      , natFixtureCheck pairs "offset fuse_rename_in.newdir"
          "offset.fuse_rename_in.newdir" 0
      , natFixtureCheck pairs "offset fuse_rename2_in.newdir"
          "offset.fuse_rename2_in.newdir" 0
      , natFixtureCheck pairs "offset fuse_rename2_in.flags"
          "offset.fuse_rename2_in.flags" 8
      , natFixtureCheck pairs "offset fuse_rename2_in.padding"
          "offset.fuse_rename2_in.padding" 12
      , natFixtureCheck pairs "offset fuse_flush_in.fh" "offset.fuse_flush_in.fh" 0
      , natFixtureCheck pairs "offset fuse_flush_in.unused" "offset.fuse_flush_in.unused" 8
      , natFixtureCheck pairs "offset fuse_flush_in.padding"
          "offset.fuse_flush_in.padding" 12
      , natFixtureCheck pairs "offset fuse_flush_in.lock_owner"
          "offset.fuse_flush_in.lock_owner" 16
      , natFixtureCheck pairs "offset fuse_fsync_in.fh" "offset.fuse_fsync_in.fh" 0
      , natFixtureCheck pairs "offset fuse_fsync_in.fsync_flags"
          "offset.fuse_fsync_in.fsync_flags" 8
      , natFixtureCheck pairs "offset fuse_fsync_in.padding"
          "offset.fuse_fsync_in.padding" 12
      , constCheck pairs "const.FATTR_MODE" "fattrMode.toNat" fattrMode.toNat
      , constCheck pairs "const.FATTR_UID" "fattrUid.toNat" fattrUid.toNat
      , constCheck pairs "const.FATTR_GID" "fattrGid.toNat" fattrGid.toNat
      , constCheck pairs "const.FATTR_SIZE" "fattrSize.toNat" fattrSize.toNat
      , constCheck pairs "const.FATTR_ATIME" "fattrAtime.toNat" fattrAtime.toNat
      , constCheck pairs "const.FATTR_MTIME" "fattrMtime.toNat" fattrMtime.toNat
      , constCheck pairs "const.FATTR_FH" "fattrFh.toNat" fattrFh.toNat
      , constCheck pairs "const.FATTR_ATIME_NOW" "fattrAtimeNow.toNat"
          fattrAtimeNow.toNat
      , constCheck pairs "const.FATTR_MTIME_NOW" "fattrMtimeNow.toNat"
          fattrMtimeNow.toNat
      , constCheck pairs "const.FATTR_LOCKOWNER" "fattrLockowner.toNat"
          fattrLockowner.toNat
      , constCheck pairs "const.FATTR_CTIME" "fattrCtime.toNat" fattrCtime.toNat
      , constCheck pairs "const.FATTR_KILL_SUIDGID" "fattrKillSuidgid.toNat"
          fattrKillSuidgid.toNat
      , constCheck pairs "const.FOPEN_DIRECT_IO" "fopenDirectIo.toNat" fopenDirectIo.toNat
      , constCheck pairs "const.FOPEN_KEEP_CACHE" "fopenKeepCache.toNat"
          fopenKeepCache.toNat
      , constCheck pairs "const.FOPEN_NONSEEKABLE" "fopenNonseekable.toNat"
          fopenNonseekable.toNat
      , constCheck pairs "const.FOPEN_CACHE_DIR" "fopenCacheDir.toNat" fopenCacheDir.toNat
      , constCheck pairs "const.FOPEN_STREAM" "fopenStream.toNat" fopenStream.toNat
      , constCheck pairs "const.FOPEN_NOFLUSH" "fopenNoflush.toNat" fopenNoflush.toNat
      , constCheck pairs "const.FOPEN_PARALLEL_DIRECT_WRITES"
          "fopenParallelDirectWrites.toNat" fopenParallelDirectWrites.toNat
      , constCheck pairs "const.FOPEN_PASSTHROUGH" "fopenPassthrough.toNat"
          fopenPassthrough.toNat
      , constCheck pairs "const.RENAME_NOREPLACE" "renameNoreplace.toNat"
          renameNoreplace.toNat
      , constCheck pairs "const.RENAME_EXCHANGE" "renameExchange.toNat"
          renameExchange.toNat
      , constCheck pairs "const.RENAME_WHITEOUT" "renameWhiteout.toNat"
          renameWhiteout.toNat
      , constCheck pairs "const.O_RDONLY" "oRDONLY.toNat" oRDONLY.toNat
      , constCheck pairs "const.O_WRONLY" "oWRONLY.toNat" oWRONLY.toNat
      , constCheck pairs "const.O_RDWR" "oRDWR.toNat" oRDWR.toNat
      , constCheck pairs "const.O_CREAT" "oCREAT.toNat" oCREAT.toNat
      , constCheck pairs "const.O_EXCL" "oEXCL.toNat" oEXCL.toNat
      , constCheck pairs "const.O_TRUNC" "oTRUNC.toNat" oTRUNC.toNat
      , constCheck pairs "const.O_APPEND" "oAPPEND.toNat" oAPPEND.toNat
      , constCheck pairs "const.O_CLOEXEC" "oCLOEXEC.toNat" oCLOEXEC.toNat
      , constCheck pairs "const.O_DIRECTORY" "oDIRECTORY.toNat" oDIRECTORY.toNat
      , constCheck pairs "const.O_NOFOLLOW" "oNOFOLLOW.toNat" oNOFOLLOW.toNat
      , constCheck pairs "const.O_DIRECT" "oDIRECT.toNat" oDIRECT.toNat
      , constCheck pairs "const.FUSE_ACCESS" "opcodeAccess.toNat" opcodeAccess.toNat
      , constCheck pairs "const.FUSE_PASSTHROUGH_FLAGS2" "passthroughFlags2.toNat"
          passthroughFlags2.toNat
      ] }

def replyUnique : UInt64 := 0x0102030405060708

def outFrame (len : Nat) (error : Int32) (payload : ByteArray) : ByteArray :=
  (encodeOutHeader { len := UInt32.ofNat len, error := error, unique := replyUnique }).append
    payload

def replyCheck (label : String) (expected : ByteArray)
    (result : Except Fuse.Errno Fuse.Reply) : CheckCase :=
  checkEq label expected.toList (encodeReply replyUnique result).toList

def rawRequestHeader (opcode : UInt32) (bodyLen : Nat) : Fuse.InHeader :=
  { len := UInt32.ofNat (inHeaderSize + bodyLen)
    opcode := opcode
    unique := 0x0102030405060708
    nodeid := 0x1112131415161718
    uid := 0x21222324
    gid := 0x31323334
    pid := 0x41424344
    totalExtlen := 0
    padding := 0 }

def rawRequestBytes (opcode : UInt32) (body : ByteArray) : ByteArray :=
  (encodeInHeader (rawRequestHeader opcode body.size)).append body

def requestCheck (label : String) (opcode : UInt32) (body : ByteArray)
    (expectedBody : Fuse.RequestBody) : CheckCase :=
  let expected : Fuse.Request :=
    { header := rawRequestHeader opcode body.size, body := expectedBody }
  checkEq label (Except.ok expected) (decodeRequest (rawRequestBytes opcode body))

def requestEncodeCheck (label : String) (opcode : UInt32) (body : ByteArray)
    (requestBody : Fuse.RequestBody) : CheckCase :=
  let header := rawRequestHeader opcode body.size
  let request : Fuse.Request := { header := header, body := requestBody }
  let canonical := (encodeInHeader header).append body
  checkEq label canonical.toList (encodeRequest request).toList

def requestRoundTripCheck (label : String) (opcode : UInt32) (body : ByteArray)
    (requestBody : Fuse.RequestBody) : CheckCase :=
  let request : Fuse.Request :=
    { header := rawRequestHeader opcode body.size, body := requestBody }
  checkEq label (Except.ok request) (decodeRequest (encodeRequest request))

def requestMalformedCheck (label : String) (opcode : UInt32) (body : ByteArray) : CheckCase :=
  match decodeRequest (rawRequestBytes opcode body) with
  | .error (.malformed _) => { label, passed := true, detail := "" }
  | .error (.truncated needed available) =>
    { label, passed := false
      detail := s!"expected malformed, observed truncated {needed} {available}" }
  | .ok req =>
    { label, passed := false
      detail := s!"expected malformed, observed ok {repr req.body}" }

def requestTruncatedCheck (label : String) (needed : Nat) (opcode : UInt32)
    (body : ByteArray) : CheckCase :=
  let bytes := rawRequestBytes opcode body
  truncatedAtCheck label needed bytes.size (decodeRequest bytes)

def requestCheckFlags (label : String) (opcode : UInt32) (body : ByteArray)
    (negotiatedFlags : UInt32) (expectedBody : Fuse.RequestBody) : CheckCase :=
  let expected : Fuse.Request :=
    { header := rawRequestHeader opcode body.size, body := expectedBody }
  checkEq label (Except.ok expected)
    (decodeRequest (rawRequestBytes opcode body) negotiatedFlags)

def requestRoundTripCheckFlags (label : String) (opcode : UInt32) (body : ByteArray)
    (negotiatedFlags : UInt32) (requestBody : Fuse.RequestBody) : CheckCase :=
  let request : Fuse.Request :=
    { header := rawRequestHeader opcode body.size, body := requestBody }
  checkEq label (Except.ok request)
    (decodeRequest (encodeRequest request) negotiatedFlags)

def requestMalformedCheckFlags (label : String) (opcode : UInt32) (body : ByteArray)
    (negotiatedFlags : UInt32) : CheckCase :=
  match decodeRequest (rawRequestBytes opcode body) negotiatedFlags with
  | .error (.malformed _) => { label, passed := true, detail := "" }
  | .error (.truncated needed available) =>
    { label, passed := false
      detail := s!"expected malformed, observed truncated {needed} {available}" }
  | .ok req =>
    { label, passed := false
      detail := s!"expected malformed, observed ok {repr req.body}" }

def sampleWriteData : ByteArray :=
  ByteArray.mk
    #[(0x10 : UInt8), (0x20 : UInt8), (0x30 : UInt8), (0x40 : UInt8), (0x55 : UInt8)]

def writeSampleWithData : Fuse.WriteIn :=
  { sampleWriteIn with size := UInt32.ofNat sampleWriteData.size }

def writeRequestBody : ByteArray :=
  (encodeWriteIn writeSampleWithData).append sampleWriteData

def writeEmptySample : Fuse.WriteIn := { sampleWriteIn with size := 0 }

def writeEmptyBody : ByteArray := encodeWriteIn writeEmptySample

def nulByte : ByteArray := ByteArray.mk #[(0 : UInt8)]

def trailingByte : ByteArray := ByteArray.mk #[(0x78 : UInt8)]

def sampleCreateName : ByteArray := "hello".toUTF8

def sampleMkdirName : ByteArray := "dir".toUTF8

def sampleNameA : ByteArray := "a".toUTF8

def sampleOldName : ByteArray := "old".toUTF8

def sampleNewName : ByteArray := "new".toUTF8

def sampleCreateBody : ByteArray :=
  let fixed := encodeCreateIn sampleCreateIn
  let withName := fixed.append sampleCreateName
  withName.append nulByte

def sampleMkdirBody : ByteArray :=
  let fixed := encodeMkdirIn sampleMkdirIn
  let withName := fixed.append sampleMkdirName
  withName.append nulByte

def sampleNameBody : ByteArray := sampleNameA.append nulByte

def sampleRenameBody : ByteArray :=
  let fixed := encodeRenameIn sampleRenameIn
  let withOld := fixed.append sampleOldName
  let withOldNul := withOld.append nulByte
  let withNew := withOldNul.append sampleNewName
  withNew.append nulByte

def sampleRename2Body : ByteArray :=
  let fixed := encodeRename2In sampleRename2In
  let withOld := fixed.append sampleOldName
  let withOldNul := withOld.append nulByte
  let withNew := withOldNul.append sampleNewName
  withNew.append nulByte

def s2OpCodecsGroup : CheckGroup :=
  { name := "S2 op codecs"
    cases :=
      [ requestCheck "decode WRITE request" opcodeWrite writeRequestBody
          (.write writeSampleWithData sampleWriteData)
      , requestEncodeCheck "encode WRITE request" opcodeWrite writeRequestBody
          (.write writeSampleWithData sampleWriteData)
      , requestRoundTripCheck "round-trip WRITE request" opcodeWrite writeRequestBody
          (.write writeSampleWithData sampleWriteData)
      , requestCheck "decode WRITE empty-data request" opcodeWrite writeEmptyBody
          (.write writeEmptySample (ByteArray.mk #[]))
      , requestEncodeCheck "encode WRITE empty-data request" opcodeWrite writeEmptyBody
          (.write writeEmptySample (ByteArray.mk #[]))
      , requestRoundTripCheck "round-trip WRITE empty-data request" opcodeWrite writeEmptyBody
          (.write writeEmptySample (ByteArray.mk #[]))
      , replyCheck "encode WRITE reply"
          (outFrame (outHeaderSize + writeOutSize) 0 (encodeWriteOut sampleWriteOut))
          (.ok (.write sampleWriteOut))
      , requestCheck "decode SETATTR request" opcodeSetattr
          (encodeSetattrIn sampleSetattrIn) (.setattr sampleSetattrIn)
      , requestEncodeCheck "encode SETATTR request" opcodeSetattr
          (encodeSetattrIn sampleSetattrIn) (.setattr sampleSetattrIn)
      , requestRoundTripCheck "round-trip SETATTR request" opcodeSetattr
          (encodeSetattrIn sampleSetattrIn) (.setattr sampleSetattrIn)
      , replyCheck "encode SETATTR attr reply"
          (outFrame (outHeaderSize + attrOutSize) 0 (encodeAttrOut sampleAttrOut))
          (.ok (.attr sampleAttrOut))
      , requestCheck "decode CREATE request" opcodeCreate sampleCreateBody
          (.create sampleCreateIn sampleCreateName)
      , requestEncodeCheck "encode CREATE request" opcodeCreate sampleCreateBody
          (.create sampleCreateIn sampleCreateName)
      , requestRoundTripCheck "round-trip CREATE request" opcodeCreate sampleCreateBody
          (.create sampleCreateIn sampleCreateName)
      , replyCheck "encode CREATE reply"
          (outFrame (outHeaderSize + entryOutSize + openOutSize) 0
            ((encodeEntryOut sampleEntryOut).append (encodeOpenOut sampleOpenOut)))
          (.ok (.create sampleEntryOut sampleOpenOut))
      , requestCheck "decode MKDIR request" opcodeMkdir sampleMkdirBody
          (.mkdir sampleMkdirIn sampleMkdirName)
      , requestEncodeCheck "encode MKDIR request" opcodeMkdir sampleMkdirBody
          (.mkdir sampleMkdirIn sampleMkdirName)
      , requestRoundTripCheck "round-trip MKDIR request" opcodeMkdir sampleMkdirBody
          (.mkdir sampleMkdirIn sampleMkdirName)
      , replyCheck "encode MKDIR entry reply"
          (outFrame (outHeaderSize + entryOutSize) 0 (encodeEntryOut sampleEntryOut))
          (.ok (.entry sampleEntryOut))
      , requestCheck "decode UNLINK request" opcodeUnlink sampleNameBody
          (.unlink sampleNameA)
      , requestEncodeCheck "encode UNLINK request" opcodeUnlink sampleNameBody
          (.unlink sampleNameA)
      , requestRoundTripCheck "round-trip UNLINK request" opcodeUnlink sampleNameBody
          (.unlink sampleNameA)
      , requestCheck "decode RMDIR request" opcodeRmdir sampleNameBody
          (.rmdir sampleNameA)
      , requestEncodeCheck "encode RMDIR request" opcodeRmdir sampleNameBody
          (.rmdir sampleNameA)
      , requestRoundTripCheck "round-trip RMDIR request" opcodeRmdir sampleNameBody
          (.rmdir sampleNameA)
      , replyCheck "encode UNLINK empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      , replyCheck "encode RMDIR empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      , requestCheck "decode RENAME request" opcodeRename sampleRenameBody
          (.rename sampleRenameIn sampleOldName sampleNewName)
      , requestEncodeCheck "encode RENAME request" opcodeRename sampleRenameBody
          (.rename sampleRenameIn sampleOldName sampleNewName)
      , requestRoundTripCheck "round-trip RENAME request" opcodeRename sampleRenameBody
          (.rename sampleRenameIn sampleOldName sampleNewName)
      , requestCheck "decode RENAME2 request" opcodeRename2 sampleRename2Body
          (.rename2 sampleRename2In sampleOldName sampleNewName)
      , requestEncodeCheck "encode RENAME2 request" opcodeRename2 sampleRename2Body
          (.rename2 sampleRename2In sampleOldName sampleNewName)
      , requestRoundTripCheck "round-trip RENAME2 request" opcodeRename2 sampleRename2Body
          (.rename2 sampleRename2In sampleOldName sampleNewName)
      , replyCheck "encode RENAME empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      , replyCheck "encode RENAME2 empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      , requestCheck "decode FLUSH request" opcodeFlush (encodeFlushIn sampleFlushIn)
          (.flush sampleFlushIn)
      , requestEncodeCheck "encode FLUSH request" opcodeFlush (encodeFlushIn sampleFlushIn)
          (.flush sampleFlushIn)
      , requestRoundTripCheck "round-trip FLUSH request" opcodeFlush
          (encodeFlushIn sampleFlushIn) (.flush sampleFlushIn)
      , replyCheck "encode FLUSH empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      , requestCheck "decode FSYNC request" opcodeFsync (encodeFsyncIn sampleFsyncIn)
          (.fsync sampleFsyncIn)
      , requestEncodeCheck "encode FSYNC request" opcodeFsync (encodeFsyncIn sampleFsyncIn)
          (.fsync sampleFsyncIn)
      , requestRoundTripCheck "round-trip FSYNC request" opcodeFsync
          (encodeFsyncIn sampleFsyncIn) (.fsync sampleFsyncIn)
      , replyCheck "encode FSYNC empty reply"
          (outFrame outHeaderSize 0 (ByteArray.mk #[])) (.ok .empty)
      ] }

def s2MalformedGroup : CheckGroup :=
  let writeSize5Data2 :=
    (encodeWriteIn { sampleWriteIn with size := 5 }).append
      (ByteArray.mk #[(0x10 : UInt8), (0x20 : UInt8)])
  let writeSize2Data5 :=
    (encodeWriteIn { sampleWriteIn with size := 2 }).append sampleWriteData
  let createMissingNul := (encodeCreateIn sampleCreateIn).append "abc".toUTF8
  let createEmptyName := (encodeCreateIn sampleCreateIn).append nulByte
  let createTrailing :=
    (((encodeCreateIn sampleCreateIn).append "abc".toUTF8).append nulByte).append
      trailingByte
  let mkdirMissingNul := (encodeMkdirIn sampleMkdirIn).append "dir".toUTF8
  let mkdirEmptyName := (encodeMkdirIn sampleMkdirIn).append nulByte
  let mkdirTrailing :=
    (((encodeMkdirIn sampleMkdirIn).append "dir".toUTF8).append nulByte).append
      trailingByte
  let unlinkMissingNul := sampleNameA
  let unlinkEmptyName := nulByte
  let unlinkTrailing := sampleNameBody.append trailingByte
  let renameOldMissingNul := (encodeRenameIn sampleRenameIn).append sampleOldName
  let renameNewMissingNul :=
    (((encodeRenameIn sampleRenameIn).append sampleOldName).append nulByte).append
      sampleNewName
  let renameEmptyOld :=
    (((encodeRenameIn sampleRenameIn).append nulByte).append sampleNewName).append nulByte
  let renameEmptyNew :=
    (((encodeRenameIn sampleRenameIn).append sampleOldName).append nulByte).append nulByte
  let renameTrailing := sampleRenameBody.append trailingByte
  let rename2OldMissingNul := (encodeRename2In sampleRename2In).append sampleOldName
  let rename2NewMissingNul :=
    (((encodeRename2In sampleRename2In).append sampleOldName).append nulByte).append
      sampleNewName
  let rename2EmptyOld :=
    (((encodeRename2In sampleRename2In).append nulByte).append sampleNewName).append nulByte
  let rename2EmptyNew :=
    (((encodeRename2In sampleRename2In).append sampleOldName).append nulByte).append nulByte
  let rename2Trailing := sampleRename2Body.append trailingByte
  { name := "S2 malformed op bodies"
    cases :=
      [ requestTruncatedCheck "WRITE short fixed body" (inHeaderSize + writeInSize)
          opcodeWrite (zeroBytes 39)
      , requestMalformedCheck "WRITE declared size 5 with 2 data bytes" opcodeWrite
          writeSize5Data2
      , requestMalformedCheck "WRITE declared size 2 with 5 data bytes" opcodeWrite
          writeSize2Data5
      , requestTruncatedCheck "SETATTR short body" (inHeaderSize + setattrInSize)
          opcodeSetattr (zeroBytes 87)
      , requestMalformedCheck "SETATTR overlong body" opcodeSetattr
          ((encodeSetattrIn sampleSetattrIn).append trailingByte)
      , requestTruncatedCheck "CREATE short fixed body" (inHeaderSize + createInSize)
          opcodeCreate (zeroBytes 15)
      , requestMalformedCheck "CREATE missing name NUL" opcodeCreate createMissingNul
      , requestMalformedCheck "CREATE empty name" opcodeCreate createEmptyName
      , requestMalformedCheck "CREATE trailing byte after name NUL" opcodeCreate createTrailing
      , requestTruncatedCheck "MKDIR short fixed body" (inHeaderSize + mkdirInSize)
          opcodeMkdir (zeroBytes 7)
      , requestMalformedCheck "MKDIR missing name NUL" opcodeMkdir mkdirMissingNul
      , requestMalformedCheck "MKDIR empty name" opcodeMkdir mkdirEmptyName
      , requestMalformedCheck "MKDIR trailing byte after name NUL" opcodeMkdir mkdirTrailing
      , requestMalformedCheck "UNLINK empty body" opcodeUnlink (ByteArray.mk #[])
      , requestMalformedCheck "UNLINK missing name NUL" opcodeUnlink unlinkMissingNul
      , requestMalformedCheck "UNLINK empty name" opcodeUnlink unlinkEmptyName
      , requestMalformedCheck "UNLINK trailing byte after name NUL" opcodeUnlink
          unlinkTrailing
      , requestMalformedCheck "RMDIR empty body" opcodeRmdir (ByteArray.mk #[])
      , requestMalformedCheck "RMDIR missing name NUL" opcodeRmdir unlinkMissingNul
      , requestMalformedCheck "RMDIR empty name" opcodeRmdir unlinkEmptyName
      , requestMalformedCheck "RMDIR trailing byte after name NUL" opcodeRmdir
          unlinkTrailing
      , requestTruncatedCheck "RENAME short fixed body" (inHeaderSize + renameInSize)
          opcodeRename (zeroBytes 7)
      , requestMalformedCheck "RENAME missing oldname NUL" opcodeRename renameOldMissingNul
      , requestMalformedCheck "RENAME missing newname NUL" opcodeRename renameNewMissingNul
      , requestMalformedCheck "RENAME empty oldname" opcodeRename renameEmptyOld
      , requestMalformedCheck "RENAME empty newname" opcodeRename renameEmptyNew
      , requestMalformedCheck "RENAME trailing byte after final NUL" opcodeRename
          renameTrailing
      , requestTruncatedCheck "RENAME2 short fixed body" (inHeaderSize + rename2InSize)
          opcodeRename2 (zeroBytes 15)
      , requestMalformedCheck "RENAME2 missing oldname NUL" opcodeRename2 rename2OldMissingNul
      , requestMalformedCheck "RENAME2 missing newname NUL" opcodeRename2 rename2NewMissingNul
      , requestMalformedCheck "RENAME2 empty oldname" opcodeRename2 rename2EmptyOld
      , requestMalformedCheck "RENAME2 empty newname" opcodeRename2 rename2EmptyNew
      , requestMalformedCheck "RENAME2 trailing byte after final NUL" opcodeRename2
          rename2Trailing
      , requestTruncatedCheck "FLUSH short body" (inHeaderSize + flushInSize) opcodeFlush
          (zeroBytes 23)
      , requestMalformedCheck "FLUSH overlong body" opcodeFlush
          ((encodeFlushIn sampleFlushIn).append trailingByte)
      , requestTruncatedCheck "FSYNC short body" (inHeaderSize + fsyncInSize) opcodeFsync
          (zeroBytes 15)
      , requestMalformedCheck "FSYNC overlong body" opcodeFsync
          ((encodeFsyncIn sampleFsyncIn).append trailingByte)
      ] }

def s2ErrnoGroup : CheckGroup :=
  { name := "S2 errno"
    cases :=
      [ checkEq "busy toInt32" (-16 : Int32) Errno.busy.toInt32
      , checkEq "xdev toInt32" (-18 : Int32) Errno.xdev.toInt32
      , checkEq "fbig toInt32" (-27 : Int32) Errno.fbig.toInt32
      , checkEq "nospc toInt32" (-28 : Int32) Errno.nospc.toInt32
      , checkEq "dquot toInt32" (-122 : Int32) Errno.dquot.toInt32
      , replyCheck "busy error reply" (outFrame outHeaderSize (-16) (ByteArray.mk #[]))
          (.error .busy)
      , replyCheck "xdev error reply" (outFrame outHeaderSize (-18) (ByteArray.mk #[]))
          (.error .xdev)
      , replyCheck "fbig error reply" (outFrame outHeaderSize (-27) (ByteArray.mk #[]))
          (.error .fbig)
      , replyCheck "nospc error reply" (outFrame outHeaderSize (-28) (ByteArray.mk #[]))
          (.error .nospc)
      , replyCheck "dquot error reply" (outFrame outHeaderSize (-122) (ByteArray.mk #[]))
          (.error .dquot)
      , checkEq "perm toInt32" (-1 : Int32) Errno.perm.toInt32
      , checkEq "noent toInt32" (-2 : Int32) Errno.noent.toInt32
      , checkEq "io toInt32" (-5 : Int32) Errno.io.toInt32
      , checkEq "badf toInt32" (-9 : Int32) Errno.badf.toInt32
      , checkEq "again toInt32" (-11 : Int32) Errno.again.toInt32
      , checkEq "nomem toInt32" (-12 : Int32) Errno.nomem.toInt32
      , checkEq "acces toInt32" (-13 : Int32) Errno.acces.toInt32
      , checkEq "exist toInt32" (-17 : Int32) Errno.exist.toInt32
      , checkEq "notdir toInt32" (-20 : Int32) Errno.notdir.toInt32
      , checkEq "isdir toInt32" (-21 : Int32) Errno.isdir.toInt32
      , checkEq "inval toInt32" (-22 : Int32) Errno.inval.toInt32
      , checkEq "rofs toInt32" (-30 : Int32) Errno.rofs.toInt32
      , checkEq "nametoolong toInt32" (-36 : Int32) Errno.nametoolong.toInt32
      , checkEq "nosys toInt32" (-38 : Int32) Errno.nosys.toInt32
      , checkEq "notempty toInt32" (-39 : Int32) Errno.notempty.toInt32
      , checkEq "proto toInt32" (-71 : Int32) Errno.proto.toInt32
      , checkEq "overflow toInt32" (-75 : Int32) Errno.overflow.toInt32
      , checkEq "notsupp toInt32" (-95 : Int32) Errno.notsupp.toInt32
      , replyCheck "notempty error reply" (outFrame outHeaderSize (-39) (ByteArray.mk #[]))
          (.error .notempty)
      ] }

def s2SampleFlagWords : List UInt32 :=
  [ oWRONLY, oRDWR, oCREAT, oTRUNC, oAPPEND
  , oRDONLY, oDIRECT, oDIRECTORY, oNOFOLLOW, oCLOEXEC
  , oWRONLY ||| oCLOEXEC, oRDWR ||| oCREAT
  , oRDONLY ||| oCREAT, oRDONLY ||| oTRUNC, oRDONLY ||| oAPPEND
  , oDIRECT ||| oDIRECTORY ||| oNOFOLLOW ||| oCLOEXEC ]

def s2WriteIntentWrapperCases : List CheckCase :=
  s2SampleFlagWords.foldl
    (fun acc f =>
      acc ++
        [ checkEq s!"openInWriteIntent flags {f}" (writeIntent f)
            (openInWriteIntent { sampleOpenIn with flags := f })
        , checkEq s!"createInWriteIntent flags {f}" (writeIntent f)
            (createInWriteIntent { sampleCreateIn with flags := f })
        ])
    []

def s2WriteIntentGroup : CheckGroup :=
  { name := "S2 write intent"
    cases :=
      [ checkEq "openAccess oWRONLY" (1 : UInt32) (openAccess oWRONLY)
      , checkEq "openAccess oRDWR" (2 : UInt32) (openAccess oRDWR)
      , checkEq "openAccess oRDONLY" (0 : UInt32) (openAccess oRDONLY)
      , checkEq "openAccess oWRONLY ||| oCREAT" (1 : UInt32)
          (openAccess (oWRONLY ||| oCREAT))
      , checkEq "openAccess oRDWR ||| oCLOEXEC" (2 : UInt32)
          (openAccess (oRDWR ||| oCLOEXEC))
      , checkEq "openAccess oRDONLY ||| oDIRECT" (0 : UInt32)
          (openAccess (oRDONLY ||| oDIRECT))
      , checkEq "openAccess oRDONLY ||| oDIRECTORY" (0 : UInt32)
          (openAccess (oRDONLY ||| oDIRECTORY))
      , checkEq "openAccess oRDONLY ||| oCLOEXEC" (0 : UInt32)
          (openAccess (oRDONLY ||| oCLOEXEC))
      , checkEq "writeIntent oWRONLY" true (writeIntent oWRONLY)
      , checkEq "writeIntent oRDWR" true (writeIntent oRDWR)
      , checkEq "writeIntent oCREAT" true (writeIntent oCREAT)
      , checkEq "writeIntent oTRUNC" true (writeIntent oTRUNC)
      , checkEq "writeIntent oAPPEND" true (writeIntent oAPPEND)
      , checkEq "writeIntent oWRONLY ||| oDIRECT" true (writeIntent (oWRONLY ||| oDIRECT))
      , checkEq "writeIntent oRDWR ||| oEXCL" true (writeIntent (oRDWR ||| oEXCL))
      , checkEq "writeIntent oCREAT ||| oCLOEXEC" true
          (writeIntent (oCREAT ||| oCLOEXEC))
      , checkEq "writeIntent oTRUNC ||| oDIRECTORY" true
          (writeIntent (oTRUNC ||| oDIRECTORY))
      , checkEq "writeIntent oAPPEND ||| oNOFOLLOW" true
          (writeIntent (oAPPEND ||| oNOFOLLOW))
      , checkEq "writeIntent oCREAT ||| oTRUNC ||| oAPPEND" true
          (writeIntent (oCREAT ||| oTRUNC ||| oAPPEND))
      , checkEq "writeIntent oWRONLY ||| oRDWR ||| oCREAT ||| oDIRECT" true
          (writeIntent (oWRONLY ||| oRDWR ||| oCREAT ||| oDIRECT))
      , checkEq "writeIntent oRDONLY" false (writeIntent oRDONLY)
      , checkEq "writeIntent oDIRECT" false (writeIntent oDIRECT)
      , checkEq "writeIntent oDIRECTORY" false (writeIntent oDIRECTORY)
      , checkEq "writeIntent oNOFOLLOW" false (writeIntent oNOFOLLOW)
      , checkEq "writeIntent oCLOEXEC" false (writeIntent oCLOEXEC)
      , checkEq "writeIntent oEXCL" false (writeIntent oEXCL)
      , checkEq "writeIntent oDIRECT ||| oDIRECTORY" false
          (writeIntent (oDIRECT ||| oDIRECTORY))
      , checkEq "writeIntent oDIRECTORY ||| oNOFOLLOW ||| oCLOEXEC" false
          (writeIntent (oDIRECTORY ||| oNOFOLLOW ||| oCLOEXEC))
      , checkEq "writeIntent oEXCL ||| oDIRECT" false (writeIntent (oEXCL ||| oDIRECT))
      , checkEq "writeIntent oDIRECT ||| oDIRECTORY ||| oNOFOLLOW ||| oCLOEXEC" false
          (writeIntent (oDIRECT ||| oDIRECTORY ||| oNOFOLLOW ||| oCLOEXEC))
      , checkEq "round-trip OpenIn" (Except.ok sampleOpenIn)
          (decodeOpenIn (encodeOpenIn sampleOpenIn) 0)
      , checkEq "round-trip OpenOut" (Except.ok sampleOpenOut)
          (decodeOpenOut (encodeOpenOut sampleOpenOut) 0)
      ] ++ s2WriteIntentWrapperCases }

def s2OutOfScopeBody : ByteArray :=
  ByteArray.mk #[(0x78 : UInt8), (0x00 : UInt8)]

def s2ExtendedFrameBodies : List (UInt32 × ByteArray) :=
  let symlinkBody :=
    ByteArray.mk #[(97 : UInt8), (0 : UInt8), (98 : UInt8), (0 : UInt8)]
  let mknodBody :=
    (zeroBytes 16).append (ByteArray.mk #[(110 : UInt8), (0 : UInt8)])
  let linkBody :=
    (zeroBytes 8).append (ByteArray.mk #[(108 : UInt8), (0 : UInt8)])
  let setxattrBody :=
    ((ByteArray.mk #[(1 : UInt8), (0 : UInt8), (0 : UInt8), (0 : UInt8)]).append
      (zeroBytes 12)).append (ByteArray.mk #[(97 : UInt8), (0 : UInt8), (85 : UInt8)])
  let getxattrBody :=
    (zeroBytes 8).append (ByteArray.mk #[(97 : UInt8), (0 : UInt8)])
  let removexattrBody := ByteArray.mk #[(97 : UInt8), (0 : UInt8)]
  [ (5, ByteArray.mk #[])
  , (6, symlinkBody)
  , (8, mknodBody)
  , (13, linkBody)
  , (21, setxattrBody)
  , (22, getxattrBody)
  , (23, zeroBytes 8)
  , (24, removexattrBody)
  , (30, zeroBytes 16)
  , (43, zeroBytes 32)
  , (44, zeroBytes 40)
  , (46, zeroBytes 24)
  , (47, zeroBytes 56)
  , (52, zeroBytes 24)
  ]

def s2RecognizedExtendedCase (label : String) (opcode : UInt32) (body : ByteArray)
    (negotiatedFlags : UInt32 := 0) : CheckCase :=
  match decodeRequest (rawRequestBytes opcode body) negotiatedFlags with
  | .ok request =>
    match request.body with
    | .unknown observed =>
      { label, passed := false
        detail := s!"expected non-unknown body, observed unknown {observed}" }
    | _ =>
      checkEq label (rawRequestHeader opcode body.size) request.header
  | .error err =>
    { label, passed := false, detail := s!"expected ok, observed error {repr err}" }

def s2OutOfScopeGuardCases : List CheckCase :=
  s2ExtendedFrameBodies.map (fun (op, body) =>
      s2RecognizedExtendedCase s!"extended opcode {op} decodes typed" op body
        (if op == opcodeSetxattr then setxattrExt else 0)) ++
    ([31, 32, 33, 37, 39, 40, 48, 49, 50, 51] : List UInt32).map
      (fun op =>
        requestCheck s!"out-of-scope opcode {op} decodes as unknown" op s2OutOfScopeBody
          (.unknown op))

def s2OutOfScopeGroup : CheckGroup :=
  { name := "S2 out-of-scope opcodes"
    cases :=
      s2OutOfScopeGuardCases ++
        [ requestCheck "paired WRITE opcode 16 decodes typed" opcodeWrite writeRequestBody
            (.write writeSampleWithData sampleWriteData)
        ] }

def s2AbiOpcodeComparisonsGroup (pairs : List (String × String)) : CheckGroup :=
  { name := "S2 ABI opcode comparisons"
    cases :=
      [ checkEq "opcodeSetattr equals 4" (4 : UInt32) opcodeSetattr
      , checkEq "opcodeMkdir equals 9" (9 : UInt32) opcodeMkdir
      , checkEq "opcodeUnlink equals 10" (10 : UInt32) opcodeUnlink
      , checkEq "opcodeRmdir equals 11" (11 : UInt32) opcodeRmdir
      , checkEq "opcodeRename equals 12" (12 : UInt32) opcodeRename
      , checkEq "opcodeWrite equals 16" (16 : UInt32) opcodeWrite
      , checkEq "opcodeFsync equals 20" (20 : UInt32) opcodeFsync
      , checkEq "opcodeFlush equals 25" (25 : UInt32) opcodeFlush
      , checkEq "opcodeCreate equals 35" (35 : UInt32) opcodeCreate
      , checkEq "opcodeRename2 equals 45" (45 : UInt32) opcodeRename2
      , constCheck pairs "const.FUSE_SETATTR" "opcodeSetattr.toNat" opcodeSetattr.toNat
      , constCheck pairs "const.FUSE_MKDIR" "opcodeMkdir.toNat" opcodeMkdir.toNat
      , constCheck pairs "const.FUSE_UNLINK" "opcodeUnlink.toNat" opcodeUnlink.toNat
      , constCheck pairs "const.FUSE_RMDIR" "opcodeRmdir.toNat" opcodeRmdir.toNat
      , constCheck pairs "const.FUSE_RENAME" "opcodeRename.toNat" opcodeRename.toNat
      , constCheck pairs "const.FUSE_WRITE" "opcodeWrite.toNat" opcodeWrite.toNat
      , constCheck pairs "const.FUSE_FSYNC" "opcodeFsync.toNat" opcodeFsync.toNat
      , constCheck pairs "const.FUSE_FLUSH" "opcodeFlush.toNat" opcodeFlush.toNat
      , constCheck pairs "const.FUSE_CREATE" "opcodeCreate.toNat" opcodeCreate.toNat
      , constCheck pairs "const.FUSE_RENAME2" "opcodeRename2.toNat" opcodeRename2.toNat
      , checkEq "opcodeAccess equals 34" (34 : UInt32) opcodeAccess
      , checkEq "passthroughFlags2 equals 32" (32 : UInt32) passthroughFlags2
      , constCheck pairs "const.FUSE_ACCESS" "opcodeAccess.toNat" opcodeAccess.toNat
      , constCheck pairs "const.FUSE_PASSTHROUGH_FLAGS2" "passthroughFlags2.toNat"
          passthroughFlags2.toNat
      ] }

def sampleLinkIn : Fuse.LinkIn := { oldnodeid := 0x0102030405060708 }

def sampleMknodIn : Fuse.MknodIn :=
  { mode := 0x11223344, rdev := 0x55667788, umask := 0x99aabbcc,
    padding := 0xddeeff00 }

def sampleSetxattrIn : Fuse.SetxattrIn :=
  { size := 0x11223344, flags := 0x55667788, setxattrFlags := 0x99aabbcc,
    padding := 0xddeeff00 }

def sampleGetxattrIn : Fuse.GetxattrIn :=
  { size := 0x11223344, padding := 0x55667788 }

def sampleGetxattrOut : Fuse.GetxattrOut :=
  { size := 0x99aabbcc, padding := 0xddeeff00 }

def sampleFallocateIn : Fuse.FallocateIn :=
  { fh := 0x0102030405060708, offset := 0x1112131415161718,
    length := 0x2122232425262728, mode := 0x31323334, padding := 0x41424344 }

def sampleLseekIn : Fuse.LseekIn :=
  { fh := 0x0102030405060708, offset := 0x1112131415161718,
    whence := 0x21222324, padding := 0x31323334 }

def sampleLseekOut : Fuse.LseekOut := { offset := 0x0102030405060708 }

def sampleCopyFileRangeIn : Fuse.CopyFileRangeIn :=
  { fhIn := 0x0102030405060708, offIn := 0x1112131415161718,
    nodeidOut := 0x2122232425262728, fhOut := 0x3132333435363738,
    offOut := 0x4142434445464748, len := 0x5152535455565758,
    flags := 0x6162636465666768 }

def sampleSxTime : Fuse.SxTime :=
  { sec := -2, nsec := 0x11223344, reserved := -3 }

def sampleStatx : Fuse.Statx :=
  { mask := 0x11223344, blksize := 0x55667788,
    attributes := 0x0102030405060708, nlink := 0x21222324, uid := 0x31323334,
    gid := 0x41424344, mode := 0x5152, spare0 := 0x6162,
    ino := 0x1112131415161718, size := 0x2122232425262728,
    blocks := 0x3132333435363738, attributesMask := 0x4142434445464748,
    atime := { sec := -2, nsec := 0x61626364, reserved := -3 },
    btime := { sec := 0x5152535455565758, nsec := 0x71727374, reserved := 0x8182 },
    ctime := { sec := 0x6162636465666768, nsec := 0x91929394, reserved := 0xa1a2 },
    mtime := { sec := 0x7172737475767778, nsec := 0xb1b2b3b4, reserved := 0xc1c2 },
    rdevMajor := 0xd1d2d3d4, rdevMinor := 0xe1e2e3e4,
    devMajor := 0xf1f2f3f4, devMinor := 0x01020304 }

def sampleStatxIn : Fuse.StatxIn :=
  { getattrFlags := 0x11223344, reserved := 0x55667788,
    fh := 0x0102030405060708, sxFlags := 0x21222324, sxMask := 0x31323334 }

def sampleStatxOut : Fuse.StatxOut :=
  { attrValid := 0x0102030405060708, attrValidNsec := 0x11223344,
    flags := 0x55667788, spare := (0, 0), stat := sampleStatx }

def sampleDirentPlus : Fuse.DirentPlus :=
  { entry := sampleEntryOut, ino := 0x9192939495969798,
    off := 0xa1a2a3a4a5a6a7a8, direntType := 0xb1b2b3b4,
    name := "abc".toUTF8 }

def sampleDirentPlus2 : Fuse.DirentPlus :=
  { sampleDirentPlus with
    ino := 0x1112131415161718, off := 0x2122232425262728,
    direntType := 0x31323334, name := "abcdefghij".toUTF8 }

def encodeDirentPlusRecords (records : List Fuse.DirentPlus) : ByteArray :=
  records.foldl (fun acc r => acc.append (encodeDirentPlus r)) (ByteArray.mk #[])

def overrunDirentPlusBytes : ByteArray := (zeroBytes 160).set! 144 100

def hexByteLengthCheck (pairs : List (String × String)) (key : String)
    (expected : Nat) : CheckCase :=
  let label := s!"hex length {key}"
  match fixtureBytes pairs key with
  | none => { label, passed := false, detail := s!"fixture {key} missing or malformed" }
  | some bytes => checkEq label expected bytes.size

def fixedTruncationCases {α : Type} (label : String) (size : Nat)
    (decode : ByteArray → Nat → Except Fuse.DecodeError α) : List CheckCase :=
  [ truncatedAtCheck s!"{label} length 0" size 0 (decode (zeroBytes 0) 0)
  , truncatedAtCheck s!"{label} length {size - 1}" size (size - 1)
      (decode (zeroBytes (size - 1)) 0)
  , truncatedAtCheck s!"{label} offset 1" (size + 1) size (decode (zeroBytes size) 1) ]

def xw1Group (pairs : List (String × String)) : CheckGroup :=
  { name := "XW1 fixed wire structs"
    cases :=
      [ sizeCheck pairs "fuse_link_in" linkInSize
      , natFixtureCheck pairs "offset fuse_link_in oldnodeid"
          "offset.fuse_link_in.oldnodeid" 0
      , decodeCheck pairs "hex.fuse_link_in" (decodeLinkIn · 0) sampleLinkIn
      , encodeCheck pairs "hex.fuse_link_in" encodeLinkIn sampleLinkIn
      , roundTripCheck "round-trip LinkIn" (decodeLinkIn · 0) encodeLinkIn sampleLinkIn
      , sizeCheck pairs "fuse_mknod_in" mknodInSize
      , natFixtureCheck pairs "offset fuse_mknod_in mode" "offset.fuse_mknod_in.mode" 0
      , natFixtureCheck pairs "offset fuse_mknod_in rdev" "offset.fuse_mknod_in.rdev" 4
      , natFixtureCheck pairs "offset fuse_mknod_in umask" "offset.fuse_mknod_in.umask" 8
      , natFixtureCheck pairs "offset fuse_mknod_in padding"
          "offset.fuse_mknod_in.padding" 12
      , decodeCheck pairs "hex.fuse_mknod_in" (decodeMknodIn · 0) sampleMknodIn
      , encodeCheck pairs "hex.fuse_mknod_in" encodeMknodIn sampleMknodIn
      , roundTripCheck "round-trip MknodIn" (decodeMknodIn · 0) encodeMknodIn sampleMknodIn
      , sizeCheck pairs "fuse_setxattr_in" setxattrInSize
      , natFixtureCheck pairs "offset fuse_setxattr_in size"
          "offset.fuse_setxattr_in.size" 0
      , natFixtureCheck pairs "offset fuse_setxattr_in flags"
          "offset.fuse_setxattr_in.flags" 4
      , natFixtureCheck pairs "offset fuse_setxattr_in setxattr_flags"
          "offset.fuse_setxattr_in.setxattr_flags" 8
      , natFixtureCheck pairs "offset fuse_setxattr_in padding"
          "offset.fuse_setxattr_in.padding" 12
      , decodeCheck pairs "hex.fuse_setxattr_in" (decodeSetxattrIn · 0) sampleSetxattrIn
      , encodeCheck pairs "hex.fuse_setxattr_in" encodeSetxattrIn sampleSetxattrIn
      , roundTripCheck "round-trip SetxattrIn" (decodeSetxattrIn · 0) encodeSetxattrIn
          sampleSetxattrIn
      , sizeCheck pairs "fuse_getxattr_in" getxattrInSize
      , natFixtureCheck pairs "offset fuse_getxattr_in size"
          "offset.fuse_getxattr_in.size" 0
      , natFixtureCheck pairs "offset fuse_getxattr_in padding"
          "offset.fuse_getxattr_in.padding" 4
      , decodeCheck pairs "hex.fuse_getxattr_in" (decodeGetxattrIn · 0) sampleGetxattrIn
      , encodeCheck pairs "hex.fuse_getxattr_in" encodeGetxattrIn sampleGetxattrIn
      , roundTripCheck "round-trip GetxattrIn" (decodeGetxattrIn · 0) encodeGetxattrIn
          sampleGetxattrIn
      , sizeCheck pairs "fuse_getxattr_out" getxattrOutSize
      , natFixtureCheck pairs "offset fuse_getxattr_out size"
          "offset.fuse_getxattr_out.size" 0
      , natFixtureCheck pairs "offset fuse_getxattr_out padding"
          "offset.fuse_getxattr_out.padding" 4
      , decodeCheck pairs "hex.fuse_getxattr_out" (decodeGetxattrOut · 0) sampleGetxattrOut
      , encodeCheck pairs "hex.fuse_getxattr_out" encodeGetxattrOut sampleGetxattrOut
      , roundTripCheck "round-trip GetxattrOut" (decodeGetxattrOut · 0) encodeGetxattrOut
          sampleGetxattrOut
      , sizeCheck pairs "fuse_fallocate_in" fallocateInSize
      , natFixtureCheck pairs "offset fuse_fallocate_in fh"
          "offset.fuse_fallocate_in.fh" 0
      , natFixtureCheck pairs "offset fuse_fallocate_in offset"
          "offset.fuse_fallocate_in.offset" 8
      , natFixtureCheck pairs "offset fuse_fallocate_in length"
          "offset.fuse_fallocate_in.length" 16
      , natFixtureCheck pairs "offset fuse_fallocate_in mode"
          "offset.fuse_fallocate_in.mode" 24
      , natFixtureCheck pairs "offset fuse_fallocate_in padding"
          "offset.fuse_fallocate_in.padding" 28
      , decodeCheck pairs "hex.fuse_fallocate_in" (decodeFallocateIn · 0)
          sampleFallocateIn
      , encodeCheck pairs "hex.fuse_fallocate_in" encodeFallocateIn sampleFallocateIn
      , roundTripCheck "round-trip FallocateIn" (decodeFallocateIn · 0)
          encodeFallocateIn sampleFallocateIn
      , sizeCheck pairs "fuse_lseek_in" lseekInSize
      , natFixtureCheck pairs "offset fuse_lseek_in fh" "offset.fuse_lseek_in.fh" 0
      , natFixtureCheck pairs "offset fuse_lseek_in offset"
          "offset.fuse_lseek_in.offset" 8
      , natFixtureCheck pairs "offset fuse_lseek_in whence"
          "offset.fuse_lseek_in.whence" 16
      , natFixtureCheck pairs "offset fuse_lseek_in padding"
          "offset.fuse_lseek_in.padding" 20
      , decodeCheck pairs "hex.fuse_lseek_in" (decodeLseekIn · 0) sampleLseekIn
      , encodeCheck pairs "hex.fuse_lseek_in" encodeLseekIn sampleLseekIn
      , roundTripCheck "round-trip LseekIn" (decodeLseekIn · 0) encodeLseekIn
          sampleLseekIn
      , sizeCheck pairs "fuse_lseek_out" lseekOutSize
      , natFixtureCheck pairs "offset fuse_lseek_out offset"
          "offset.fuse_lseek_out.offset" 0
      , decodeCheck pairs "hex.fuse_lseek_out" (decodeLseekOut · 0) sampleLseekOut
      , encodeCheck pairs "hex.fuse_lseek_out" encodeLseekOut sampleLseekOut
      , roundTripCheck "round-trip LseekOut" (decodeLseekOut · 0) encodeLseekOut
          sampleLseekOut
      , sizeCheck pairs "fuse_copy_file_range_in" copyFileRangeInSize
      , natFixtureCheck pairs "offset fuse_copy_file_range_in fh_in"
          "offset.fuse_copy_file_range_in.fh_in" 0
      , natFixtureCheck pairs "offset fuse_copy_file_range_in off_in"
          "offset.fuse_copy_file_range_in.off_in" 8
      , natFixtureCheck pairs "offset fuse_copy_file_range_in nodeid_out"
          "offset.fuse_copy_file_range_in.nodeid_out" 16
      , natFixtureCheck pairs "offset fuse_copy_file_range_in fh_out"
          "offset.fuse_copy_file_range_in.fh_out" 24
      , natFixtureCheck pairs "offset fuse_copy_file_range_in off_out"
          "offset.fuse_copy_file_range_in.off_out" 32
      , natFixtureCheck pairs "offset fuse_copy_file_range_in len"
          "offset.fuse_copy_file_range_in.len" 40
      , natFixtureCheck pairs "offset fuse_copy_file_range_in flags"
          "offset.fuse_copy_file_range_in.flags" 48
      , decodeCheck pairs "hex.fuse_copy_file_range_in" (decodeCopyFileRangeIn · 0)
          sampleCopyFileRangeIn
      , encodeCheck pairs "hex.fuse_copy_file_range_in" encodeCopyFileRangeIn
          sampleCopyFileRangeIn
      , roundTripCheck "round-trip CopyFileRangeIn" (decodeCopyFileRangeIn · 0)
          encodeCopyFileRangeIn sampleCopyFileRangeIn
      , sizeCheck pairs "fuse_sx_time" sxTimeSize
      , natFixtureCheck pairs "offset fuse_sx_time tv_sec"
          "offset.fuse_sx_time.tv_sec" 0
      , natFixtureCheck pairs "offset fuse_sx_time tv_nsec"
          "offset.fuse_sx_time.tv_nsec" 8
      , natFixtureCheck pairs "offset fuse_sx_time __reserved"
          "offset.fuse_sx_time.__reserved" 12
      , decodeCheck pairs "hex.fuse_sx_time" (decodeSxTime · 0) sampleSxTime
      , encodeCheck pairs "hex.fuse_sx_time" encodeSxTime sampleSxTime
      , roundTripCheck "round-trip SxTime" (decodeSxTime · 0) encodeSxTime sampleSxTime
      , sizeCheck pairs "fuse_statx" statxSize
      , natFixtureCheck pairs "offset fuse_statx mask" "offset.fuse_statx.mask" 0
      , natFixtureCheck pairs "offset fuse_statx blksize" "offset.fuse_statx.blksize" 4
      , natFixtureCheck pairs "offset fuse_statx attributes"
          "offset.fuse_statx.attributes" 8
      , natFixtureCheck pairs "offset fuse_statx nlink" "offset.fuse_statx.nlink" 16
      , natFixtureCheck pairs "offset fuse_statx uid" "offset.fuse_statx.uid" 20
      , natFixtureCheck pairs "offset fuse_statx gid" "offset.fuse_statx.gid" 24
      , natFixtureCheck pairs "offset fuse_statx mode" "offset.fuse_statx.mode" 28
      , natFixtureCheck pairs "offset fuse_statx __spare0"
          "offset.fuse_statx.__spare0" 30
      , natFixtureCheck pairs "offset fuse_statx ino" "offset.fuse_statx.ino" 32
      , natFixtureCheck pairs "offset fuse_statx size" "offset.fuse_statx.size" 40
      , natFixtureCheck pairs "offset fuse_statx blocks" "offset.fuse_statx.blocks" 48
      , natFixtureCheck pairs "offset fuse_statx attributes_mask"
          "offset.fuse_statx.attributes_mask" 56
      , natFixtureCheck pairs "offset fuse_statx atime" "offset.fuse_statx.atime" 64
      , natFixtureCheck pairs "offset fuse_statx btime" "offset.fuse_statx.btime" 80
      , natFixtureCheck pairs "offset fuse_statx ctime" "offset.fuse_statx.ctime" 96
      , natFixtureCheck pairs "offset fuse_statx mtime" "offset.fuse_statx.mtime" 112
      , natFixtureCheck pairs "offset fuse_statx rdev_major"
          "offset.fuse_statx.rdev_major" 128
      , natFixtureCheck pairs "offset fuse_statx rdev_minor"
          "offset.fuse_statx.rdev_minor" 132
      , natFixtureCheck pairs "offset fuse_statx dev_major"
          "offset.fuse_statx.dev_major" 136
      , natFixtureCheck pairs "offset fuse_statx dev_minor"
          "offset.fuse_statx.dev_minor" 140
      , natFixtureCheck pairs "offset fuse_statx __spare2"
          "offset.fuse_statx.__spare2" 144
      , decodeCheck pairs "hex.fuse_statx" (decodeStatx · 0) sampleStatx
      , encodeCheck pairs "hex.fuse_statx" encodeStatx sampleStatx
      , roundTripCheck "round-trip Statx" (decodeStatx · 0) encodeStatx sampleStatx
      , sizeCheck pairs "fuse_statx_in" statxInSize
      , natFixtureCheck pairs "offset fuse_statx_in getattr_flags"
          "offset.fuse_statx_in.getattr_flags" 0
      , natFixtureCheck pairs "offset fuse_statx_in reserved"
          "offset.fuse_statx_in.reserved" 4
      , natFixtureCheck pairs "offset fuse_statx_in fh" "offset.fuse_statx_in.fh" 8
      , natFixtureCheck pairs "offset fuse_statx_in sx_flags"
          "offset.fuse_statx_in.sx_flags" 16
      , natFixtureCheck pairs "offset fuse_statx_in sx_mask"
          "offset.fuse_statx_in.sx_mask" 20
      , decodeCheck pairs "hex.fuse_statx_in" (decodeStatxIn · 0) sampleStatxIn
      , encodeCheck pairs "hex.fuse_statx_in" encodeStatxIn sampleStatxIn
      , roundTripCheck "round-trip StatxIn" (decodeStatxIn · 0) encodeStatxIn
          sampleStatxIn
      , sizeCheck pairs "fuse_statx_out" statxOutSize
      , natFixtureCheck pairs "offset fuse_statx_out attr_valid"
          "offset.fuse_statx_out.attr_valid" 0
      , natFixtureCheck pairs "offset fuse_statx_out attr_valid_nsec"
          "offset.fuse_statx_out.attr_valid_nsec" 8
      , natFixtureCheck pairs "offset fuse_statx_out flags"
          "offset.fuse_statx_out.flags" 12
      , natFixtureCheck pairs "offset fuse_statx_out spare"
          "offset.fuse_statx_out.spare" 16
      , natFixtureCheck pairs "offset fuse_statx_out stat"
          "offset.fuse_statx_out.stat" 32
      , decodeCheck pairs "hex.fuse_statx_out" (decodeStatxOut · 0) sampleStatxOut
      , encodeCheck pairs "hex.fuse_statx_out" encodeStatxOut sampleStatxOut
      , roundTripCheck "round-trip StatxOut" (decodeStatxOut · 0) encodeStatxOut
          sampleStatxOut
      , checkEq "setxattrCompatInSize equals 8" 8 setxattrCompatInSize
      , checkEq "setxattrAclKillSgid equals 1" (1 : UInt32) setxattrAclKillSgid
      ] }

def xw2Group (pairs : List (String × String)) : CheckGroup :=
  let encodedSample := encodeDirentPlus sampleDirentPlus
  let twoRecords :=
    (encodeDirentPlus sampleDirentPlus).append (encodeDirentPlus sampleDirentPlus2)
  let listTrailing :=
    (encodeDirentPlus sampleDirentPlus).append (ByteArray.mk #[(0 : UInt8)])
  { name := "XW2 direntplus wire"
    cases :=
      [ checkEq "direntplusHeaderSize equals 152" 152 direntplusHeaderSize
      , checkEq "direntPlusAlign 0 equals 0" 0 (direntPlusAlign 0)
      , checkEq "direntPlusAlign 8 equals 8" 8 (direntPlusAlign 8)
      , checkEq "direntPlusAlign 9 equals 16" 16 (direntPlusAlign 9)
      , checkEq "direntPlusSize 0 equals 152" 152 (direntPlusSize 0)
      , checkEq "direntPlusSize 3 equals 160" 160 (direntPlusSize 3)
      , checkEq "direntPlusSize 8 equals 160" 160 (direntPlusSize 8)
      , checkEq "direntPlusSize 10 equals 168" 168 (direntPlusSize 10)
      , sizeCheck pairs "fuse_direntplus" direntplusHeaderSize
      , natFixtureCheck pairs "offset fuse_direntplus entry_out"
          "offset.fuse_direntplus.entry_out" 0
      , natFixtureCheck pairs "offset fuse_direntplus dirent"
          "offset.fuse_direntplus.dirent" 128
      , natFixtureCheck pairs "offset fuse_direntplus dirent.name"
          "offset.fuse_direntplus.dirent.name" 152
      , encodeCheck pairs "hex.fuse_direntplus" encodeDirentPlus sampleDirentPlus
      , checkEq "encoded direntplus length" (direntPlusSize sampleDirentPlus.name.size)
          encodedSample.size
      , checkEq "encoded direntplus entry at 0" (encodeEntryOut sampleEntryOut).toList
          (encodedSample.extract 0 128).toList
      , checkEq "encoded direntplus namelen at 144" [3, 0, 0, 0]
          (encodedSample.extract 144 148).toList
      , checkEq "encoded direntplus type at 148" [0xb4, 0xb3, 0xb2, 0xb1]
          (encodedSample.extract 148 152).toList
      , checkEq "encoded direntplus name at 152" "abc".toUTF8.toList
          (encodedSample.extract 152 155).toList
      , checkEq "encoded direntplus padding after 155" (List.replicate 5 (0 : UInt8))
          (encodedSample.extract 155 160).toList
      , decodeCheck pairs "hex.fuse_direntplus" (decodeDirentPlus · 0)
          (sampleDirentPlus, direntPlusSize sampleDirentPlus.name.size)
      , decodeCheck pairs "hex.fuse_direntplus" decodeDirentPlusList
          [sampleDirentPlus]
      , checkEq "decode two direntplus records" (Except.ok [sampleDirentPlus, sampleDirentPlus2])
          (decodeDirentPlusList twoRecords)
      , checkEq "re-encode two direntplus records" twoRecords.toList
          (encodeDirentPlusRecords [sampleDirentPlus, sampleDirentPlus2]).toList
      , truncatedAtCheck "direntplus overrunning namelen" 256 160
          (decodeDirentPlus overrunDirentPlusBytes 0)
      , truncatedAtCheck "direntplus list trailing byte" 312 161
          (decodeDirentPlusList listTrailing)
      ] }

def xw3Group : CheckGroup :=
  { name := "XW3 added decoder refusals"
    cases :=
      fixedTruncationCases "LinkIn" linkInSize (fun b off => decodeLinkIn b off) ++
      fixedTruncationCases "MknodIn" mknodInSize (fun b off => decodeMknodIn b off) ++
      fixedTruncationCases "SetxattrIn" setxattrInSize (fun b off => decodeSetxattrIn b off) ++
      fixedTruncationCases "GetxattrIn" getxattrInSize (fun b off => decodeGetxattrIn b off) ++
      fixedTruncationCases "GetxattrOut" getxattrOutSize (fun b off => decodeGetxattrOut b off) ++
      fixedTruncationCases "FallocateIn" fallocateInSize
        (fun b off => decodeFallocateIn b off) ++
      fixedTruncationCases "LseekIn" lseekInSize (fun b off => decodeLseekIn b off) ++
      fixedTruncationCases "LseekOut" lseekOutSize (fun b off => decodeLseekOut b off) ++
      fixedTruncationCases "CopyFileRangeIn" copyFileRangeInSize
        (fun b off => decodeCopyFileRangeIn b off) ++
      fixedTruncationCases "SxTime" sxTimeSize (fun b off => decodeSxTime b off) ++
      fixedTruncationCases "StatxIn" statxInSize (fun b off => decodeStatxIn b off) ++
      fixedTruncationCases "StatxOut" statxOutSize (fun b off => decodeStatxOut b off) ++
      fixedTruncationCases "Statx" statxSize (fun b off => decodeStatx b off) ++
      [ truncatedAtCheck "DirentPlus short header" direntplusHeaderSize 151
          (decodeDirentPlus (zeroBytes 151) 0)
      , truncatedAtCheck "DirentPlus truncated record" 160 159
          (decodeDirentPlus ((encodeDirentPlus sampleDirentPlus).extract 0 159) 0)
      , truncatedAtCheck "DirentPlus overrunning namelen" 256 160
          (decodeDirentPlus overrunDirentPlusBytes 0)
      , truncatedAtCheck "DirentPlus list trailing byte" 312 161
          (decodeDirentPlusList
            ((encodeDirentPlus sampleDirentPlus).append (ByteArray.mk #[(0 : UInt8)])))
      ] }

def xw4Group (pairs : List (String × String)) : CheckGroup :=
  { name := "XW4 added ABI fixture keys"
    cases :=
      [ sizeCheck pairs "fuse_link_in" 8
      , sizeCheck pairs "fuse_mknod_in" 16
      , sizeCheck pairs "fuse_setxattr_in" 16
      , sizeCheck pairs "fuse_getxattr_in" 8
      , sizeCheck pairs "fuse_getxattr_out" 8
      , sizeCheck pairs "fuse_fallocate_in" 32
      , sizeCheck pairs "fuse_lseek_in" 24
      , sizeCheck pairs "fuse_lseek_out" 8
      , sizeCheck pairs "fuse_copy_file_range_in" 56
      , sizeCheck pairs "fuse_sx_time" 16
      , sizeCheck pairs "fuse_statx" 256
      , sizeCheck pairs "fuse_statx_in" 24
      , sizeCheck pairs "fuse_statx_out" 288
      , sizeCheck pairs "fuse_direntplus" 152
      , natFixtureCheck pairs "offset fuse_link_in oldnodeid"
          "offset.fuse_link_in.oldnodeid" 0
      , natFixtureCheck pairs "offset fuse_mknod_in mode" "offset.fuse_mknod_in.mode" 0
      , natFixtureCheck pairs "offset fuse_mknod_in rdev" "offset.fuse_mknod_in.rdev" 4
      , natFixtureCheck pairs "offset fuse_mknod_in umask" "offset.fuse_mknod_in.umask" 8
      , natFixtureCheck pairs "offset fuse_mknod_in padding"
          "offset.fuse_mknod_in.padding" 12
      , natFixtureCheck pairs "offset fuse_setxattr_in size"
          "offset.fuse_setxattr_in.size" 0
      , natFixtureCheck pairs "offset fuse_setxattr_in flags"
          "offset.fuse_setxattr_in.flags" 4
      , natFixtureCheck pairs "offset fuse_setxattr_in setxattr_flags"
          "offset.fuse_setxattr_in.setxattr_flags" 8
      , natFixtureCheck pairs "offset fuse_setxattr_in padding"
          "offset.fuse_setxattr_in.padding" 12
      , natFixtureCheck pairs "offset fuse_getxattr_in size"
          "offset.fuse_getxattr_in.size" 0
      , natFixtureCheck pairs "offset fuse_getxattr_in padding"
          "offset.fuse_getxattr_in.padding" 4
      , natFixtureCheck pairs "offset fuse_getxattr_out size"
          "offset.fuse_getxattr_out.size" 0
      , natFixtureCheck pairs "offset fuse_getxattr_out padding"
          "offset.fuse_getxattr_out.padding" 4
      , natFixtureCheck pairs "offset fuse_fallocate_in fh"
          "offset.fuse_fallocate_in.fh" 0
      , natFixtureCheck pairs "offset fuse_fallocate_in offset"
          "offset.fuse_fallocate_in.offset" 8
      , natFixtureCheck pairs "offset fuse_fallocate_in length"
          "offset.fuse_fallocate_in.length" 16
      , natFixtureCheck pairs "offset fuse_fallocate_in mode"
          "offset.fuse_fallocate_in.mode" 24
      , natFixtureCheck pairs "offset fuse_fallocate_in padding"
          "offset.fuse_fallocate_in.padding" 28
      , natFixtureCheck pairs "offset fuse_lseek_in fh" "offset.fuse_lseek_in.fh" 0
      , natFixtureCheck pairs "offset fuse_lseek_in offset"
          "offset.fuse_lseek_in.offset" 8
      , natFixtureCheck pairs "offset fuse_lseek_in whence"
          "offset.fuse_lseek_in.whence" 16
      , natFixtureCheck pairs "offset fuse_lseek_in padding"
          "offset.fuse_lseek_in.padding" 20
      , natFixtureCheck pairs "offset fuse_lseek_out offset"
          "offset.fuse_lseek_out.offset" 0
      , natFixtureCheck pairs "offset fuse_copy_file_range_in fh_in"
          "offset.fuse_copy_file_range_in.fh_in" 0
      , natFixtureCheck pairs "offset fuse_copy_file_range_in off_in"
          "offset.fuse_copy_file_range_in.off_in" 8
      , natFixtureCheck pairs "offset fuse_copy_file_range_in nodeid_out"
          "offset.fuse_copy_file_range_in.nodeid_out" 16
      , natFixtureCheck pairs "offset fuse_copy_file_range_in fh_out"
          "offset.fuse_copy_file_range_in.fh_out" 24
      , natFixtureCheck pairs "offset fuse_copy_file_range_in off_out"
          "offset.fuse_copy_file_range_in.off_out" 32
      , natFixtureCheck pairs "offset fuse_copy_file_range_in len"
          "offset.fuse_copy_file_range_in.len" 40
      , natFixtureCheck pairs "offset fuse_copy_file_range_in flags"
          "offset.fuse_copy_file_range_in.flags" 48
      , natFixtureCheck pairs "offset fuse_sx_time tv_sec"
          "offset.fuse_sx_time.tv_sec" 0
      , natFixtureCheck pairs "offset fuse_sx_time tv_nsec"
          "offset.fuse_sx_time.tv_nsec" 8
      , natFixtureCheck pairs "offset fuse_sx_time __reserved"
          "offset.fuse_sx_time.__reserved" 12
      , natFixtureCheck pairs "offset fuse_statx mask" "offset.fuse_statx.mask" 0
      , natFixtureCheck pairs "offset fuse_statx blksize" "offset.fuse_statx.blksize" 4
      , natFixtureCheck pairs "offset fuse_statx attributes"
          "offset.fuse_statx.attributes" 8
      , natFixtureCheck pairs "offset fuse_statx nlink" "offset.fuse_statx.nlink" 16
      , natFixtureCheck pairs "offset fuse_statx uid" "offset.fuse_statx.uid" 20
      , natFixtureCheck pairs "offset fuse_statx gid" "offset.fuse_statx.gid" 24
      , natFixtureCheck pairs "offset fuse_statx mode" "offset.fuse_statx.mode" 28
      , natFixtureCheck pairs "offset fuse_statx __spare0"
          "offset.fuse_statx.__spare0" 30
      , natFixtureCheck pairs "offset fuse_statx ino" "offset.fuse_statx.ino" 32
      , natFixtureCheck pairs "offset fuse_statx size" "offset.fuse_statx.size" 40
      , natFixtureCheck pairs "offset fuse_statx blocks" "offset.fuse_statx.blocks" 48
      , natFixtureCheck pairs "offset fuse_statx attributes_mask"
          "offset.fuse_statx.attributes_mask" 56
      , natFixtureCheck pairs "offset fuse_statx atime" "offset.fuse_statx.atime" 64
      , natFixtureCheck pairs "offset fuse_statx btime" "offset.fuse_statx.btime" 80
      , natFixtureCheck pairs "offset fuse_statx ctime" "offset.fuse_statx.ctime" 96
      , natFixtureCheck pairs "offset fuse_statx mtime" "offset.fuse_statx.mtime" 112
      , natFixtureCheck pairs "offset fuse_statx rdev_major"
          "offset.fuse_statx.rdev_major" 128
      , natFixtureCheck pairs "offset fuse_statx rdev_minor"
          "offset.fuse_statx.rdev_minor" 132
      , natFixtureCheck pairs "offset fuse_statx dev_major"
          "offset.fuse_statx.dev_major" 136
      , natFixtureCheck pairs "offset fuse_statx dev_minor"
          "offset.fuse_statx.dev_minor" 140
      , natFixtureCheck pairs "offset fuse_statx __spare2"
          "offset.fuse_statx.__spare2" 144
      , natFixtureCheck pairs "offset fuse_statx_in getattr_flags"
          "offset.fuse_statx_in.getattr_flags" 0
      , natFixtureCheck pairs "offset fuse_statx_in reserved"
          "offset.fuse_statx_in.reserved" 4
      , natFixtureCheck pairs "offset fuse_statx_in fh" "offset.fuse_statx_in.fh" 8
      , natFixtureCheck pairs "offset fuse_statx_in sx_flags"
          "offset.fuse_statx_in.sx_flags" 16
      , natFixtureCheck pairs "offset fuse_statx_in sx_mask"
          "offset.fuse_statx_in.sx_mask" 20
      , natFixtureCheck pairs "offset fuse_statx_out attr_valid"
          "offset.fuse_statx_out.attr_valid" 0
      , natFixtureCheck pairs "offset fuse_statx_out attr_valid_nsec"
          "offset.fuse_statx_out.attr_valid_nsec" 8
      , natFixtureCheck pairs "offset fuse_statx_out flags"
          "offset.fuse_statx_out.flags" 12
      , natFixtureCheck pairs "offset fuse_statx_out spare"
          "offset.fuse_statx_out.spare" 16
      , natFixtureCheck pairs "offset fuse_statx_out stat"
          "offset.fuse_statx_out.stat" 32
      , natFixtureCheck pairs "offset fuse_direntplus entry_out"
          "offset.fuse_direntplus.entry_out" 0
      , natFixtureCheck pairs "offset fuse_direntplus dirent"
          "offset.fuse_direntplus.dirent" 128
      , natFixtureCheck pairs "offset fuse_direntplus dirent.name"
          "offset.fuse_direntplus.dirent.name" 152
      , hexFixtureSizeCheck pairs "hex.fuse_link_in" "size.fuse_link_in"
      , hexFixtureSizeCheck pairs "hex.fuse_mknod_in" "size.fuse_mknod_in"
      , hexFixtureSizeCheck pairs "hex.fuse_setxattr_in" "size.fuse_setxattr_in"
      , hexFixtureSizeCheck pairs "hex.fuse_getxattr_in" "size.fuse_getxattr_in"
      , hexFixtureSizeCheck pairs "hex.fuse_getxattr_out" "size.fuse_getxattr_out"
      , hexFixtureSizeCheck pairs "hex.fuse_fallocate_in" "size.fuse_fallocate_in"
      , hexFixtureSizeCheck pairs "hex.fuse_lseek_in" "size.fuse_lseek_in"
      , hexFixtureSizeCheck pairs "hex.fuse_lseek_out" "size.fuse_lseek_out"
      , hexFixtureSizeCheck pairs "hex.fuse_copy_file_range_in"
          "size.fuse_copy_file_range_in"
      , hexFixtureSizeCheck pairs "hex.fuse_sx_time" "size.fuse_sx_time"
      , hexFixtureSizeCheck pairs "hex.fuse_statx" "size.fuse_statx"
      , hexFixtureSizeCheck pairs "hex.fuse_statx_in" "size.fuse_statx_in"
      , hexFixtureSizeCheck pairs "hex.fuse_statx_out" "size.fuse_statx_out"
      , hexByteLengthCheck pairs "hex.fuse_direntplus" 160
      , natFixtureCheck pairs "const.FUSE_COMPAT_SETXATTR_IN_SIZE"
          "const.FUSE_COMPAT_SETXATTR_IN_SIZE" 8
      , natFixtureCheck pairs "const.FUSE_SETXATTR_ACL_KILL_SGID"
          "const.FUSE_SETXATTR_ACL_KILL_SGID" 1
      ] }

def sampleSetxattrValue : ByteArray :=
  ByteArray.mk #[(0x11 : UInt8), (0x22 : UInt8), (0x33 : UInt8), (0x44 : UInt8)]

def sampleSetxattrFull : Fuse.SetxattrIn :=
  { sampleSetxattrIn with size := UInt32.ofNat sampleSetxattrValue.size }

def sampleSetxattrCompat : Fuse.GetxattrIn :=
  { size := 3, padding := 0x55667788 }

def sampleSetxattrCompatValue : ByteArray :=
  ByteArray.mk #[(0x01 : UInt8), (0x02 : UInt8), (0x03 : UInt8)]

def sampleSetxattrCompatDecoded : Fuse.SetxattrIn :=
  { size := 3, flags := 0x55667788, setxattrFlags := 0, padding := 0 }

def sampleSymlinkName : ByteArray := "sym".toUTF8
def sampleSymlinkTarget : ByteArray := "tgt".toUTF8
def sampleLinkName : ByteArray := "lnk".toUTF8
def sampleMknodName : ByteArray := "nod".toUTF8
def sampleXattrName : ByteArray := "user.test".toUTF8

def xw5SymlinkBody : ByteArray :=
  (sampleSymlinkName.append nulByte).append (sampleSymlinkTarget.append nulByte)

def xw5LinkBody : ByteArray :=
  (encodeLinkIn sampleLinkIn).append (sampleLinkName.append nulByte)

def xw5MknodBody : ByteArray :=
  (encodeMknodIn sampleMknodIn).append (sampleMknodName.append nulByte)

def xw5SetxattrBody : ByteArray :=
  ((encodeSetxattrIn sampleSetxattrFull).append
    (sampleXattrName.append nulByte)).append sampleSetxattrValue

def xw5SetxattrCompatBody : ByteArray :=
  ((encodeGetxattrIn sampleSetxattrCompat).append
    (sampleNameA.append nulByte)).append sampleSetxattrCompatValue

def xw5SetxattrCompatCanonicalBody : ByteArray :=
  ((encodeSetxattrIn sampleSetxattrCompatDecoded).append
    (sampleNameA.append nulByte)).append sampleSetxattrCompatValue

def xw5GetxattrBody : ByteArray :=
  (encodeGetxattrIn sampleGetxattrIn).append (sampleXattrName.append nulByte)

def xw5RemovexattrBody : ByteArray := sampleXattrName.append nulByte

def xw5CodecCases (label : String) (opcode : UInt32) (body : ByteArray)
    (typed : Fuse.RequestBody) : List CheckCase :=
  [ requestCheck s!"decode {label}" opcode body typed
  , requestEncodeCheck s!"encode {label}" opcode body typed
  , requestRoundTripCheck s!"round-trip {label}" opcode body typed
  ]

def xw5CodecCasesFlags (label : String) (opcode : UInt32) (body : ByteArray)
    (negotiatedFlags : UInt32) (typed : Fuse.RequestBody) : List CheckCase :=
  [ requestCheckFlags s!"decode {label}" opcode body negotiatedFlags typed
  , requestEncodeCheck s!"encode {label}" opcode body typed
  , requestRoundTripCheckFlags s!"round-trip {label}" opcode body negotiatedFlags typed
  ]

def xw5Group (pairs : List (String × String)) : CheckGroup :=
  let symlinkTrailing := xw5SymlinkBody.append trailingByte
  let mknodMissing := encodeMknodIn sampleMknodIn
  let mknodEmpty := (encodeMknodIn sampleMknodIn).append nulByte
  let mknodTrailing := xw5MknodBody.append trailingByte
  let linkMissing := encodeLinkIn sampleLinkIn
  let linkEmpty := (encodeLinkIn sampleLinkIn).append nulByte
  let linkTrailing := xw5LinkBody.append trailingByte
  let getxattrMissing := encodeGetxattrIn sampleGetxattrIn
  let getxattrEmpty := (encodeGetxattrIn sampleGetxattrIn).append nulByte
  let getxattrTrailing := xw5GetxattrBody.append trailingByte
  let setxattrSizeMismatch :=
    ((ByteArray.mk #[(5 : UInt8), (0 : UInt8), (0 : UInt8), (0 : UInt8)]).append
      (zeroBytes 12)).append
      (ByteArray.mk #[(97 : UInt8), (0 : UInt8), (17 : UInt8), (34 : UInt8)])
  let setxattrTrailing := xw5SetxattrBody.append trailingByte
  let removexattrMissing := sampleNameA
  { name := "XW5 extended requests"
    cases :=
      xw5CodecCases "READLINK" opcodeReadlink (ByteArray.mk #[]) (.readlink) ++
      xw5CodecCases "SYMLINK" opcodeSymlink xw5SymlinkBody
        (.symlink sampleSymlinkName sampleSymlinkTarget) ++
      xw5CodecCases "MKNOD" opcodeMknod xw5MknodBody
        (.mknod sampleMknodIn sampleMknodName) ++
      xw5CodecCases "LINK" opcodeLink xw5LinkBody
        (.link sampleLinkIn sampleLinkName) ++
      xw5CodecCasesFlags "SETXATTR full" opcodeSetxattr xw5SetxattrBody setxattrExt
        (.setxattr sampleSetxattrFull sampleXattrName sampleSetxattrValue) ++
      [ requestCheck "decode SETXATTR compat" opcodeSetxattr xw5SetxattrCompatBody
          (.setxattr sampleSetxattrCompatDecoded sampleNameA sampleSetxattrCompatValue)
      , requestEncodeCheck "encode SETXATTR compat emits full struct" opcodeSetxattr
          xw5SetxattrCompatCanonicalBody
          (.setxattr sampleSetxattrCompatDecoded sampleNameA sampleSetxattrCompatValue)
      , requestRoundTripCheckFlags "round-trip SETXATTR compat canonical" opcodeSetxattr
          xw5SetxattrCompatCanonicalBody setxattrExt
          (.setxattr sampleSetxattrCompatDecoded sampleNameA sampleSetxattrCompatValue)
      ] ++
      xw5CodecCases "GETXATTR" opcodeGetxattr xw5GetxattrBody
        (.getxattr sampleGetxattrIn sampleXattrName) ++
      xw5CodecCases "LISTXATTR" opcodeListxattr (encodeGetxattrIn sampleGetxattrIn)
        (.listxattr sampleGetxattrIn) ++
      xw5CodecCases "REMOVEXATTR" opcodeRemovexattr xw5RemovexattrBody
        (.removexattr sampleXattrName) ++
      xw5CodecCases "FSYNCDIR" opcodeFsyncdir (encodeFsyncIn sampleFsyncIn)
        (.fsyncdir sampleFsyncIn) ++
      xw5CodecCases "FALLOCATE" opcodeFallocate (encodeFallocateIn sampleFallocateIn)
        (.fallocate sampleFallocateIn) ++
      xw5CodecCases "READDIRPLUS" opcodeReaddirplus (encodeReadIn sampleReadIn)
        (.readdirplus sampleReadIn) ++
      xw5CodecCases "LSEEK" opcodeLseek (encodeLseekIn sampleLseekIn)
        (.lseek sampleLseekIn) ++
      xw5CodecCases "COPY_FILE_RANGE" opcodeCopyFileRange
        (encodeCopyFileRangeIn sampleCopyFileRangeIn)
        (.copyFileRange sampleCopyFileRangeIn) ++
      xw5CodecCases "STATX" opcodeStatx (encodeStatxIn sampleStatxIn)
        (.statx sampleStatxIn) ++
      [ requestTruncatedCheck "short MKNOD fixed struct" 56 opcodeMknod (zeroBytes 15)
      , requestTruncatedCheck "short LINK fixed struct" 48 opcodeLink (zeroBytes 7)
      , requestTruncatedCheck "short GETXATTR fixed struct" 48 opcodeGetxattr
          (zeroBytes 7)
      , requestTruncatedCheck "short LISTXATTR fixed struct" 48 opcodeListxattr
          (zeroBytes 7)
      , requestTruncatedCheck "short SETXATTR fixed struct" 48 opcodeSetxattr
          (zeroBytes 7)
      , requestTruncatedCheck "short FSYNCDIR fixed struct" 56 opcodeFsyncdir
          (zeroBytes 15)
      , requestTruncatedCheck "short FALLOCATE fixed struct" 72 opcodeFallocate
          (zeroBytes 31)
      , requestTruncatedCheck "short READDIRPLUS fixed struct" 80 opcodeReaddirplus
          (zeroBytes 39)
      , requestTruncatedCheck "short LSEEK fixed struct" 64 opcodeLseek
          (zeroBytes 23)
      , requestTruncatedCheck "short COPY_FILE_RANGE fixed struct" 96
          opcodeCopyFileRange (zeroBytes 55)
      , requestTruncatedCheck "short STATX fixed struct" 64 opcodeStatx
          (zeroBytes 23)
      , requestMalformedCheck "non-empty READLINK body" opcodeReadlink
          (ByteArray.mk #[(1 : UInt8)])
      , requestMalformedCheck "SYMLINK missing name terminator" opcodeSymlink
          (ByteArray.mk #[(97 : UInt8)])
      , requestMalformedCheck "SYMLINK empty name" opcodeSymlink nulByte
      , requestMalformedCheck "SYMLINK missing target terminator" opcodeSymlink
          (ByteArray.mk #[(97 : UInt8), (0 : UInt8), (98 : UInt8)])
      , requestMalformedCheck "SYMLINK empty target" opcodeSymlink
          (ByteArray.mk #[(97 : UInt8), (0 : UInt8), (0 : UInt8)])
      , requestMalformedCheck "SYMLINK trailing bytes after target" opcodeSymlink
          symlinkTrailing
      , requestMalformedCheck "MKNOD missing name" opcodeMknod mknodMissing
      , requestMalformedCheck "MKNOD empty name" opcodeMknod mknodEmpty
      , requestMalformedCheck "MKNOD trailing name bytes" opcodeMknod mknodTrailing
      , requestMalformedCheck "LINK missing name" opcodeLink linkMissing
      , requestMalformedCheck "LINK empty name" opcodeLink linkEmpty
      , requestMalformedCheck "LINK trailing name bytes" opcodeLink linkTrailing
      , requestMalformedCheck "GETXATTR missing name" opcodeGetxattr getxattrMissing
      , requestMalformedCheck "GETXATTR empty name" opcodeGetxattr getxattrEmpty
      , requestMalformedCheck "GETXATTR trailing name bytes" opcodeGetxattr
          getxattrTrailing
      , requestMalformedCheckFlags "SETXATTR missing name" opcodeSetxattr (zeroBytes 16)
          setxattrExt
      , requestMalformedCheckFlags "SETXATTR empty name" opcodeSetxattr
          ((zeroBytes 16).append nulByte) setxattrExt
      , requestMalformedCheckFlags "SETXATTR declared size mismatch" opcodeSetxattr
          setxattrSizeMismatch setxattrExt
      , requestMalformedCheckFlags "SETXATTR trailing bytes after value" opcodeSetxattr
          setxattrTrailing setxattrExt
      , requestMalformedCheck "REMOVEXATTR missing name terminator" opcodeRemovexattr
          removexattrMissing
      , requestMalformedCheck "REMOVEXATTR empty name" opcodeRemovexattr nulByte
      , requestMalformedCheck "overlong LISTXATTR body" opcodeListxattr (zeroBytes 9)
      , requestMalformedCheck "overlong FSYNCDIR body" opcodeFsyncdir (zeroBytes 17)
      , requestMalformedCheck "overlong FALLOCATE body" opcodeFallocate (zeroBytes 33)
      , requestMalformedCheck "overlong READDIRPLUS body" opcodeReaddirplus
          (zeroBytes 41)
      , requestMalformedCheck "overlong LSEEK body" opcodeLseek (zeroBytes 25)
      , requestMalformedCheck "overlong COPY_FILE_RANGE body" opcodeCopyFileRange
          (zeroBytes 57)
      , requestMalformedCheck "overlong STATX body" opcodeStatx (zeroBytes 25)
      ] ++
      ([31, 32, 33, 37, 39, 40, 48, 49, 50, 51] : List UInt32).map
        (fun op =>
          requestCheck s!"remaining out-of-scope opcode {op} decodes as unknown" op
            (ByteArray.mk #[(0x78 : UInt8), (0x00 : UInt8)]) (.unknown op)) ++
      [ checkEq "opcodeReadlink equals 5" (5 : UInt32) opcodeReadlink
      , constCheck pairs "const.FUSE_READLINK" "opcodeReadlink.toNat"
          opcodeReadlink.toNat
      , checkEq "opcodeSymlink equals 6" (6 : UInt32) opcodeSymlink
      , constCheck pairs "const.FUSE_SYMLINK" "opcodeSymlink.toNat"
          opcodeSymlink.toNat
      , checkEq "opcodeMknod equals 8" (8 : UInt32) opcodeMknod
      , constCheck pairs "const.FUSE_MKNOD" "opcodeMknod.toNat" opcodeMknod.toNat
      , checkEq "opcodeLink equals 13" (13 : UInt32) opcodeLink
      , constCheck pairs "const.FUSE_LINK" "opcodeLink.toNat" opcodeLink.toNat
      , checkEq "opcodeSetxattr equals 21" (21 : UInt32) opcodeSetxattr
      , constCheck pairs "const.FUSE_SETXATTR" "opcodeSetxattr.toNat"
          opcodeSetxattr.toNat
      , checkEq "opcodeGetxattr equals 22" (22 : UInt32) opcodeGetxattr
      , constCheck pairs "const.FUSE_GETXATTR" "opcodeGetxattr.toNat"
          opcodeGetxattr.toNat
      , checkEq "opcodeListxattr equals 23" (23 : UInt32) opcodeListxattr
      , constCheck pairs "const.FUSE_LISTXATTR" "opcodeListxattr.toNat"
          opcodeListxattr.toNat
      , checkEq "opcodeRemovexattr equals 24" (24 : UInt32) opcodeRemovexattr
      , constCheck pairs "const.FUSE_REMOVEXATTR" "opcodeRemovexattr.toNat"
          opcodeRemovexattr.toNat
      , checkEq "opcodeFsyncdir equals 30" (30 : UInt32) opcodeFsyncdir
      , constCheck pairs "const.FUSE_FSYNCDIR" "opcodeFsyncdir.toNat"
          opcodeFsyncdir.toNat
      , checkEq "opcodeFallocate equals 43" (43 : UInt32) opcodeFallocate
      , constCheck pairs "const.FUSE_FALLOCATE" "opcodeFallocate.toNat"
          opcodeFallocate.toNat
      , checkEq "opcodeReaddirplus equals 44" (44 : UInt32) opcodeReaddirplus
      , constCheck pairs "const.FUSE_READDIRPLUS" "opcodeReaddirplus.toNat"
          opcodeReaddirplus.toNat
      , checkEq "opcodeLseek equals 46" (46 : UInt32) opcodeLseek
      , constCheck pairs "const.FUSE_LSEEK" "opcodeLseek.toNat" opcodeLseek.toNat
      , checkEq "opcodeCopyFileRange equals 47" (47 : UInt32) opcodeCopyFileRange
      , constCheck pairs "const.FUSE_COPY_FILE_RANGE" "opcodeCopyFileRange.toNat"
          opcodeCopyFileRange.toNat
      , checkEq "opcodeStatx equals 52" (52 : UInt32) opcodeStatx
      , constCheck pairs "const.FUSE_STATX" "opcodeStatx.toNat" opcodeStatx.toNat
      ] }

def xw6SuccessReplyCases (label : String) (reply : Fuse.Reply)
    (payload : ByteArray) : List CheckCase :=
  let frame := encodeReply replyUnique (.ok reply)
  let headerCase : CheckCase :=
    match decodeOutHeader frame 0 with
    | .ok header =>
      checkEq s!"{label} out header"
        ({ len := UInt32.ofNat frame.size, error := 0, unique := replyUnique } :
          Fuse.OutHeader) header
    | .error err =>
      { label := s!"{label} out header", passed := false,
        detail := s!"decode error {repr err}" }
  [ replyCheck s!"{label} frame"
      (outFrame (outHeaderSize + payload.size) 0 payload) (.ok reply)
  , checkEq s!"{label} frame length equals header plus payload"
      (outHeaderSize + payload.size) frame.size
  , headerCase
  , checkEq s!"{label} payload bytes" payload.toList
      (frame.extract outHeaderSize frame.size).toList
  ]

def xw6ErrorReplyCases (label : String) (errno : Fuse.Errno) : List CheckCase :=
  let frame := encodeReply replyUnique (.error errno)
  let headerCase : CheckCase :=
    match decodeOutHeader frame 0 with
    | .ok header =>
      checkEq s!"{label} out header"
        ({ len := UInt32.ofNat outHeaderSize, error := errno.toInt32,
           unique := replyUnique } : Fuse.OutHeader) header
    | .error err =>
      { label := s!"{label} out header", passed := false,
        detail := s!"decode error {repr err}" }
  [ checkEq s!"{label} frame length" outHeaderSize frame.size
  , checkEq s!"{label} exact frame"
      (outFrame outHeaderSize errno.toInt32 (ByteArray.mk #[])).toList frame.toList
  , headerCase
  , checkEq s!"{label} payload empty" ([] : List UInt8)
      (frame.extract outHeaderSize frame.size).toList
  , checkBool s!"{label} error code negative" (errno.toInt32 < 0)
  ]

def xw6Group : CheckGroup :=
  let readdirPlusPayload :=
    (encodeDirentPlus sampleDirentPlus).append (encodeDirentPlus sampleDirentPlus2)
  let readdirPlusRecordSize :=
    direntPlusSize sampleDirentPlus.name.size + direntPlusSize sampleDirentPlus2.name.size
  let rpFrame := encodeReply replyUnique
    (.ok (.readdirplus [sampleDirentPlus, sampleDirentPlus2]))
  let rpPayload := rpFrame.extract outHeaderSize rpFrame.size
  let rpDecodeCase : CheckCase :=
    match decodeDirentPlusList rpPayload with
    | .ok entries =>
      checkEq "READDIRPLUS payload decodes record list"
        [sampleDirentPlus, sampleDirentPlus2] entries
    | .error err =>
      { label := "READDIRPLUS payload decodes record list", passed := false,
        detail := s!"decode error {repr err}" }
  let readlinkBytes : ByteArray := "readlink-target".toUTF8
  let getxattrBytes : ByteArray :=
    ByteArray.mk #[(0x01 : UInt8), (0x02 : UInt8), (0x03 : UInt8)]
  let listxattrBytes : ByteArray :=
    (("k1".toUTF8).append nulByte).append (("k2".toUTF8).append nulByte)
  let xattrSizeFrame := encodeReply replyUnique (.ok (.xattrSize sampleGetxattrOut))
  let lseekFrame := encodeReply replyUnique (.ok (.lseek sampleLseekOut))
  let statxFrame := encodeReply replyUnique (.ok (.statx sampleStatxOut))
  { name := "XW6 extended replies"
    cases :=
      [ checkEq "xattrSize reply length" (outHeaderSize + getxattrOutSize)
          xattrSizeFrame.size
      , checkEq "lseek reply length" (outHeaderSize + lseekOutSize) lseekFrame.size
      , checkEq "statx reply length" (outHeaderSize + statxOutSize) statxFrame.size
      , checkEq "statx payload length" statxOutSize
          (statxFrame.extract outHeaderSize statxFrame.size).size
      , checkEq "readdirplus reply length" (outHeaderSize + readdirPlusRecordSize)
          rpFrame.size
      , checkEq "readdirplus record size sum" 328 readdirPlusRecordSize
      , checkEq "readdirplus empty reply length" outHeaderSize
          (encodeReply replyUnique (.ok (.readdirplus []))).size
      , checkEq "entry reply length" (outHeaderSize + entryOutSize)
          (encodeReply replyUnique (.ok (.entry sampleEntryOut))).size
      , checkEq "empty reply length" outHeaderSize
          (encodeReply replyUnique (.ok Reply.empty)).size
      , checkEq "write reply length" (outHeaderSize + writeOutSize)
          (encodeReply replyUnique (.ok (.write sampleWriteOut))).size
      ] ++
      xw6SuccessReplyCases "GETXATTR size reply" (.xattrSize sampleGetxattrOut)
        (encodeGetxattrOut sampleGetxattrOut) ++
      xw6SuccessReplyCases "LSEEK reply" (.lseek sampleLseekOut)
        (encodeLseekOut sampleLseekOut) ++
      xw6SuccessReplyCases "STATX reply" (.statx sampleStatxOut)
        (encodeStatxOut sampleStatxOut) ++
      xw6SuccessReplyCases "READDIRPLUS two-record reply"
        (.readdirplus [sampleDirentPlus, sampleDirentPlus2]) readdirPlusPayload ++
      xw6SuccessReplyCases "READDIRPLUS single-record reply"
        (.readdirplus [sampleDirentPlus]) (encodeDirentPlus sampleDirentPlus) ++
      xw6SuccessReplyCases "READDIRPLUS empty reply" (.readdirplus [])
        (ByteArray.mk #[]) ++
      [ rpDecodeCase ] ++
      xw6SuccessReplyCases "READLINK data reply" (.data readlinkBytes) readlinkBytes ++
      xw6SuccessReplyCases "GETXATTR raw data reply" (.data getxattrBytes) getxattrBytes ++
      xw6SuccessReplyCases "LISTXATTR raw data reply" (.data listxattrBytes) listxattrBytes ++
      xw6SuccessReplyCases "LINK/SYMLINK/MKNOD entry reply" (.entry sampleEntryOut)
        (encodeEntryOut sampleEntryOut) ++
      xw6SuccessReplyCases "FALLOCATE/SETXATTR/REMOVEXATTR/FSYNCDIR empty reply"
        Reply.empty (ByteArray.mk #[]) ++
      xw6SuccessReplyCases "COPY_FILE_RANGE write reply" (.write sampleWriteOut)
        (encodeWriteOut sampleWriteOut) ++
      xw6ErrorReplyCases "error reply inval" .inval ++
      xw6ErrorReplyCases "error reply nosys" .nosys
      }

def xw7AllErrnos : List Fuse.Errno :=
  [ .perm, .noent, .io, .badf, .again, .nomem, .acces, .exist, .notdir, .isdir
  , .inval, .rofs, .nametoolong, .nosys, .notempty, .notsupp, .overflow, .proto
  , .busy, .xdev, .fbig, .nospc, .dquot, .nodata, .range, .loop ]

def xw7DistinctCodes (errnos : List Fuse.Errno) (seen : List Int32) : Bool :=
  match errnos with
  | [] => true
  | errno :: rest =>
    if seen.contains errno.toInt32 then
      false
    else
      xw7DistinctCodes rest (errno.toInt32 :: seen)

def xw7Group : CheckGroup :=
  let minus95 := xw7AllErrnos.filter (fun errno => errno.toInt32 == -95)
  { name := "XW7 extended errno"
    cases :=
      [ checkEq "nodata toInt32" (-61 : Int32) Errno.nodata.toInt32
      , checkEq "range toInt32" (-34 : Int32) Errno.range.toInt32
      , checkEq "loop toInt32" (-40 : Int32) Errno.loop.toInt32
      , checkEq "notsupp toInt32" (-95 : Int32) Errno.notsupp.toInt32
      , checkEq "single -95 constructor" ([Fuse.Errno.notsupp] : List Fuse.Errno) minus95
      , checkEq "errno constructor count" 26 xw7AllErrnos.length
      , checkBool "all errno codes distinct" (xw7DistinctCodes xw7AllErrnos [])
      , checkEq "perm toInt32" (-1 : Int32) Errno.perm.toInt32
      , checkEq "noent toInt32" (-2 : Int32) Errno.noent.toInt32
      , checkEq "io toInt32" (-5 : Int32) Errno.io.toInt32
      , checkEq "badf toInt32" (-9 : Int32) Errno.badf.toInt32
      , checkEq "again toInt32" (-11 : Int32) Errno.again.toInt32
      , checkEq "nomem toInt32" (-12 : Int32) Errno.nomem.toInt32
      , checkEq "acces toInt32" (-13 : Int32) Errno.acces.toInt32
      , checkEq "exist toInt32" (-17 : Int32) Errno.exist.toInt32
      , checkEq "notdir toInt32" (-20 : Int32) Errno.notdir.toInt32
      , checkEq "isdir toInt32" (-21 : Int32) Errno.isdir.toInt32
      , checkEq "inval toInt32" (-22 : Int32) Errno.inval.toInt32
      , checkEq "rofs toInt32" (-30 : Int32) Errno.rofs.toInt32
      , checkEq "nametoolong toInt32" (-36 : Int32) Errno.nametoolong.toInt32
      , checkEq "nosys toInt32" (-38 : Int32) Errno.nosys.toInt32
      , checkEq "notempty toInt32" (-39 : Int32) Errno.notempty.toInt32
      , checkEq "proto toInt32" (-71 : Int32) Errno.proto.toInt32
      , checkEq "overflow toInt32" (-75 : Int32) Errno.overflow.toInt32
      , checkEq "busy toInt32" (-16 : Int32) Errno.busy.toInt32
      , checkEq "xdev toInt32" (-18 : Int32) Errno.xdev.toInt32
      , checkEq "fbig toInt32" (-27 : Int32) Errno.fbig.toInt32
      , checkEq "nospc toInt32" (-28 : Int32) Errno.nospc.toInt32
      , checkEq "dquot toInt32" (-122 : Int32) Errno.dquot.toInt32
      ] ++
      xw6ErrorReplyCases "nodata error reply" .nodata ++
      xw6ErrorReplyCases "range error reply" .range ++
      xw6ErrorReplyCases "loop error reply" .loop ++
      xw6ErrorReplyCases "notsupp error reply" .notsupp
  }

def xw8Group (pairs : List (String × String)) : CheckGroup :=
  { name := "XW8 SETXATTR extension constant"
    cases :=
      [ checkEq "setxattrExt equals 536870912" (536870912 : UInt32) setxattrExt
      , checkEq "setxattrExt carries bit 29" (536870912 : UInt32)
          (setxattrExt &&& 536870912)
      , checkBool "setxattrExt differs from passthroughFlags2"
          (setxattrExt != passthroughFlags2)
      , checkBool "setxattrExt differs from setxattrAclKillSgid"
          (setxattrExt != setxattrAclKillSgid)
      , checkEq "setxattrExt differs from setxattrCompatInSize" false
          (setxattrCompatInSize == setxattrExt.toNat)
      , constCheck pairs "const.FUSE_SETXATTR_EXT" "setxattrExt.toNat"
          setxattrExt.toNat
      , natFixtureCheck pairs "const.FUSE_SETXATTR_EXT equals 536870912"
          "const.FUSE_SETXATTR_EXT" 536870912
      , natFixtureCheck pairs "const.FUSE_PASSTHROUGH_FLAGS2 control"
          "const.FUSE_PASSTHROUGH_FLAGS2" 32
      ] }

def xw9Value : ByteArray :=
  ByteArray.mk #[(0x11 : UInt8), (0x22 : UInt8), (0x33 : UInt8)]

def xw9CompatName : ByteArray := "user.foo".toUTF8

def xw9ExtendedName : ByteArray := "user.smoke".toUTF8

def xw9Header : Fuse.SetxattrIn :=
  { size := 3, flags := 0, setxattrFlags := 0, padding := 0 }

def xw9CompatBody : ByteArray :=
  ((encodeGetxattrIn { size := 3, padding := 0 }).append
    (xw9CompatName.append nulByte)).append xw9Value

def xw9ExtendedBody : ByteArray :=
  ((encodeSetxattrIn xw9Header).append
    (xw9ExtendedName.append nulByte)).append xw9Value

def xw9Group : CheckGroup :=
  { name := "XW9 SETXATTR negotiated layout selection"
    cases :=
      [ requestCheckFlags "decode compat SETXATTR with flags 0" opcodeSetxattr
          xw9CompatBody 0 (.setxattr xw9Header xw9CompatName xw9Value)
      , requestCheck "single-arg decodeRequest defaults compat SETXATTR"
          opcodeSetxattr xw9CompatBody (.setxattr xw9Header xw9CompatName xw9Value)
      , requestCheckFlags "decode extended SETXATTR with setxattrExt" opcodeSetxattr
          xw9ExtendedBody setxattrExt
          (.setxattr xw9Header xw9ExtendedName xw9Value)
      , requestMalformedCheckFlags "compat SETXATTR with setxattrExt is refused"
          opcodeSetxattr xw9CompatBody setxattrExt
      , requestMalformedCheckFlags "extended SETXATTR with flags 0 is refused"
          opcodeSetxattr xw9ExtendedBody 0
      , requestRoundTripCheckFlags "canonical extended SETXATTR round-trip negotiated"
          opcodeSetxattr xw9ExtendedBody setxattrExt
          (.setxattr xw9Header xw9ExtendedName xw9Value)
      , requestEncodeCheck "canonical SETXATTR encoding emits extended body"
          opcodeSetxattr xw9ExtendedBody
          (.setxattr xw9Header xw9ExtendedName xw9Value)
      ] }

def pure1IsWordChar (c : Char) : Bool :=
  let n := c.toNat
  (n ≥ 48 && n ≤ 57) || (n ≥ 65 && n ≤ 90) || (n ≥ 97 && n ≤ 122) || n == 95

def pure1StripCommentsGo (fuel : Nat) (chars : List Char) (blockDepth : Nat)
    (inLineComment : Bool) (acc : List Char) : List Char :=
  match fuel with
  | 0 => acc.reverse
  | steps + 1 =>
    match chars with
    | [] => acc.reverse
    | c :: rest =>
      if inLineComment then
        if c == '\n' then pure1StripCommentsGo steps rest blockDepth false ('\n' :: acc)
        else pure1StripCommentsGo steps rest blockDepth true (' ' :: acc)
      else if blockDepth > 0 then
        match rest with
        | next :: tail =>
          if c == '/' && next == '-' then
            pure1StripCommentsGo steps tail (blockDepth + 1) false (' ' :: ' ' :: acc)
          else if c == '-' && next == '/' then
            pure1StripCommentsGo steps tail (blockDepth - 1) false (' ' :: ' ' :: acc)
          else if c == '\n' then
            pure1StripCommentsGo steps rest blockDepth false ('\n' :: acc)
          else
            pure1StripCommentsGo steps rest blockDepth false (' ' :: acc)
        | [] =>
          (if c == '\n' then '\n' :: acc else ' ' :: acc).reverse
      else
        match rest with
        | next :: tail =>
          if c == '/' && next == '-' then
            pure1StripCommentsGo steps tail 1 false (' ' :: ' ' :: acc)
          else if c == '-' && next == '-' then
            pure1StripCommentsGo steps tail 0 true (' ' :: ' ' :: acc)
          else
            pure1StripCommentsGo steps rest 0 false (c :: acc)
        | [] => (c :: acc).reverse

def pure1StripComments (source : String) : String :=
  let chars := source.toList
  String.ofList (pure1StripCommentsGo chars.length chars 0 false [])

def pure1WordRuns (text : String) : List String :=
  let rec go (chars : List Char) (current : List Char) (acc : List String) : List String :=
    match chars with
    | [] =>
      if current.isEmpty then acc.reverse
      else (String.ofList current.reverse) :: acc.reverse
    | c :: rest =>
      if pure1IsWordChar c then
        go rest (c :: current) acc
      else if current.isEmpty then
        go rest [] acc
      else
        go rest [] ((String.ofList current.reverse) :: acc)
  go text.toList [] []

def pure1HasSubstr (text sub : String) : Bool :=
  (text.splitOn sub).length > 1

def pure1Trim (s : String) : String :=
  String.Slice.copy (String.trimAscii s)

def pure1DropPrefix (s pre : String) : String :=
  String.ofList (s.toList.drop pre.toList.length)

def pure1FirstWhitespaceToken (s : String) : String :=
  match (s.splitOn " ").filter (fun w => !w.isEmpty) with
  | w :: _ => w
  | [] => ""

def pure1IsFuseModule (moduleName : String) : Bool :=
  match moduleName.splitOn "." with
  | "Fuse" :: _ => true
  | _ => false

def pure1ForbiddenWordTokens : List String :=
  ["LeanIn", "Std", "IO", "System", "mount", "unmount", "backend", "FFI", "extern"]

def pure1ViolationReasons (source : String) : List String :=
  let code := pure1StripComments source
  let importViolations :=
    (code.splitOn "\n").filterMap fun line =>
      let trimmed := pure1Trim line
      if trimmed.startsWith "import " then
        let rest := pure1Trim (pure1DropPrefix trimmed "import ")
        let moduleName := pure1FirstWhitespaceToken rest
        if pure1IsFuseModule moduleName then none
        else some s!"import {moduleName}"
      else none
  let runs := pure1WordRuns code
  let tokenViolations :=
    pure1ForbiddenWordTokens.filterMap fun token =>
      if runs.contains token then some s!"token {token}" else none
  let attributeViolations :=
    if pure1HasSubstr code "@[extern" then ["attribute @[extern"] else []
  importViolations ++ tokenViolations ++ attributeViolations

def pure1SourceCase (path source : String) : CheckCase :=
  let reasons := pure1ViolationReasons source
  { label := s!"pure source {path}"
    passed := reasons.isEmpty
    detail :=
      if reasons.isEmpty then ""
      else s!"violations in {path}: {repr reasons}" }

def pure1DetectorControlCases : List CheckCase :=
  let positiveSource := "import LeanIn\nimport Std\nIO.println \"x\"\n"
  let positiveReasons := pure1ViolationReasons positiveSource
  let attributeSource := "@[extern \"c\"]\ndef mount := 1\ndef System := 2\n"
  let attributeReasons := pure1ViolationReasons attributeSource
  let pureImportSource := "import Fuse.Wire\n"
  let pureImportReasons := pure1ViolationReasons pureImportSource
  let commentOnlySource :=
    "/- import LeanIn\n   Std /- nested IO mount -/ backend -/\n" ++
    "import Fuse.Wire\n" ++
    "-- LeanIn Std IO System mount unmount backend FFI extern\n"
  let commentOnlyReasons := pure1ViolationReasons commentOnlySource
  let names (reasons : List String) (expected : String) : Bool :=
    reasons.any (fun reason => pure1HasSubstr reason expected)
  [ checkBool "detector flags forbidden import LeanIn"
      (positiveReasons.contains "import LeanIn")
  , checkBool "detector flags forbidden import Std"
      (positiveReasons.contains "import Std")
  , checkBool "detector flags forbidden token LeanIn"
      (positiveReasons.contains "token LeanIn")
  , checkBool "detector flags forbidden token Std"
      (positiveReasons.contains "token Std")
  , checkBool "detector flags forbidden token IO"
      (positiveReasons.contains "token IO")
  , checkBool "detector flags forbidden attribute and tokens"
      (names attributeReasons "attribute @[extern" &&
        names attributeReasons "token mount" &&
        names attributeReasons "token System")
  , checkEq "pure Fuse import yields no violations"
      ([] : List String) pureImportReasons
  , checkEq "comment-only forbidden tokens yield no violations"
      ([] : List String) commentOnlyReasons
  ]

def pure1ExpectedModules : List String :=
  ["Fuse.lean", "Fuse/Wire.lean", "Fuse/Op.lean", "Fuse/Session.lean",
   "Fuse/Projection.lean", "Fuse/Provider.lean", "Fuse/Mem.lean"]

def pure1SortStrings (xs : List String) : List String :=
  let rec insert (s : String) : List String → List String
    | [] => [s]
    | x :: rest =>
      match String.compare s x with
      | .gt => x :: insert s rest
      | _ => s :: x :: rest
  xs.foldl (fun acc s => insert s acc) []

def pure1LoadSources : IO (List (String × String)) := do
  let rootSource ← IO.FS.readFile "Fuse.lean"
  let dirEntries ← System.FilePath.readDir "Fuse"
  let leanNames := pure1SortStrings
    ((dirEntries.toList.map (fun entry => entry.fileName)).filter
      (fun name => name.endsWith ".lean"))
  let mut sources : List (String × String) := [("Fuse.lean", rootSource)]
  for name in leanNames do
    let path := "Fuse/" ++ name
    let source ← IO.FS.readFile path
    sources := sources ++ [(path, source)]
  pure sources

def pure1Group : IO CheckGroup := do
  let groupName := "PURE1 pure library audit"
  try
    let sources ← pure1LoadSources
    let paths := sources.map (fun entry => entry.1)
    let missing := pure1ExpectedModules.filter (fun moduleName => !paths.contains moduleName)
    let coverageCase : CheckCase :=
      { label := "expected library modules scanned"
        passed := !sources.isEmpty && missing.isEmpty
        detail :=
          if sources.isEmpty then "no library source files were read"
          else if missing.isEmpty then ""
          else s!"missing expected modules: {repr missing}" }
    let sourceCases := sources.map (fun entry => pure1SourceCase entry.1 entry.2)
    pure
      { name := groupName
        cases := pure1DetectorControlCases ++ [coverageCase] ++ sourceCases }
  catch error =>
    pure
      { name := groupName
        cases :=
          [ { label := "load library sources"
              passed := false
              detail := s!"failed to read Fuse.lean or Fuse/*.lean: {error.toString}" } ] }

def main : IO Unit := do
  let pairs ← runAbiFixture
  let pure1 ← pure1Group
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
    , s1WireLayoutsGroup pairs
    , s1WireConstantsGroup
    , s1TruncatedGroup
    , s1AbiBindingsGroup pairs
    , s1AbiConstantBindingsGroup pairs
    , s1AbiComparisonGroup pairs
    , s2OpCodecsGroup
    , s2MalformedGroup
    , s2ErrnoGroup
    , s2WriteIntentGroup
    , s2OutOfScopeGroup
    , s2AbiOpcodeComparisonsGroup pairs
    , xw1Group pairs
    , xw2Group pairs
    , xw3Group
    , xw4Group pairs
    , xw5Group pairs
    , xw6Group
    , xw7Group
    , xw8Group pairs
    , xw9Group
    , pure1
    ]
  let ok ← runGroups groups
  if !ok then IO.Process.exit 1

end FuseCheck

def main : IO Unit := FuseCheck.main
