import Fuse.Wire

/-!
# `Fuse.Op`

Typed FUSE operations and replies over the raw wire codecs of `Fuse.Wire`. The module defines the
closed negative-errno set for the read-only protocol subset, the opcode table from
`<linux/fuse.h>`, the typed request and reply payloads, a total checked request decoder, a
canonical request encoder, and the reply encoder that fills the out-header length, error, and
request unique.

The module is pure: it imports only `Fuse.Wire`, performs no `IO`, reads no clock, and touches no
device.
-/

namespace Fuse

/-- Linux errno values for the read-only protocol subset. -/
inductive Errno where
  | perm
  | noent
  | io
  | badf
  | again
  | nomem
  | acces
  | exist
  | notdir
  | isdir
  | inval
  | rofs
  | nametoolong
  | nosys
  | notempty
  | notsupp
  | overflow
  | proto
  deriving Repr, BEq, Inhabited

/-- The negative Linux errno code. -/
def Errno.toInt32 : Errno → Int32
  | .perm => -1
  | .noent => -2
  | .io => -5
  | .badf => -9
  | .again => -11
  | .nomem => -12
  | .acces => -13
  | .exist => -17
  | .notdir => -20
  | .isdir => -21
  | .inval => -22
  | .rofs => -30
  | .nametoolong => -36
  | .nosys => -38
  | .notempty => -39
  | .proto => -71
  | .overflow => -75
  | .notsupp => -95

/-- Opcodes from `<linux/fuse.h>` for the read-only protocol subset. -/
def opcodeLookup : UInt32 := 1
def opcodeForget : UInt32 := 2
def opcodeGetattr : UInt32 := 3
def opcodeOpen : UInt32 := 14
def opcodeRead : UInt32 := 15
def opcodeStatfs : UInt32 := 17
def opcodeRelease : UInt32 := 18
def opcodeInit : UInt32 := 26
def opcodeOpendir : UInt32 := 27
def opcodeReaddir : UInt32 := 28
def opcodeReleasedir : UInt32 := 29
def opcodeAccess : UInt32 := 34
def opcodeInterrupt : UInt32 := 36
def opcodeDestroy : UInt32 := 38
def opcodeBatchForget : UInt32 := 42

/-- The decoded body of a request, keyed by the header opcode. An opcode outside the read-only
subset is `unknown` and its body is not interpreted. -/
inductive RequestBody where
  | init (root : InitIn)
  | lookup (name : ByteArray)
  | getattr (getattr : GetattrIn)
  | open (open' : OpenIn)
  | access (access : AccessIn)
  | read (read : ReadIn)
  | release (release : ReleaseIn)
  | opendir (opendir : OpenIn)
  | readdir (readdir : ReadIn)
  | releasedir (releasedir : ReleaseIn)
  | forget (forget : ForgetIn)
  | batchForget (batch : BatchForgetIn) (items : List ForgetOne)
  | statfs
  | interrupt (interrupt : InterruptIn)
  | destroy
  | unknown (opcode : UInt32)
  deriving BEq, Inhabited

private def reprBytes (b : ByteArray) : String :=
  "[" ++ String.intercalate ", " (b.toList.map (fun x => toString x.toNat)) ++ "]"

instance : Repr RequestBody where
  reprPrec body _ :=
    match body with
    | .init root => "RequestBody.init " ++ repr root
    | .lookup name => "RequestBody.lookup " ++ reprBytes name
    | .getattr getattr => "RequestBody.getattr " ++ repr getattr
    | .open open' => "RequestBody.open " ++ repr open'
    | .access access => "RequestBody.access " ++ repr access
    | .read read => "RequestBody.read " ++ repr read
    | .release release => "RequestBody.release " ++ repr release
    | .opendir opendir => "RequestBody.opendir " ++ repr opendir
    | .readdir readdir => "RequestBody.readdir " ++ repr readdir
    | .releasedir releasedir => "RequestBody.releasedir " ++ repr releasedir
    | .forget forget => "RequestBody.forget " ++ repr forget
    | .batchForget batch items =>
      "RequestBody.batchForget " ++ repr batch ++ " " ++ repr items
    | .statfs => "RequestBody.statfs"
    | .interrupt interrupt => "RequestBody.interrupt " ++ repr interrupt
    | .destroy => "RequestBody.destroy"
    | .unknown opcode => "RequestBody.unknown " ++ repr opcode

/-- A decoded kernel request: its input header and typed body. -/
structure Request where
  header : InHeader
  body : RequestBody
  deriving Repr, BEq, Inhabited

/-- The payload of a successful reply. -/
inductive Reply where
  | init (init : InitOut)
  | entry (entry : EntryOut)
  | attr (attr : AttrOut)
  | open (open' : OpenOut)
  | data (data : ByteArray)
  | directory (entries : List Dirent)
  | statfs (statfs : StatfsOut)
  | empty
  deriving BEq, Inhabited

instance : Repr Reply where
  reprPrec reply _ :=
    match reply with
    | .init out => "Reply.init " ++ repr out
    | .entry out => "Reply.entry " ++ repr out
    | .attr out => "Reply.attr " ++ repr out
    | .open out => "Reply.open " ++ repr out
    | .data bytes => "Reply.data " ++ reprBytes bytes
    | .directory entries => "Reply.directory " ++ repr entries
    | .statfs out => "Reply.statfs " ++ repr out
    | .empty => "Reply.empty"

private def emptyBytes : ByteArray := ByteArray.mk #[]

private def checkBodySize (bytes : ByteArray) (expected : Nat) : Except DecodeError Unit :=
  let actual := bytes.size - inHeaderSize
  if actual < expected then
    .error (.truncated (inHeaderSize + expected) bytes.size)
  else if actual > expected then
    .error (.malformed s!"body size {actual} does not match expected {expected}")
  else
    .ok ()

private def checkInitBodySize (bytes : ByteArray) : Except DecodeError Unit :=
  let actual := bytes.size - inHeaderSize
  if actual < initInMinSize then
    .error (.truncated (inHeaderSize + initInMinSize) bytes.size)
  else if actual > initInSize then
    .error (.malformed s!"init body size {actual} exceeds {initInSize}")
  else
    .ok ()

private def findNul (index : Nat) : List UInt8 → Option Nat
  | [] => none
  | x :: xs => if x == 0 then some index else findNul (index + 1) xs

private def decodeLookupName (bytes : ByteArray) : Except DecodeError ByteArray :=
  let body := bytes.extract inHeaderSize bytes.size
  match findNul 0 body.toList with
  | none => .error (.malformed "lookup name is missing its terminating NUL")
  | some index =>
    if index == 0 then
      .error (.malformed "lookup name is empty")
    else if index + 1 != body.size then
      .error (.malformed "lookup name has bytes after its terminating NUL")
    else
      .ok (body.extract 0 index)

private def decodeForgetOnes (bytes : ByteArray) (start count : Nat) :
    Except DecodeError (List ForgetOne) :=
  let rec go (remaining : Nat) (off : Nat) (acc : List ForgetOne) :
      Except DecodeError (List ForgetOne) :=
    match remaining with
    | 0 => .ok acc.reverse
    | r + 1 =>
      match decodeForgetOne bytes off with
      | .error e => .error e
      | .ok item => go r (off + 16) (item :: acc)
  go count start []

private def decodeBody (bytes : ByteArray) (opcode : UInt32) :
    Except DecodeError RequestBody :=
  match opcode with
  | 1 => do
    let name ← decodeLookupName bytes
    pure (.lookup name)
  | 2 => do
    let _ ← checkBodySize bytes forgetInSize
    let forget ← decodeForgetIn bytes inHeaderSize
    pure (.forget forget)
  | 3 => do
    let _ ← checkBodySize bytes getattrInSize
    let getattr ← decodeGetattrIn bytes inHeaderSize
    pure (.getattr getattr)
  | 14 => do
    let _ ← checkBodySize bytes openInSize
    let open' ← decodeOpenIn bytes inHeaderSize
    pure (.open open')
  | 15 => do
    let _ ← checkBodySize bytes readInSize
    let read ← decodeReadIn bytes inHeaderSize
    pure (.read read)
  | 17 => do
    let _ ← checkBodySize bytes 0
    pure .statfs
  | 18 => do
    let _ ← checkBodySize bytes releaseInSize
    let release ← decodeReleaseIn bytes inHeaderSize
    pure (.release release)
  | 26 => do
    let _ ← checkInitBodySize bytes
    let root ← decodeInitIn bytes inHeaderSize
    pure (.init root)
  | 27 => do
    let _ ← checkBodySize bytes openInSize
    let opendir ← decodeOpenIn bytes inHeaderSize
    pure (.opendir opendir)
  | 28 => do
    let _ ← checkBodySize bytes readInSize
    let readdir ← decodeReadIn bytes inHeaderSize
    pure (.readdir readdir)
  | 29 => do
    let _ ← checkBodySize bytes releaseInSize
    let releasedir ← decodeReleaseIn bytes inHeaderSize
    pure (.releasedir releasedir)
  | 34 => do
    let _ ← checkBodySize bytes accessInSize
    let access ← decodeAccessIn bytes inHeaderSize
    pure (.access access)
  | 36 => do
    let _ ← checkBodySize bytes interruptInSize
    let interrupt ← decodeInterruptIn bytes inHeaderSize
    pure (.interrupt interrupt)
  | 38 => do
    let _ ← checkBodySize bytes 0
    pure .destroy
  | 42 =>
    let actual := bytes.size - inHeaderSize
    if actual < batchForgetInSize then
      .error (.truncated (inHeaderSize + batchForgetInSize) bytes.size)
    else
      match decodeBatchForgetIn bytes inHeaderSize with
      | .error e => .error e
      | .ok batch =>
        let count := batch.count.toNat
        let needed := inHeaderSize + batchForgetInSize + count * 16
        if bytes.size < needed then
          .error (.truncated needed bytes.size)
        else if bytes.size > needed then
          .error (.malformed s!"batch_forget count {count} does not match body size {actual}")
        else
          match decodeForgetOnes bytes (inHeaderSize + batchForgetInSize) count with
          | .error e => .error e
          | .ok items => .ok (.batchForget batch items)
  | opcode => pure (.unknown opcode)

/-- Decode one kernel request from its raw bytes. The header must declare exactly the buffer size,
and each fixed-size opcode requires exactly its body length. Unknown opcodes decode after a valid
header to `.unknown opcode` so the session can answer `ENOSYS`. -/
def decodeRequest (bytes : ByteArray) : Except DecodeError Request :=
  match decodeInHeader bytes with
  | .error e => .error e
  | .ok header =>
    if header.len.toNat != bytes.size then
      .error (.malformed s!"header len {header.len} does not match buffer size {bytes.size}")
    else
      match decodeBody bytes header.opcode with
      | .error e => .error e
      | .ok body => .ok { header, body }

/-- Encode a request canonically: the header length is `40 + body size` and the opcode is derived
from the body. An `unknown` body keeps its opcode and encodes no body. -/
def encodeRequest (request : Request) : ByteArray :=
  let (opcode, body) :=
    match request.body with
    | .init root => (opcodeInit, encodeInitIn root)
    | .lookup name =>
      (opcodeLookup, name.append (ByteArray.mk #[(0 : UInt8)]))
    | .getattr getattr => (opcodeGetattr, encodeGetattrIn getattr)
    | .open open' => (opcodeOpen, encodeOpenIn open')
    | .access access => (opcodeAccess, encodeAccessIn access)
    | .read read => (opcodeRead, encodeReadIn read)
    | .release release => (opcodeRelease, encodeReleaseIn release)
    | .opendir opendir => (opcodeOpendir, encodeOpenIn opendir)
    | .readdir readdir => (opcodeReaddir, encodeReadIn readdir)
    | .releasedir releasedir => (opcodeReleasedir, encodeReleaseIn releasedir)
    | .forget forget => (opcodeForget, encodeForgetIn forget)
    | .batchForget batch items =>
      let header := encodeBatchForgetIn
        { batch with count := UInt32.ofNat items.length }
      let entries := items.foldl
        (fun (acc : ByteArray) item => acc.append (encodeForgetOne item)) emptyBytes
      (opcodeBatchForget, header.append entries)
    | .statfs => (opcodeStatfs, emptyBytes)
    | .interrupt interrupt => (opcodeInterrupt, encodeInterruptIn interrupt)
    | .destroy => (opcodeDestroy, emptyBytes)
    | .unknown opcode => (opcode, emptyBytes)
  let header := encodeInHeader
    { request.header with len := UInt32.ofNat (inHeaderSize + body.size), opcode := opcode }
  header.append body

private def encodeReplyPayload : Reply → ByteArray
  | .init out => encodeInitOut out
  | .entry out => encodeEntryOut out
  | .attr out => encodeAttrOut out
  | .open out => encodeOpenOut out
  | .data bytes => bytes
  | .directory entries =>
    entries.foldl (fun (acc : ByteArray) entry => acc.append (encodeDirent entry)) emptyBytes
  | .statfs out => encodeStatfsOut out
  | .empty => emptyBytes

/-- Encode a reply for the requesting `unique`. A successful reply carries its payload with
`error = 0` and `len = 16 + payload size`; an error reply carries the negative errno code and an
empty payload with `len = 16`. -/
def encodeReply (unique : UInt64) (result : Except Errno Reply) : ByteArray :=
  match result with
  | .ok reply =>
    let payload := encodeReplyPayload reply
    let header := encodeOutHeader
      { len := UInt32.ofNat (outHeaderSize + payload.size), error := 0, unique := unique }
    header.append payload
  | .error errno =>
    encodeOutHeader
      { len := UInt32.ofNat outHeaderSize, error := errno.toInt32, unique := unique }

/-- A kernel cache-invalidation request: either an entry invalidation naming a parent inode and a
single name, or an inode invalidation naming an inode and a byte range. -/
inductive Invalidation where
  | entry (parent : UInt64) (name : ByteArray)
  | inode (ino : UInt64) (off : Int64) (len : Int64)
  deriving BEq, Inhabited

instance : Repr Invalidation where
  reprPrec invalidation _ :=
    match invalidation with
    | .entry parent name =>
      "Invalidation.entry " ++ repr parent ++ " " ++ reprBytes name
    | .inode ino off len =>
      "Invalidation.inode " ++ repr ino ++ " " ++ repr off ++ " " ++ repr len

/-- A typed refusal for an invalidation request that cannot be encoded. -/
inductive InvalidationError where
  | zeroParent
  | emptyName
  | nameTooLong (size : Nat)
  | nameContainsNul
  | nameContainsSlash
  | zeroIno
  | negativeOffset (off : Int64)
  | negativeLength (len : Int64)
  deriving Repr, BEq, Inhabited

/-- An invalidation that has passed `validateInvalidation`; encoding accepts only this form. -/
structure ValidatedInvalidation where
  invalidation : Invalidation
  deriving Repr, BEq, Inhabited

/-- Validate an invalidation request. Entry invalidations require a nonzero parent and a non-empty
name of at most 255 bytes containing no NUL or `/` byte; inode invalidations require a nonzero inode
and non-negative offset and length (`len = 0` is the kernel's range through end of file). -/
def validateInvalidation (invalidation : Invalidation) :
    Except InvalidationError ValidatedInvalidation :=
  match invalidation with
  | .entry parent name =>
    if parent == 0 then
      .error .zeroParent
    else if name.size == 0 then
      .error .emptyName
    else if name.size > 255 then
      .error (.nameTooLong name.size)
    else if name.toList.any (fun b => b == 0) then
      .error .nameContainsNul
    else if name.toList.any (fun b => b == 47) then
      .error .nameContainsSlash
    else
      .ok { invalidation }
  | .inode ino off len =>
    if ino == 0 then
      .error .zeroIno
    else if off < 0 then
      .error (.negativeOffset off)
    else if len < 0 then
      .error (.negativeLength len)
    else
      .ok { invalidation }

private def notificationCode (invalidation : Invalidation) : UInt32 :=
  match invalidation with
  | .inode _ _ _ => notifyInvalInode
  | .entry _ _ => notifyInvalEntry

private def notificationPayload (invalidation : Invalidation) : ByteArray :=
  match invalidation with
  | .inode ino off len =>
    encodeInvalInodeOut { ino, off, len }
  | .entry parent name =>
    let header := encodeInvalEntryOut
      { parent, namelen := UInt32.ofNat name.size, flags := 0 }
    header.append (name.append (ByteArray.mk #[(0 : UInt8)]))

/-- Encode a validated invalidation as one unique-0 notification frame: the out-header carries
`len = 16 + payload size`, the positive notification code in `error`, and `unique = 0`. An entry
notification payload is the `fuse_notify_inval_entry_out` struct, the raw name bytes, and one
trailing NUL terminator (`16 + namelen + 1` bytes), matching the kernel ABI. -/
def encodeValidatedNotification (validated : ValidatedInvalidation) : ByteArray :=
  let invalidation := validated.invalidation
  let payload := notificationPayload invalidation
  let header := encodeOutHeader
    { len := UInt32.ofNat (outHeaderSize + payload.size)
      error := Int32.ofUInt32 (notificationCode invalidation)
      unique := 0 }
  header.append payload

/-- Validate then encode an invalidation request. Invalid requests produce no bytes and return the
typed `InvalidationError` from `validateInvalidation`. -/
def encodeNotification (invalidation : Invalidation) :
    Except InvalidationError ByteArray :=
  match validateInvalidation invalidation with
  | .error err => .error err
  | .ok validated => .ok (encodeValidatedNotification validated)

private def decodeInodeNotification (bytes : ByteArray) : Except DecodeError Invalidation :=
  let payloadSize := bytes.size - outHeaderSize
  if payloadSize < invalInodeOutSize then
    .error (.truncated (outHeaderSize + invalInodeOutSize) bytes.size)
  else if payloadSize > invalInodeOutSize then
    .error (.malformed s!"inval_inode payload size {payloadSize} exceeds {invalInodeOutSize}")
  else
    match decodeInvalInodeOut bytes outHeaderSize with
    | .error err => .error err
    | .ok payload => .ok (.inode payload.ino payload.off payload.len)

private def decodeEntryNotification (bytes : ByteArray) : Except DecodeError Invalidation :=
  match decodeInvalEntryOut bytes outHeaderSize with
  | .error err => .error err
  | .ok payload =>
    let nameLen := payload.namelen.toNat
    let nameStart := outHeaderSize + invalEntryOutSize
    let expected := nameStart + nameLen + 1
    if bytes.size < expected then
      .error (.truncated expected bytes.size)
    else if bytes.size > expected then
      .error (.malformed
        s!"inval_entry namelen {nameLen} does not match payload size {bytes.size - outHeaderSize - invalEntryOutSize} (expected {invalEntryOutSize + nameLen + 1} with NUL terminator)")
    else
      let name := bytes.extract nameStart (nameStart + nameLen)
      let terminator := bytes.extract (nameStart + nameLen) expected
      if terminator != ByteArray.mk #[(0 : UInt8)] then
        .error (.malformed "inval_entry name is not NUL-terminated")
      else
        .ok (.entry payload.parent name)

/-- Decode one notification frame. The out-header must declare exactly the buffer length, carry
`unique = 0`, and name a known notification code; the payload must fill the remainder exactly,
with an entry's `namelen` bytes followed by one required trailing NUL terminator after the fixed
struct, and the decoded invalidation name excludes that terminator. -/
def decodeNotification (bytes : ByteArray) : Except DecodeError Invalidation :=
  match decodeOutHeader bytes 0 with
  | .error err => .error err
  | .ok header =>
    if header.len.toNat != bytes.size then
      .error (.malformed
        s!"notification len {header.len} does not match buffer size {bytes.size}")
    else if header.unique != 0 then
      .error (.malformed s!"notification unique {header.unique} is not 0")
    else if header.error == Int32.ofUInt32 notifyInvalInode then
      decodeInodeNotification bytes
    else if header.error == Int32.ofUInt32 notifyInvalEntry then
      decodeEntryNotification bytes
    else
      .error (.malformed s!"unknown notify code {header.error}")

end Fuse
