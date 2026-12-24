/-!
# `Fuse.Wire`

Pure, FFI-free Linux FUSE kernel wire codecs for the read-only and core write protocol subsets.
Every structure is encoded little-endian at the fixed offsets defined by `<linux/fuse.h>`; every
decoder checks
the input length before reading a field and returns a typed `DecodeError` on a short buffer.

The module imports no `LeanIn` and no `Std.Async`, performs no `IO`, and touches no device. The
kernel ABI is verified independently by the C fixture under `tests/abi`.
-/

namespace Fuse

/-- A wire decode refusal. `truncated` names the absolute end offset needed and the buffer's total
size available; a decoder returns it before reading any byte past the buffer. `malformed` names a
structurally invalid message whose framing or field contents are not the shape the protocol
requires. -/
inductive DecodeError where
  | truncated (needed available : Nat)
  | malformed (reason : String)
  deriving Repr, BEq, Inhabited

/-- Protocol constants from `<linux/fuse.h>`. -/
def kernelVersion : UInt32 := 7
def kernelMinorVersion : UInt32 := 45
def rootId : UInt64 := 1
def minReadBuffer : Nat := 8192

/-- Notification codes from `<linux/fuse.h>`, carried as the positive `error` word of an
out-header with `unique = 0`. -/
def notifyInvalInode : UInt32 := 2
def notifyInvalEntry : UInt32 := 3

/-- `FUSE_PASSTHROUGH` as carried in the `flags2` word of `fuse_init_out`. The kernel header
defines `FUSE_PASSTHROUGH = 1ULL << 37` and comments that bits 32..63 of the 64-bit init flags
are shifted down 32 bits into the 32-bit `flags2` field, placing it at bit `37 - 32 = 5`. -/
def passthroughFlags2 : UInt32 := 32

/-- Fixed wire sizes. -/
def inHeaderSize : Nat := 40
def outHeaderSize : Nat := 16
def attrSize : Nat := 88
def entryOutSize : Nat := 128
def attrOutSize : Nat := 104
def openInSize : Nat := 8
def openOutSize : Nat := 16
def accessInSize : Nat := 8
def readInSize : Nat := 40
def releaseInSize : Nat := 24
def forgetInSize : Nat := 8
def batchForgetInSize : Nat := 8
def interruptInSize : Nat := 8
def getattrInSize : Nat := 16
def initInMinSize : Nat := 16
def initInSize : Nat := 64
def initOutSize : Nat := 64
def kstatfsSize : Nat := 80
def statfsOutSize : Nat := 80
def direntHeaderSize : Nat := 24
def invalInodeOutSize : Nat := 24
def invalEntryOutSize : Nat := 16
def writeInSize : Nat := 40
def writeOutSize : Nat := 8
def setattrInSize : Nat := 88
def createInSize : Nat := 16
def mkdirInSize : Nat := 8
def renameInSize : Nat := 8
def rename2InSize : Nat := 16
def flushInSize : Nat := 24
def fsyncInSize : Nat := 16

/-- Open flags from `<fcntl.h>` as carried in `fuse_open_in.flags` and `fuse_create_in.flags`. -/
def oRDONLY : UInt32 := 0
def oWRONLY : UInt32 := 1
def oRDWR : UInt32 := 2
def oCREAT : UInt32 := 0x40
def oEXCL : UInt32 := 0x80
def oTRUNC : UInt32 := 0x200
def oAPPEND : UInt32 := 0x400
def oDIRECT : UInt32 := 0x4000
def oDIRECTORY : UInt32 := 0x10000
def oNOFOLLOW : UInt32 := 0x20000
def oCLOEXEC : UInt32 := 0x80000

/-- `FOPEN_*` flags from `<linux/fuse.h>` as returned in `fuse_open_out.open_flags`. -/
def fopenDirectIo : UInt32 := 0x1
def fopenKeepCache : UInt32 := 0x2
def fopenNonseekable : UInt32 := 0x4
def fopenCacheDir : UInt32 := 0x8
def fopenStream : UInt32 := 0x10
def fopenNoflush : UInt32 := 0x20
def fopenParallelDirectWrites : UInt32 := 0x40
def fopenPassthrough : UInt32 := 0x80

/-- `FATTR_*` valid bits from `<linux/fuse.h>` as carried in `fuse_setattr_in.valid`. -/
def fattrMode : UInt32 := 1
def fattrUid : UInt32 := 2
def fattrGid : UInt32 := 4
def fattrSize : UInt32 := 8
def fattrAtime : UInt32 := 16
def fattrMtime : UInt32 := 32
def fattrFh : UInt32 := 64
def fattrAtimeNow : UInt32 := 128
def fattrMtimeNow : UInt32 := 256
def fattrLockowner : UInt32 := 512
def fattrCtime : UInt32 := 1024
def fattrKillSuidgid : UInt32 := 2048

/-- `RENAME_*` flags from `<linux/fs.h>` as carried in `fuse_rename2_in.flags`. -/
def renameNoreplace : UInt32 := 1
def renameExchange : UInt32 := 2
def renameWhiteout : UInt32 := 4

private def align8 (n : Nat) : Nat := ((n + 7) / 8) * 8

/-- Size of one aligned `fuse_dirent` record for a name of `nameLen` bytes. -/
def direntSize (nameLen : Nat) : Nat := align8 (direntHeaderSize + nameLen)

private def getU8 (b : ByteArray) (off : Nat) : Except DecodeError UInt8 :=
  if h : off < b.size then .ok (b.get off h) else .error (.truncated (off + 1) b.size)

private def getU16 (b : ByteArray) (off : Nat) : Except DecodeError UInt16 := do
  let b0 ← getU8 b off
  let b1 ← getU8 b (off + 1)
  pure (UInt16.ofNat (b0.toNat + b1.toNat * 256))

private def getU32 (b : ByteArray) (off : Nat) : Except DecodeError UInt32 := do
  let b0 ← getU8 b off
  let b1 ← getU8 b (off + 1)
  let b2 ← getU8 b (off + 2)
  let b3 ← getU8 b (off + 3)
  pure (UInt32.ofNat
    (b0.toNat + b1.toNat * 256 + b2.toNat * 65536 + b3.toNat * 16777216))

private def getU64 (b : ByteArray) (off : Nat) : Except DecodeError UInt64 := do
  let lo ← getU32 b off
  let hi ← getU32 b (off + 4)
  pure (UInt64.ofNat (lo.toNat + hi.toNat * 4294967296))

private def requireSize (b : ByteArray) (off need : Nat) : Except DecodeError Unit :=
  if off + need ≤ b.size then .ok () else .error (.truncated (off + need) b.size)

private def emptyBytes (n : Nat) : ByteArray :=
  ByteArray.mk (Array.replicate n (0 : UInt8))

private def putU8 (b : ByteArray) (off : Nat) (v : UInt8) : ByteArray :=
  b.set! off v

private def byteAt (v : Nat) (shift : Nat) : UInt8 :=
  UInt8.ofNat ((v / (2 ^ shift)) % 256)

private def putU16 (b : ByteArray) (off : Nat) (v : UInt16) : ByteArray :=
  let b := putU8 b off (byteAt v.toNat 0)
  putU8 b (off + 1) (byteAt v.toNat 8)

private def putU32 (b : ByteArray) (off : Nat) (v : UInt32) : ByteArray :=
  let b := putU8 b off (byteAt v.toNat 0)
  let b := putU8 b (off + 1) (byteAt v.toNat 8)
  let b := putU8 b (off + 2) (byteAt v.toNat 16)
  putU8 b (off + 3) (byteAt v.toNat 24)

private def putU64 (b : ByteArray) (off : Nat) (v : UInt64) : ByteArray :=
  let b := putU32 b off (UInt32.ofNat (v.toNat % 4294967296))
  putU32 b (off + 4) (UInt32.ofNat (v.toNat / 4294967296))

/-- `struct fuse_in_header`. -/
structure InHeader where
  len : UInt32
  opcode : UInt32
  unique : UInt64
  nodeid : UInt64
  uid : UInt32
  gid : UInt32
  pid : UInt32
  totalExtlen : UInt16
  padding : UInt16
  deriving Repr, BEq, Inhabited

def encodeInHeader (h : InHeader) : ByteArray :=
  let b := emptyBytes inHeaderSize
  let b := putU32 b 0 h.len
  let b := putU32 b 4 h.opcode
  let b := putU64 b 8 h.unique
  let b := putU64 b 16 h.nodeid
  let b := putU32 b 24 h.uid
  let b := putU32 b 28 h.gid
  let b := putU32 b 32 h.pid
  let b := putU16 b 36 h.totalExtlen
  putU16 b 38 h.padding

def decodeInHeader (b : ByteArray) (off : Nat := 0) : Except DecodeError InHeader := do
  requireSize b off inHeaderSize
  let len ← getU32 b off
  let opcode ← getU32 b (off + 4)
  let unique ← getU64 b (off + 8)
  let nodeid ← getU64 b (off + 16)
  let uid ← getU32 b (off + 24)
  let gid ← getU32 b (off + 28)
  let pid ← getU32 b (off + 32)
  let totalExtlen ← getU16 b (off + 36)
  let padding ← getU16 b (off + 38)
  pure { len, opcode, unique, nodeid, uid, gid, pid, totalExtlen, padding }

/-- `struct fuse_out_header`. -/
structure OutHeader where
  len : UInt32
  error : Int32
  unique : UInt64
  deriving Repr, BEq, Inhabited

def encodeOutHeader (h : OutHeader) : ByteArray :=
  let b := emptyBytes outHeaderSize
  let b := putU32 b 0 h.len
  let b := putU32 b 4 h.error.toUInt32
  putU64 b 8 h.unique

def decodeOutHeader (b : ByteArray) (off : Nat := 0) : Except DecodeError OutHeader := do
  requireSize b off outHeaderSize
  let len ← getU32 b off
  let error ← getU32 b (off + 4)
  let unique ← getU64 b (off + 8)
  pure { len, error := Int32.ofUInt32 error, unique }

/-- `struct fuse_attr`. -/
structure Attr where
  ino : UInt64
  size : UInt64
  blocks : UInt64
  atime : UInt64
  mtime : UInt64
  ctime : UInt64
  atimensec : UInt32
  mtimensec : UInt32
  ctimensec : UInt32
  mode : UInt32
  nlink : UInt32
  uid : UInt32
  gid : UInt32
  rdev : UInt32
  blksize : UInt32
  flags : UInt32
  deriving Repr, BEq, Inhabited

def encodeAttr (a : Attr) : ByteArray :=
  let b := emptyBytes attrSize
  let b := putU64 b 0 a.ino
  let b := putU64 b 8 a.size
  let b := putU64 b 16 a.blocks
  let b := putU64 b 24 a.atime
  let b := putU64 b 32 a.mtime
  let b := putU64 b 40 a.ctime
  let b := putU32 b 48 a.atimensec
  let b := putU32 b 52 a.mtimensec
  let b := putU32 b 56 a.ctimensec
  let b := putU32 b 60 a.mode
  let b := putU32 b 64 a.nlink
  let b := putU32 b 68 a.uid
  let b := putU32 b 72 a.gid
  let b := putU32 b 76 a.rdev
  let b := putU32 b 80 a.blksize
  putU32 b 84 a.flags

def decodeAttr (b : ByteArray) (off : Nat := 0) : Except DecodeError Attr := do
  requireSize b off attrSize
  let ino ← getU64 b off
  let size ← getU64 b (off + 8)
  let blocks ← getU64 b (off + 16)
  let atime ← getU64 b (off + 24)
  let mtime ← getU64 b (off + 32)
  let ctime ← getU64 b (off + 40)
  let atimensec ← getU32 b (off + 48)
  let mtimensec ← getU32 b (off + 52)
  let ctimensec ← getU32 b (off + 56)
  let mode ← getU32 b (off + 60)
  let nlink ← getU32 b (off + 64)
  let uid ← getU32 b (off + 68)
  let gid ← getU32 b (off + 72)
  let rdev ← getU32 b (off + 76)
  let blksize ← getU32 b (off + 80)
  let flags ← getU32 b (off + 84)
  pure { ino, size, blocks, atime, mtime, ctime, atimensec, mtimensec, ctimensec,
         mode, nlink, uid, gid, rdev, blksize, flags }

/-- `struct fuse_entry_out`. -/
structure EntryOut where
  nodeid : UInt64
  generation : UInt64
  entryValid : UInt64
  attrValid : UInt64
  entryValidNsec : UInt32
  attrValidNsec : UInt32
  attr : Attr
  deriving Repr, BEq, Inhabited

def encodeEntryOut (e : EntryOut) : ByteArray :=
  let p := emptyBytes 40
  let p := putU64 p 0 e.nodeid
  let p := putU64 p 8 e.generation
  let p := putU64 p 16 e.entryValid
  let p := putU64 p 24 e.attrValid
  let p := putU32 p 32 e.entryValidNsec
  let p := putU32 p 36 e.attrValidNsec
  p.append (encodeAttr e.attr)

def decodeEntryOut (b : ByteArray) (off : Nat := 0) :
    Except DecodeError EntryOut := do
  requireSize b off entryOutSize
  let nodeid ← getU64 b off
  let generation ← getU64 b (off + 8)
  let entryValid ← getU64 b (off + 16)
  let attrValid ← getU64 b (off + 24)
  let entryValidNsec ← getU32 b (off + 32)
  let attrValidNsec ← getU32 b (off + 36)
  let attr ← decodeAttr b (off + 40)
  pure { nodeid, generation, entryValid, attrValid, entryValidNsec, attrValidNsec, attr }

/-- `struct fuse_attr_out`. -/
structure AttrOut where
  attrValid : UInt64
  attrValidNsec : UInt32
  dummy : UInt32
  attr : Attr
  deriving Repr, BEq, Inhabited

def encodeAttrOut (a : AttrOut) : ByteArray :=
  let p := emptyBytes 16
  let p := putU64 p 0 a.attrValid
  let p := putU32 p 8 a.attrValidNsec
  let p := putU32 p 12 a.dummy
  p.append (encodeAttr a.attr)

def decodeAttrOut (b : ByteArray) (off : Nat := 0) :
    Except DecodeError AttrOut := do
  requireSize b off attrOutSize
  let attrValid ← getU64 b off
  let attrValidNsec ← getU32 b (off + 8)
  let dummy ← getU32 b (off + 12)
  let attr ← decodeAttr b (off + 16)
  pure { attrValid, attrValidNsec, dummy, attr }

/-- `struct fuse_open_in`. -/
structure OpenIn where
  flags : UInt32
  openFlags : UInt32
  deriving Repr, BEq, Inhabited

def encodeOpenIn (o : OpenIn) : ByteArray :=
  let b := emptyBytes openInSize
  let b := putU32 b 0 o.flags
  putU32 b 4 o.openFlags

def decodeOpenIn (b : ByteArray) (off : Nat := 0) : Except DecodeError OpenIn := do
  requireSize b off openInSize
  let flags ← getU32 b off
  let openFlags ← getU32 b (off + 4)
  pure { flags, openFlags }

/-- `struct fuse_open_out`. -/
structure OpenOut where
  fh : UInt64
  openFlags : UInt32
  backingId : Int32
  deriving Repr, BEq, Inhabited

def encodeOpenOut (o : OpenOut) : ByteArray :=
  let b := emptyBytes openOutSize
  let b := putU64 b 0 o.fh
  let b := putU32 b 8 o.openFlags
  putU32 b 12 o.backingId.toUInt32

def decodeOpenOut (b : ByteArray) (off : Nat := 0) : Except DecodeError OpenOut := do
  requireSize b off openOutSize
  let fh ← getU64 b off
  let openFlags ← getU32 b (off + 8)
  let backingId ← getU32 b (off + 12)
  pure { fh, openFlags, backingId := Int32.ofUInt32 backingId }

/-- `struct fuse_access_in`: the access mode mask and padding word. -/
structure AccessIn where
  mask : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def encodeAccessIn (a : AccessIn) : ByteArray :=
  let b := emptyBytes accessInSize
  let b := putU32 b 0 a.mask
  putU32 b 4 a.padding

def decodeAccessIn (b : ByteArray) (off : Nat := 0) : Except DecodeError AccessIn := do
  requireSize b off accessInSize
  let mask ← getU32 b off
  let padding ← getU32 b (off + 4)
  pure { mask, padding }

/-- `struct fuse_read_in`. -/
structure ReadIn where
  fh : UInt64
  offset : UInt64
  size : UInt32
  readFlags : UInt32
  lockOwner : UInt64
  flags : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def decodeReadIn (b : ByteArray) (off : Nat := 0) : Except DecodeError ReadIn := do
  requireSize b off readInSize
  let fh ← getU64 b off
  let offset ← getU64 b (off + 8)
  let size ← getU32 b (off + 16)
  let readFlags ← getU32 b (off + 20)
  let lockOwner ← getU64 b (off + 24)
  let flags ← getU32 b (off + 32)
  let padding ← getU32 b (off + 36)
  pure { fh, offset, size, readFlags, lockOwner, flags, padding }

def encodeReadIn (r : ReadIn) : ByteArray :=
  let b := emptyBytes readInSize
  let b := putU64 b 0 r.fh
  let b := putU64 b 8 r.offset
  let b := putU32 b 16 r.size
  let b := putU32 b 20 r.readFlags
  let b := putU64 b 24 r.lockOwner
  let b := putU32 b 32 r.flags
  putU32 b 36 r.padding

/-- `struct fuse_release_in`. -/
structure ReleaseIn where
  fh : UInt64
  flags : UInt32
  releaseFlags : UInt32
  lockOwner : UInt64
  deriving Repr, BEq, Inhabited

def decodeReleaseIn (b : ByteArray) (off : Nat := 0) : Except DecodeError ReleaseIn := do
  requireSize b off releaseInSize
  let fh ← getU64 b off
  let flags ← getU32 b (off + 8)
  let releaseFlags ← getU32 b (off + 12)
  let lockOwner ← getU64 b (off + 16)
  pure { fh, flags, releaseFlags, lockOwner }

def encodeReleaseIn (r : ReleaseIn) : ByteArray :=
  let b := emptyBytes releaseInSize
  let b := putU64 b 0 r.fh
  let b := putU32 b 8 r.flags
  let b := putU32 b 12 r.releaseFlags
  putU64 b 16 r.lockOwner

/-- `struct fuse_forget_in`. -/
structure ForgetIn where
  nlookup : UInt64
  deriving Repr, BEq, Inhabited

def decodeForgetIn (b : ByteArray) (off : Nat := 0) : Except DecodeError ForgetIn := do
  requireSize b off forgetInSize
  let nlookup ← getU64 b off
  pure { nlookup }

def encodeForgetIn (f : ForgetIn) : ByteArray :=
  putU64 (emptyBytes forgetInSize) 0 f.nlookup

/-- `struct fuse_batch_forget_in`. -/
structure BatchForgetIn where
  count : UInt32
  dummy : UInt32
  deriving Repr, BEq, Inhabited

def decodeBatchForgetIn (b : ByteArray) (off : Nat := 0) :
    Except DecodeError BatchForgetIn := do
  requireSize b off batchForgetInSize
  let count ← getU32 b off
  let dummy ← getU32 b (off + 4)
  pure { count, dummy }

def encodeBatchForgetIn (f : BatchForgetIn) : ByteArray :=
  let b := emptyBytes batchForgetInSize
  let b := putU32 b 0 f.count
  putU32 b 4 f.dummy

/-- `struct fuse_forget_one`. -/
structure ForgetOne where
  nodeid : UInt64
  nlookup : UInt64
  deriving Repr, BEq, Inhabited

def decodeForgetOne (b : ByteArray) (off : Nat := 0) :
    Except DecodeError ForgetOne := do
  requireSize b off 16
  let nodeid ← getU64 b off
  let nlookup ← getU64 b (off + 8)
  pure { nodeid, nlookup }

def encodeForgetOne (f : ForgetOne) : ByteArray :=
  let b := emptyBytes 16
  let b := putU64 b 0 f.nodeid
  putU64 b 8 f.nlookup

/-- `struct fuse_interrupt_in`. -/
structure InterruptIn where
  unique : UInt64
  deriving Repr, BEq, Inhabited

def decodeInterruptIn (b : ByteArray) (off : Nat := 0) :
    Except DecodeError InterruptIn := do
  requireSize b off interruptInSize
  let unique ← getU64 b off
  pure { unique }

def encodeInterruptIn (i : InterruptIn) : ByteArray :=
  putU64 (emptyBytes interruptInSize) 0 i.unique

/-- `struct fuse_getattr_in`. -/
structure GetattrIn where
  getattrFlags : UInt32
  dummy : UInt32
  fh : UInt64
  deriving Repr, BEq, Inhabited

def decodeGetattrIn (b : ByteArray) (off : Nat := 0) :
    Except DecodeError GetattrIn := do
  requireSize b off getattrInSize
  let getattrFlags ← getU32 b off
  let dummy ← getU32 b (off + 4)
  let fh ← getU64 b (off + 8)
  pure { getattrFlags, dummy, fh }

def encodeGetattrIn (g : GetattrIn) : ByteArray :=
  let b := emptyBytes getattrInSize
  let b := putU32 b 0 g.getattrFlags
  let b := putU32 b 4 g.dummy
  putU64 b 8 g.fh

/-- `struct fuse_init_in`. Older peers may send only the first 16 bytes; `flags2` is then zero. -/
structure InitIn where
  major : UInt32
  minor : UInt32
  maxReadahead : UInt32
  flags : UInt32
  flags2 : UInt32
  deriving Repr, BEq, Inhabited

def decodeInitIn (b : ByteArray) (off : Nat := 0) : Except DecodeError InitIn := do
  requireSize b off initInMinSize
  let major ← getU32 b off
  let minor ← getU32 b (off + 4)
  let maxReadahead ← getU32 b (off + 8)
  let flags ← getU32 b (off + 12)
  let flags2 ← if off + 20 ≤ b.size then getU32 b (off + 16) else pure 0
  pure { major, minor, maxReadahead, flags, flags2 }

def encodeInitIn (i : InitIn) : ByteArray :=
  let b := emptyBytes initInSize
  let b := putU32 b 0 i.major
  let b := putU32 b 4 i.minor
  let b := putU32 b 8 i.maxReadahead
  let b := putU32 b 12 i.flags
  putU32 b 16 i.flags2

/-- `struct fuse_init_out`. Unused tail words are encoded as zero. -/
structure InitOut where
  major : UInt32
  minor : UInt32
  maxReadahead : UInt32
  flags : UInt32
  maxBackground : UInt16
  congestionThreshold : UInt16
  maxWrite : UInt32
  timeGran : UInt32
  maxPages : UInt16
  mapAlignment : UInt16
  flags2 : UInt32
  maxStackDepth : UInt32
  requestTimeout : UInt16
  deriving Repr, BEq, Inhabited

def encodeInitOut (o : InitOut) : ByteArray :=
  let b := emptyBytes initOutSize
  let b := putU32 b 0 o.major
  let b := putU32 b 4 o.minor
  let b := putU32 b 8 o.maxReadahead
  let b := putU32 b 12 o.flags
  let b := putU16 b 16 o.maxBackground
  let b := putU16 b 18 o.congestionThreshold
  let b := putU32 b 20 o.maxWrite
  let b := putU32 b 24 o.timeGran
  let b := putU16 b 28 o.maxPages
  let b := putU16 b 30 o.mapAlignment
  let b := putU32 b 32 o.flags2
  let b := putU32 b 36 o.maxStackDepth
  putU16 b 40 o.requestTimeout

def decodeInitOut (b : ByteArray) (off : Nat := 0) : Except DecodeError InitOut := do
  requireSize b off initOutSize
  let major ← getU32 b off
  let minor ← getU32 b (off + 4)
  let maxReadahead ← getU32 b (off + 8)
  let flags ← getU32 b (off + 12)
  let maxBackground ← getU16 b (off + 16)
  let congestionThreshold ← getU16 b (off + 18)
  let maxWrite ← getU32 b (off + 20)
  let timeGran ← getU32 b (off + 24)
  let maxPages ← getU16 b (off + 28)
  let mapAlignment ← getU16 b (off + 30)
  let flags2 ← getU32 b (off + 32)
  let maxStackDepth ← getU32 b (off + 36)
  let requestTimeout ← getU16 b (off + 40)
  pure { major, minor, maxReadahead, flags, maxBackground, congestionThreshold,
         maxWrite, timeGran, maxPages, mapAlignment, flags2, maxStackDepth,
         requestTimeout }

/-- `struct fuse_kstatfs`. The `spare[6]` tail is encoded as zero and ignored on decode. -/
structure KStatfs where
  blocks : UInt64
  bfree : UInt64
  bavail : UInt64
  files : UInt64
  ffree : UInt64
  bsize : UInt32
  namelen : UInt32
  frsize : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def encodeKStatfs (k : KStatfs) : ByteArray :=
  let b := emptyBytes kstatfsSize
  let b := putU64 b 0 k.blocks
  let b := putU64 b 8 k.bfree
  let b := putU64 b 16 k.bavail
  let b := putU64 b 24 k.files
  let b := putU64 b 32 k.ffree
  let b := putU32 b 40 k.bsize
  let b := putU32 b 44 k.namelen
  let b := putU32 b 48 k.frsize
  putU32 b 52 k.padding

def decodeKStatfs (b : ByteArray) (off : Nat := 0) : Except DecodeError KStatfs := do
  requireSize b off kstatfsSize
  let blocks ← getU64 b off
  let bfree ← getU64 b (off + 8)
  let bavail ← getU64 b (off + 16)
  let files ← getU64 b (off + 24)
  let ffree ← getU64 b (off + 32)
  let bsize ← getU32 b (off + 40)
  let namelen ← getU32 b (off + 44)
  let frsize ← getU32 b (off + 48)
  let padding ← getU32 b (off + 52)
  pure { blocks, bfree, bavail, files, ffree, bsize, namelen, frsize, padding }

/-- `struct fuse_statfs_out`. -/
structure StatfsOut where
  st : KStatfs
  deriving Repr, BEq, Inhabited

def encodeStatfsOut (s : StatfsOut) : ByteArray := encodeKStatfs s.st

def decodeStatfsOut (b : ByteArray) (off : Nat := 0) :
    Except DecodeError StatfsOut := do
  requireSize b off statfsOutSize
  let st ← decodeKStatfs b off
  pure { st }

/-- One `struct fuse_dirent` plus its name. The wire `namelen` is `name.size`. -/
structure Dirent where
  ino : UInt64
  off : UInt64
  direntType : UInt32
  name : ByteArray
  deriving BEq, Inhabited

private def reprBytes (b : ByteArray) : String :=
  s!"[{String.intercalate ", " (b.toList.map (fun x => toString x.toNat))}]"

instance : Repr Dirent where
  reprPrec d _ :=
    "{" ++ " ino := " ++ repr d.ino ++ ", off := " ++ repr d.off ++
      ", direntType := " ++ repr d.direntType ++ ", name := " ++ reprBytes d.name ++ " }"

def encodeDirent (d : Dirent) : ByteArray :=
  let padded := direntSize d.name.size
  let header := emptyBytes direntHeaderSize
  let header := putU64 header 0 d.ino
  let header := putU64 header 8 d.off
  let header := putU32 header 16 (UInt32.ofNat d.name.size)
  let header := putU32 header 20 d.direntType
  let paddingLen := padded - direntHeaderSize - d.name.size
  header.append d.name |>.append (emptyBytes paddingLen)

def decodeDirent (b : ByteArray) (off : Nat := 0) :
    Except DecodeError (Dirent × Nat) := do
  requireSize b off direntHeaderSize
  let ino ← getU64 b off
  let doff ← getU64 b (off + 8)
  let namelen32 ← getU32 b (off + 16)
  let direntType ← getU32 b (off + 20)
  let namelen := namelen32.toNat
  let consumed := direntSize namelen
  requireSize b off consumed
  let name := b.extract (off + direntHeaderSize) (off + direntHeaderSize + namelen)
  pure ({ ino, off := doff, direntType, name }, consumed)


/-- `struct fuse_notify_inval_inode_out`: an inode invalidation range. `off` and `len` are signed
64-bit values; `len = 0` denotes the range from `off` through the end of the file. -/
structure InvalInodeOut where
  ino : UInt64
  off : Int64
  len : Int64
  deriving Repr, BEq, Inhabited

def encodeInvalInodeOut (i : InvalInodeOut) : ByteArray :=
  let b := emptyBytes invalInodeOutSize
  let b := putU64 b 0 i.ino
  let b := putU64 b 8 i.off.toUInt64
  putU64 b 16 i.len.toUInt64

def decodeInvalInodeOut (b : ByteArray) (off : Nat := 0) :
    Except DecodeError InvalInodeOut := do
  requireSize b off invalInodeOutSize
  let ino ← getU64 b off
  let rangeOff ← getU64 b (off + 8)
  let rangeLen ← getU64 b (off + 16)
  pure { ino, off := Int64.ofUInt64 rangeOff, len := Int64.ofUInt64 rangeLen }

/-- `struct fuse_notify_inval_entry_out`: a parent inode, the name length in bytes, and flags
(encoded as zero for the notification frames this module builds). -/
structure InvalEntryOut where
  parent : UInt64
  namelen : UInt32
  flags : UInt32
  deriving Repr, BEq, Inhabited

def encodeInvalEntryOut (e : InvalEntryOut) : ByteArray :=
  let b := emptyBytes invalEntryOutSize
  let b := putU64 b 0 e.parent
  let b := putU32 b 8 e.namelen
  putU32 b 12 e.flags

def decodeInvalEntryOut (b : ByteArray) (off : Nat := 0) :
    Except DecodeError InvalEntryOut := do
  requireSize b off invalEntryOutSize
  let parent ← getU64 b off
  let namelen ← getU32 b (off + 8)
  let flags ← getU32 b (off + 12)
  pure { parent, namelen, flags }
/-- `struct fuse_write_in`: the WRITE request header followed by `size` data bytes. -/
structure WriteIn where
  fh : UInt64
  offset : UInt64
  size : UInt32
  writeFlags : UInt32
  lockOwner : UInt64
  flags : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def decodeWriteIn (b : ByteArray) (off : Nat := 0) : Except DecodeError WriteIn := do
  requireSize b off writeInSize
  let fh ← getU64 b off
  let offset ← getU64 b (off + 8)
  let size ← getU32 b (off + 16)
  let writeFlags ← getU32 b (off + 20)
  let lockOwner ← getU64 b (off + 24)
  let flags ← getU32 b (off + 32)
  let padding ← getU32 b (off + 36)
  pure { fh, offset, size, writeFlags, lockOwner, flags, padding }

def encodeWriteIn (w : WriteIn) : ByteArray :=
  let b := emptyBytes writeInSize
  let b := putU64 b 0 w.fh
  let b := putU64 b 8 w.offset
  let b := putU32 b 16 w.size
  let b := putU32 b 20 w.writeFlags
  let b := putU64 b 24 w.lockOwner
  let b := putU32 b 32 w.flags
  putU32 b 36 w.padding

/-- `struct fuse_write_out`: the WRITE reply payload. -/
structure WriteOut where
  size : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def decodeWriteOut (b : ByteArray) (off : Nat := 0) : Except DecodeError WriteOut := do
  requireSize b off writeOutSize
  let size ← getU32 b off
  let padding ← getU32 b (off + 4)
  pure { size, padding }

def encodeWriteOut (w : WriteOut) : ByteArray :=
  let b := emptyBytes writeOutSize
  let b := putU32 b 0 w.size
  putU32 b 4 w.padding

/-- `struct fuse_setattr_in`. -/
structure SetattrIn where
  valid : UInt32
  padding : UInt32
  fh : UInt64
  size : UInt64
  lockOwner : UInt64
  atime : UInt64
  mtime : UInt64
  ctime : UInt64
  atimensec : UInt32
  mtimensec : UInt32
  ctimensec : UInt32
  mode : UInt32
  unused4 : UInt32
  uid : UInt32
  gid : UInt32
  unused5 : UInt32
  deriving Repr, BEq, Inhabited

def decodeSetattrIn (b : ByteArray) (off : Nat := 0) : Except DecodeError SetattrIn := do
  requireSize b off setattrInSize
  let valid ← getU32 b off
  let padding ← getU32 b (off + 4)
  let fh ← getU64 b (off + 8)
  let size ← getU64 b (off + 16)
  let lockOwner ← getU64 b (off + 24)
  let atime ← getU64 b (off + 32)
  let mtime ← getU64 b (off + 40)
  let ctime ← getU64 b (off + 48)
  let atimensec ← getU32 b (off + 56)
  let mtimensec ← getU32 b (off + 60)
  let ctimensec ← getU32 b (off + 64)
  let mode ← getU32 b (off + 68)
  let unused4 ← getU32 b (off + 72)
  let uid ← getU32 b (off + 76)
  let gid ← getU32 b (off + 80)
  let unused5 ← getU32 b (off + 84)
  pure { valid, padding, fh, size, lockOwner, atime, mtime, ctime,
         atimensec, mtimensec, ctimensec, mode, unused4, uid, gid, unused5 }

def encodeSetattrIn (s : SetattrIn) : ByteArray :=
  let b := emptyBytes setattrInSize
  let b := putU32 b 0 s.valid
  let b := putU32 b 4 s.padding
  let b := putU64 b 8 s.fh
  let b := putU64 b 16 s.size
  let b := putU64 b 24 s.lockOwner
  let b := putU64 b 32 s.atime
  let b := putU64 b 40 s.mtime
  let b := putU64 b 48 s.ctime
  let b := putU32 b 56 s.atimensec
  let b := putU32 b 60 s.mtimensec
  let b := putU32 b 64 s.ctimensec
  let b := putU32 b 68 s.mode
  let b := putU32 b 72 s.unused4
  let b := putU32 b 76 s.uid
  let b := putU32 b 80 s.gid
  putU32 b 84 s.unused5

/-- `struct fuse_create_in`: field order is `flags, mode, umask, open_flags`. -/
structure CreateIn where
  flags : UInt32
  mode : UInt32
  umask : UInt32
  openFlags : UInt32
  deriving Repr, BEq, Inhabited

def decodeCreateIn (b : ByteArray) (off : Nat := 0) : Except DecodeError CreateIn := do
  requireSize b off createInSize
  let flags ← getU32 b off
  let mode ← getU32 b (off + 4)
  let umask ← getU32 b (off + 8)
  let openFlags ← getU32 b (off + 12)
  pure { flags, mode, umask, openFlags }

def encodeCreateIn (c : CreateIn) : ByteArray :=
  let b := emptyBytes createInSize
  let b := putU32 b 0 c.flags
  let b := putU32 b 4 c.mode
  let b := putU32 b 8 c.umask
  putU32 b 12 c.openFlags

/-- `struct fuse_mkdir_in`. -/
structure MkdirIn where
  mode : UInt32
  umask : UInt32
  deriving Repr, BEq, Inhabited

def decodeMkdirIn (b : ByteArray) (off : Nat := 0) : Except DecodeError MkdirIn := do
  requireSize b off mkdirInSize
  let mode ← getU32 b off
  let umask ← getU32 b (off + 4)
  pure { mode, umask }

def encodeMkdirIn (m : MkdirIn) : ByteArray :=
  let b := emptyBytes mkdirInSize
  let b := putU32 b 0 m.mode
  putU32 b 4 m.umask

/-- `struct fuse_rename_in`. -/
structure RenameIn where
  newdir : UInt64
  deriving Repr, BEq, Inhabited

def decodeRenameIn (b : ByteArray) (off : Nat := 0) : Except DecodeError RenameIn := do
  requireSize b off renameInSize
  let newdir ← getU64 b off
  pure { newdir }

def encodeRenameIn (r : RenameIn) : ByteArray :=
  putU64 (emptyBytes renameInSize) 0 r.newdir

/-- `struct fuse_rename2_in`. -/
structure Rename2In where
  newdir : UInt64
  flags : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def decodeRename2In (b : ByteArray) (off : Nat := 0) : Except DecodeError Rename2In := do
  requireSize b off rename2InSize
  let newdir ← getU64 b off
  let flags ← getU32 b (off + 8)
  let padding ← getU32 b (off + 12)
  pure { newdir, flags, padding }

def encodeRename2In (r : Rename2In) : ByteArray :=
  let b := emptyBytes rename2InSize
  let b := putU64 b 0 r.newdir
  let b := putU32 b 8 r.flags
  putU32 b 12 r.padding

/-- `struct fuse_flush_in`: field order is `fh, unused, padding, lock_owner`. -/
structure FlushIn where
  fh : UInt64
  unused : UInt32
  padding : UInt32
  lockOwner : UInt64
  deriving Repr, BEq, Inhabited

def decodeFlushIn (b : ByteArray) (off : Nat := 0) : Except DecodeError FlushIn := do
  requireSize b off flushInSize
  let fh ← getU64 b off
  let unused ← getU32 b (off + 8)
  let padding ← getU32 b (off + 12)
  let lockOwner ← getU64 b (off + 16)
  pure { fh, unused, padding, lockOwner }

def encodeFlushIn (f : FlushIn) : ByteArray :=
  let b := emptyBytes flushInSize
  let b := putU64 b 0 f.fh
  let b := putU32 b 8 f.unused
  let b := putU32 b 12 f.padding
  putU64 b 16 f.lockOwner

/-- `struct fuse_fsync_in`. -/
structure FsyncIn where
  fh : UInt64
  fsyncFlags : UInt32
  padding : UInt32
  deriving Repr, BEq, Inhabited

def decodeFsyncIn (b : ByteArray) (off : Nat := 0) : Except DecodeError FsyncIn := do
  requireSize b off fsyncInSize
  let fh ← getU64 b off
  let fsyncFlags ← getU32 b (off + 8)
  let padding ← getU32 b (off + 12)
  pure { fh, fsyncFlags, padding }

def encodeFsyncIn (f : FsyncIn) : ByteArray :=
  let b := emptyBytes fsyncInSize
  let b := putU64 b 0 f.fh
  let b := putU32 b 8 f.fsyncFlags
  putU32 b 12 f.padding

end Fuse
