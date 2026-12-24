import Fuse.Wire

/-!
# `Fuse.Op`

Typed FUSE operations and replies over the raw wire codecs of `Fuse.Wire`. The module defines the
closed negative-errno set for the supported protocol surface, the opcode table from
`<linux/fuse.h>`, the typed request and reply payloads, a total checked request decoder, a
canonical request encoder, the reply encoder that fills the out-header length, error, and request
unique, and the write-intent classification of open flags.

The module is pure: it imports only `Fuse.Wire`, performs no `IO`, reads no clock, and touches no
device.
-/

namespace Fuse

/-- Linux errno values for the supported protocol surface. -/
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
  | busy
  | xdev
  | fbig
  | nospc
  | dquot
  | nodata
  | range
  | loop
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
  | .busy => -16
  | .xdev => -18
  | .fbig => -27
  | .nospc => -28
  | .dquot => -122
  | .nodata => -61
  | .range => -34
  | .loop => -40

/-- Opcodes from `<linux/fuse.h>` for the supported protocol surface. -/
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
def opcodeSetattr : UInt32 := 4
def opcodeMkdir : UInt32 := 9
def opcodeUnlink : UInt32 := 10
def opcodeRmdir : UInt32 := 11
def opcodeRename : UInt32 := 12
def opcodeWrite : UInt32 := 16
def opcodeFsync : UInt32 := 20
def opcodeFlush : UInt32 := 25
def opcodeCreate : UInt32 := 35
def opcodeRename2 : UInt32 := 45
def opcodeReadlink : UInt32 := 5
def opcodeSymlink : UInt32 := 6
def opcodeMknod : UInt32 := 8
def opcodeLink : UInt32 := 13
def opcodeSetxattr : UInt32 := 21
def opcodeGetxattr : UInt32 := 22
def opcodeListxattr : UInt32 := 23
def opcodeRemovexattr : UInt32 := 24
def opcodeFsyncdir : UInt32 := 30
def opcodeFallocate : UInt32 := 43
def opcodeReaddirplus : UInt32 := 44
def opcodeLseek : UInt32 := 46
def opcodeCopyFileRange : UInt32 := 47
def opcodeStatx : UInt32 := 52

/-- The decoded body of a request, keyed by the header opcode. An opcode outside the supported
surface is `unknown` and its body is not interpreted. -/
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
  | setattr (setattr : SetattrIn)
  | write (write : WriteIn) (data : ByteArray)
  | create (create : CreateIn) (name : ByteArray)
  | mkdir (mkdir : MkdirIn) (name : ByteArray)
  | unlink (name : ByteArray)
  | rmdir (name : ByteArray)
  | rename (rename : RenameIn) (oldname newname : ByteArray)
  | rename2 (rename2 : Rename2In) (oldname newname : ByteArray)
  | flush (flush : FlushIn)
  | fsync (fsync : FsyncIn)
  | readlink
  | symlink (name target : ByteArray)
  | link (linkIn : LinkIn) (name : ByteArray)
  | mknod (mknod : MknodIn) (name : ByteArray)
  | setxattr (setxattr : SetxattrIn) (name value : ByteArray)
  | getxattr (getxattr : GetxattrIn) (name : ByteArray)
  | listxattr (getxattr : GetxattrIn)
  | removexattr (name : ByteArray)
  | fsyncdir (fsync : FsyncIn)
  | fallocate (fallocate : FallocateIn)
  | readdirplus (read : ReadIn)
  | lseek (lseek : LseekIn)
  | copyFileRange (copyFileRange : CopyFileRangeIn)
  | statx (statx : StatxIn)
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
    | .setattr setattr => "RequestBody.setattr " ++ repr setattr
    | .write write data => "RequestBody.write " ++ repr write ++ " " ++ reprBytes data
    | .create create name => "RequestBody.create " ++ repr create ++ " " ++ reprBytes name
    | .mkdir mkdir name => "RequestBody.mkdir " ++ repr mkdir ++ " " ++ reprBytes name
    | .unlink name => "RequestBody.unlink " ++ reprBytes name
    | .rmdir name => "RequestBody.rmdir " ++ reprBytes name
    | .rename rename oldname newname =>
      "RequestBody.rename " ++ repr rename ++ " " ++ reprBytes oldname ++ " " ++
        reprBytes newname
    | .rename2 rename2 oldname newname =>
      "RequestBody.rename2 " ++ repr rename2 ++ " " ++ reprBytes oldname ++ " " ++
        reprBytes newname
    | .flush flush => "RequestBody.flush " ++ repr flush
    | .fsync fsync => "RequestBody.fsync " ++ repr fsync
    | .readlink => "RequestBody.readlink"
    | .symlink name target =>
      "RequestBody.symlink " ++ reprBytes name ++ " " ++ reprBytes target
    | .link linkIn name =>
      "RequestBody.link " ++ repr linkIn ++ " " ++ reprBytes name
    | .mknod mknod name =>
      "RequestBody.mknod " ++ repr mknod ++ " " ++ reprBytes name
    | .setxattr setxattr name value =>
      "RequestBody.setxattr " ++ repr setxattr ++ " " ++ reprBytes name ++ " " ++
        reprBytes value
    | .getxattr getxattr name =>
      "RequestBody.getxattr " ++ repr getxattr ++ " " ++ reprBytes name
    | .listxattr getxattr => "RequestBody.listxattr " ++ repr getxattr
    | .removexattr name => "RequestBody.removexattr " ++ reprBytes name
    | .fsyncdir fsync => "RequestBody.fsyncdir " ++ repr fsync
    | .fallocate fallocate => "RequestBody.fallocate " ++ repr fallocate
    | .readdirplus read => "RequestBody.readdirplus " ++ repr read
    | .lseek lseek => "RequestBody.lseek " ++ repr lseek
    | .copyFileRange copyFileRange => "RequestBody.copyFileRange " ++ repr copyFileRange
    | .statx statx => "RequestBody.statx " ++ repr statx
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
  | write (write : WriteOut)
  | create (entry : EntryOut) (open' : OpenOut)
  | xattrSize (out : GetxattrOut)
  | lseek (out : LseekOut)
  | readdirplus (entries : List DirentPlus)
  | statx (out : StatxOut)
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
    | .write out => "Reply.write " ++ repr out
    | .create entry open' => "Reply.create " ++ repr entry ++ " " ++ repr open'
    | .xattrSize out => "Reply.xattrSize " ++ repr out
    | .lseek out => "Reply.lseek " ++ repr out
    | .readdirplus entries => "Reply.readdirplus " ++ repr entries
    | .statx out => "Reply.statx " ++ repr out
    | .empty => "Reply.empty"

private def emptyBytes : ByteArray := ByteArray.mk #[]

private def nulTerminate (name : ByteArray) : ByteArray :=
  name.append (ByteArray.mk #[(0 : UInt8)])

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

private def decodeNameAt (bytes : ByteArray) (start : Nat) (what : String) :
    Except DecodeError (ByteArray × Nat) :=
  let body := bytes.extract start bytes.size
  match findNul 0 body.toList with
  | none => .error (.malformed s!"{what} name is missing its terminating NUL")
  | some index =>
    if index == 0 then
      .error (.malformed s!"{what} name is empty")
    else
      .ok (body.extract 0 index, start + index + 1)

private def decodeNameToEnd (bytes : ByteArray) (start : Nat) (what : String) :
    Except DecodeError ByteArray := do
  let (name, next) ← decodeNameAt bytes start what
  if next != bytes.size then
    .error (.malformed s!"{what} name has bytes after its terminating NUL")
  else
    .ok name

private def decodeRenameNames (bytes : ByteArray) (start : Nat) :
    Except DecodeError (ByteArray × ByteArray) := do
  let (oldname, next) ← decodeNameAt bytes start "rename old"
  let (newname, next) ← decodeNameAt bytes next "rename new"
  if next != bytes.size then
    .error (.malformed "rename names have bytes after the final terminating NUL")
  else
    .ok (oldname, newname)

private def decodeSymlinkNames (bytes : ByteArray) (start : Nat) :
    Except DecodeError (ByteArray × ByteArray) := do
  let (name, next) ← decodeNameAt bytes start "symlink"
  let (target, next) ← decodeNameAt bytes next "symlink target"
  if next != bytes.size then
    .error (.malformed
      "symlink name and target have bytes after the final terminating NUL")
  else
    .ok (name, target)

private def decodeLookupName (bytes : ByteArray) : Except DecodeError ByteArray :=
  decodeNameToEnd bytes inHeaderSize "lookup"

private def checkBodyPrefix (bytes : ByteArray) (fixedSize : Nat) : Except DecodeError Unit :=
  let actual := bytes.size - inHeaderSize
  if actual < fixedSize then
    .error (.truncated (inHeaderSize + fixedSize) bytes.size)
  else
    .ok ()

private def decodeSetxattrTail (bytes : ByteArray) (fixedSize : Nat)
    (header : SetxattrIn) : Except DecodeError (ByteArray × ByteArray) := do
  let (name, next) ← decodeNameAt bytes (inHeaderSize + fixedSize) "setxattr"
  let needed := next + header.size.toNat
  if bytes.size != needed then
    .error (.malformed
      s!"setxattr body size {bytes.size - inHeaderSize} does not match setxattr_in {fixedSize} plus name and {header.size} value bytes")
  else
    .ok (name, bytes.extract next needed)

private def decodeSetxattrFull (bytes : ByteArray) :
    Except DecodeError (SetxattrIn × ByteArray × ByteArray) := do
  let _ ← checkBodyPrefix bytes setxattrInSize
  let header ← decodeSetxattrIn bytes inHeaderSize
  let (name, value) ← decodeSetxattrTail bytes setxattrInSize header
  pure (header, name, value)

private def decodeSetxattrCompat (bytes : ByteArray) :
    Except DecodeError (SetxattrIn × ByteArray × ByteArray) := do
  let _ ← checkBodyPrefix bytes setxattrCompatInSize
  let compat ← decodeGetxattrIn bytes inHeaderSize
  let header : SetxattrIn :=
    { size := compat.size, flags := compat.padding, setxattrFlags := 0, padding := 0 }
  let (name, value) ← decodeSetxattrTail bytes setxattrCompatInSize header
  pure (header, name, value)

/-- Decode a SETXATTR request body under the negotiated init flags. When `FUSE_SETXATTR_EXT` was
negotiated the body must use the 16-byte extended `fuse_setxattr_in` layout; otherwise it must use
the 8-byte legacy compatibility layout, decoded with `setxattrFlags := 0` and `padding := 0`. No
fallback or guessing between the two layouts is performed. -/
private def decodeSetxattrBody (bytes : ByteArray) (negotiatedFlags : UInt32) :
    Except DecodeError RequestBody :=
  let decoded :=
    if (negotiatedFlags &&& setxattrExt) != 0 then
      decodeSetxattrFull bytes
    else
      decodeSetxattrCompat bytes
  match decoded with
  | .ok (header, name, value) => .ok (.setxattr header name value)
  | .error err => .error err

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

private def decodeBody (bytes : ByteArray) (opcode : UInt32) (negotiatedFlags : UInt32) :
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
  | 4 => do
    let _ ← checkBodySize bytes setattrInSize
    let setattr ← decodeSetattrIn bytes inHeaderSize
    pure (.setattr setattr)
  | 9 => do
    let _ ← checkBodyPrefix bytes mkdirInSize
    let mkdir ← decodeMkdirIn bytes inHeaderSize
    let name ← decodeNameToEnd bytes (inHeaderSize + mkdirInSize) "mkdir"
    pure (.mkdir mkdir name)
  | 10 => do
    let name ← decodeNameToEnd bytes inHeaderSize "unlink"
    pure (.unlink name)
  | 11 => do
    let name ← decodeNameToEnd bytes inHeaderSize "rmdir"
    pure (.rmdir name)
  | 12 => do
    let _ ← checkBodyPrefix bytes renameInSize
    let rename ← decodeRenameIn bytes inHeaderSize
    let (oldname, newname) ← decodeRenameNames bytes (inHeaderSize + renameInSize)
    pure (.rename rename oldname newname)
  | 14 => do
    let _ ← checkBodySize bytes openInSize
    let open' ← decodeOpenIn bytes inHeaderSize
    pure (.open open')
  | 15 => do
    let _ ← checkBodySize bytes readInSize
    let read ← decodeReadIn bytes inHeaderSize
    pure (.read read)
  | 16 => do
    let actual := bytes.size - inHeaderSize
    if actual < writeInSize then
      .error (.truncated (inHeaderSize + writeInSize) bytes.size)
    else
      let write ← decodeWriteIn bytes inHeaderSize
      let expected := writeInSize + write.size.toNat
      if actual != expected then
        .error (.malformed s!"write body size {actual} does not match write_in {writeInSize} plus {write.size} data bytes")
      else
        let data := bytes.extract (inHeaderSize + writeInSize) bytes.size
        pure (.write write data)
  | 17 => do
    let _ ← checkBodySize bytes 0
    pure .statfs
  | 18 => do
    let _ ← checkBodySize bytes releaseInSize
    let release ← decodeReleaseIn bytes inHeaderSize
    pure (.release release)
  | 20 => do
    let _ ← checkBodySize bytes fsyncInSize
    let fsync ← decodeFsyncIn bytes inHeaderSize
    pure (.fsync fsync)
  | 25 => do
    let _ ← checkBodySize bytes flushInSize
    let flush ← decodeFlushIn bytes inHeaderSize
    pure (.flush flush)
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
  | 35 => do
    let _ ← checkBodyPrefix bytes createInSize
    let create ← decodeCreateIn bytes inHeaderSize
    let name ← decodeNameToEnd bytes (inHeaderSize + createInSize) "create"
    pure (.create create name)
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
  | 45 => do
    let _ ← checkBodyPrefix bytes rename2InSize
    let rename2 ← decodeRename2In bytes inHeaderSize
    let (oldname, newname) ← decodeRenameNames bytes (inHeaderSize + rename2InSize)
    pure (.rename2 rename2 oldname newname)
  | 5 => do
    let _ ← checkBodySize bytes 0
    pure .readlink
  | 6 => do
    let (name, target) ← decodeSymlinkNames bytes inHeaderSize
    pure (.symlink name target)
  | 8 => do
    let _ ← checkBodyPrefix bytes mknodInSize
    let mknod ← decodeMknodIn bytes inHeaderSize
    let name ← decodeNameToEnd bytes (inHeaderSize + mknodInSize) "mknod"
    pure (.mknod mknod name)
  | 13 => do
    let _ ← checkBodyPrefix bytes linkInSize
    let linkIn ← decodeLinkIn bytes inHeaderSize
    let name ← decodeNameToEnd bytes (inHeaderSize + linkInSize) "link"
    pure (.link linkIn name)
  | 21 => decodeSetxattrBody bytes negotiatedFlags
  | 22 => do
    let _ ← checkBodyPrefix bytes getxattrInSize
    let getxattr ← decodeGetxattrIn bytes inHeaderSize
    let name ← decodeNameToEnd bytes (inHeaderSize + getxattrInSize) "getxattr"
    pure (.getxattr getxattr name)
  | 23 => do
    let _ ← checkBodySize bytes getxattrInSize
    let getxattr ← decodeGetxattrIn bytes inHeaderSize
    pure (.listxattr getxattr)
  | 24 => do
    let name ← decodeNameToEnd bytes inHeaderSize "removexattr"
    pure (.removexattr name)
  | 30 => do
    let _ ← checkBodySize bytes fsyncInSize
    let fsync ← decodeFsyncIn bytes inHeaderSize
    pure (.fsyncdir fsync)
  | 43 => do
    let _ ← checkBodySize bytes fallocateInSize
    let fallocate ← decodeFallocateIn bytes inHeaderSize
    pure (.fallocate fallocate)
  | 44 => do
    let _ ← checkBodySize bytes readInSize
    let read ← decodeReadIn bytes inHeaderSize
    pure (.readdirplus read)
  | 46 => do
    let _ ← checkBodySize bytes lseekInSize
    let lseek ← decodeLseekIn bytes inHeaderSize
    pure (.lseek lseek)
  | 47 => do
    let _ ← checkBodySize bytes copyFileRangeInSize
    let copyFileRange ← decodeCopyFileRangeIn bytes inHeaderSize
    pure (.copyFileRange copyFileRange)
  | 52 => do
    let _ ← checkBodySize bytes statxInSize
    let statx ← decodeStatxIn bytes inHeaderSize
    pure (.statx statx)
  | opcode => pure (.unknown opcode)

/-- Decode one kernel request from its raw bytes. The header must declare exactly the buffer size,
and each fixed-size opcode requires exactly its body length. `negotiatedFlags` carries the init
flags negotiated with the kernel for the session (`fuse_init_out.flags`): SETXATTR uses the
16-byte extended `fuse_setxattr_in` layout when `FUSE_SETXATTR_EXT` is set and the 8-byte legacy
compatibility layout otherwise, with no fallback between the layouts. The default `0` decodes the
legacy layout. Unknown opcodes decode after a valid header to `.unknown opcode` so the session can
answer `ENOSYS`. -/
def decodeRequest (bytes : ByteArray) (negotiatedFlags : UInt32 := 0) :
    Except DecodeError Request :=
  match decodeInHeader bytes with
  | .error e => .error e
  | .ok header =>
    if header.len.toNat != bytes.size then
      .error (.malformed s!"header len {header.len} does not match buffer size {bytes.size}")
    else
      match decodeBody bytes header.opcode negotiatedFlags with
      | .error e => .error e
      | .ok body => .ok { header, body }

/-- Encode a request canonically: the header length is `40 + body size` and the opcode is derived
from the body. An `unknown` body keeps its opcode and encodes no body. -/
def encodeRequest (request : Request) : ByteArray :=
  let (opcode, body) :=
    match request.body with
    | .init root => (opcodeInit, encodeInitIn root)
    | .lookup name =>
      (opcodeLookup, nulTerminate name)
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
    | .setattr setattr => (opcodeSetattr, encodeSetattrIn setattr)
    | .write write data =>
      (opcodeWrite,
        (encodeWriteIn { write with size := UInt32.ofNat data.size }).append data)
    | .create create name =>
      (opcodeCreate, (encodeCreateIn create).append (nulTerminate name))
    | .mkdir mkdir name =>
      (opcodeMkdir, (encodeMkdirIn mkdir).append (nulTerminate name))
    | .unlink name => (opcodeUnlink, nulTerminate name)
    | .rmdir name => (opcodeRmdir, nulTerminate name)
    | .rename rename oldname newname =>
      (opcodeRename,
        ((encodeRenameIn rename).append (nulTerminate oldname)).append
          (nulTerminate newname))
    | .rename2 rename2 oldname newname =>
      (opcodeRename2,
        ((encodeRename2In rename2).append (nulTerminate oldname)).append
          (nulTerminate newname))
    | .flush flush => (opcodeFlush, encodeFlushIn flush)
    | .fsync fsync => (opcodeFsync, encodeFsyncIn fsync)
    | .readlink => (opcodeReadlink, emptyBytes)
    | .symlink name target =>
      (opcodeSymlink, (nulTerminate name).append (nulTerminate target))
    | .link linkIn name =>
      (opcodeLink, (encodeLinkIn linkIn).append (nulTerminate name))
    | .mknod mknod name =>
      (opcodeMknod, (encodeMknodIn mknod).append (nulTerminate name))
    | .setxattr setxattr name value =>
      (opcodeSetxattr,
        ((encodeSetxattrIn { setxattr with size := UInt32.ofNat value.size }).append
          (nulTerminate name)).append value)
    | .getxattr getxattr name =>
      (opcodeGetxattr, (encodeGetxattrIn getxattr).append (nulTerminate name))
    | .listxattr getxattr => (opcodeListxattr, encodeGetxattrIn getxattr)
    | .removexattr name => (opcodeRemovexattr, nulTerminate name)
    | .fsyncdir fsync => (opcodeFsyncdir, encodeFsyncIn fsync)
    | .fallocate fallocate => (opcodeFallocate, encodeFallocateIn fallocate)
    | .readdirplus read => (opcodeReaddirplus, encodeReadIn read)
    | .lseek lseek => (opcodeLseek, encodeLseekIn lseek)
    | .copyFileRange copyFileRange =>
      (opcodeCopyFileRange, encodeCopyFileRangeIn copyFileRange)
    | .statx statx => (opcodeStatx, encodeStatxIn statx)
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
  | .write out => encodeWriteOut out
  | .create entry open' => (encodeEntryOut entry).append (encodeOpenOut open')
  | .xattrSize out => encodeGetxattrOut out
  | .lseek out => encodeLseekOut out
  | .readdirplus entries =>
    entries.foldl (fun (acc : ByteArray) entry => acc.append (encodeDirentPlus entry))
      emptyBytes
  | .statx out => encodeStatxOut out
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
/-- The access mode bits (`O_ACCMODE`) of an open flags word. -/
def openAccess (flags : UInt32) : UInt32 :=
  flags &&& 3

/-- Whether an open flags word requests write access: an access mode of `O_WRONLY` or `O_RDWR`, or
any of `O_CREAT`, `O_TRUNC`, or `O_APPEND` set. Pure `O_RDONLY` without those modifiers is not a
write intent, and flag bits such as `O_CLOEXEC`, `O_DIRECTORY`, `O_NOFOLLOW`, and `O_DIRECT` do not
make it one. -/
def writeIntent (flags : UInt32) : Bool :=
  let access := openAccess flags
  access == oWRONLY || access == oRDWR ||
    (flags &&& oCREAT) != 0 || (flags &&& oTRUNC) != 0 || (flags &&& oAPPEND) != 0

/-- Whether an OPEN request's flags request write access. -/
def openInWriteIntent (open' : OpenIn) : Bool :=
  writeIntent open'.flags

/-- Whether a CREATE request's flags request write access. -/
def createInWriteIntent (create : CreateIn) : Bool :=
  writeIntent create.flags

end Fuse
