import Fuse.Op

/-!
# `Fuse.Projection`

The pure, transport-neutral projection and authorization model. A projected node is a directory,
a backing node carrying a kernel backing id, or a virtual node carrying versioned content; each
node carries its own transport-neutral attributes, open policy, and explicit `writable`
designation (off by default). A symbolic-link node is a virtual node carrying the link's target
bytes in its optional `symlinkTarget` field (absent by default); opening a node that carries a
symlink target with either read or write intent is denied `.loop` before directory, policy, or
writability checks. Opening a node without a symlink target with read intent evaluates the policy
against the caller credential and returns a passthrough, virtual, or denied outcome, and a granted
virtual open pins the node's content as an immutable handle snapshot. Writable open is a separate
authorization path: `HandleTable.openNodeWritable` accepts writable virtual nodes, evaluates
`.allow`, `.deny errno`, and `.mode` write authorization with owner, group, and other precedence,
and yields a `.writable content append` outcome with a `.writableVirtual append` handle payload;
directories and backing or non-writable virtual nodes are denied with `.isdir` or `.rofs`.

`VirtualContent` carries versioned bytes and pure `truncated`, `written`, `appended`,
`allocated`, `punched`, and `zeroed` mutation helpers with byte-exact overwrite, zero-filled gap
and extension, append, clipped zero-punch, whole-range zeroing, no-op, and overflow semantics and
deterministic version increments. The POSIX open-flag write-intent predicate
(`isWriteIntentOpen`) is modeled here.

The module is pure: it imports only `Fuse.Op`, performs no `IO`, and contains no backend.

## Credential rule

Request headers carry the caller's `uid`, `gid`, and `pid`, not its supplementary groups. The
model therefore has no supplementary-group field: group-sensitive policy needs a documented source
for groups (later provider) or the kernel-side `default_permissions` option with fresh attributes.
The model's group permission check uses only the primary `gid` equality.
-/

namespace Fuse

namespace Projection

/-- Whether POSIX open `flags` request write intent: a writable access mode
(`O_WRONLY`/`O_RDWR`, access-mode bits `0x3`), `O_TRUNC` (`0x200`), or
`O_APPEND` (`0x400`). Other flags (including `O_CREAT`, `O_DIRECTORY`,
`O_CLOEXEC`, `O_NONBLOCK`) do not make an open write-intent by themselves. -/
def isWriteIntentOpen (flags : UInt32) : Bool :=
  (flags &&& 0x3) != 0 || (flags &&& 0x200) != 0 || (flags &&& 0x400) != 0

/-- A node identifier, matching `fuse_in_header.nodeid` and `fuse_attr.ino`. -/
abbrev NodeId := UInt64

/-- Transport-neutral per-node attributes. No wire offsets are implied; conversion to `Fuse.Attr`
is not part of this model. -/
structure NodeAttr where
  ino : UInt64
  size : UInt64
  mode : UInt32
  nlink : UInt32
  uid : UInt32
  gid : UInt32
  mtime : UInt64
  mtimeNsec : UInt32
  atime : UInt64 := 0
  atimeNsec : UInt32 := 0
  ctime : UInt64 := 0
  ctimeNsec : UInt32 := 0
  deriving Repr, BEq, Inhabited

private def reprBytes (b : ByteArray) : String :=
  "[" ++ String.intercalate ", " (b.toList.map (fun x => toString x.toNat)) ++ "]"

/-- Versioned, immutable virtual file content. -/
structure VirtualContent where
  version : UInt64
  data : ByteArray
  deriving BEq, Inhabited

instance : Repr VirtualContent where
  reprPrec content _ :=
    "VirtualContent.mk " ++ repr content.version ++ " " ++ reprBytes content.data

/-- The size of the virtual content in bytes. -/
def VirtualContent.size (content : VirtualContent) : UInt64 :=
  UInt64.ofNat content.data.size

/-- Bounded read of the virtual content: the slice starting at `offset` of at most `length`
bytes, bounded by the content's own size. A read at or past the end, or a zero-length read,
returns empty bytes with no padding and no error. -/
def VirtualContent.read (content : VirtualContent) (offset : UInt64)
    (length : UInt32) : ByteArray :=
  let start := offset.toNat
  let total := content.data.size
  if start ≥ total then
    ByteArray.mk #[]
  else
    let n := min (total - start) length.toNat
    content.data.extract start (start + n)

/-- Truncate or zero-extend the virtual content to exactly `size` bytes, bumping its version. -/
def VirtualContent.truncated (content : VirtualContent) (size : UInt64) : VirtualContent :=
  let target := size.toNat
  let data :=
    if target ≤ content.data.size then
      content.data.extract 0 target
    else
      content.data ++
        ByteArray.mk (Array.replicate (target - content.data.size) (0 : UInt8))
  { version := content.version + 1, data := data }

/-- Write `bytes` at `offset`, overwriting any overlapping bytes, zero-filling any gap, and
extending the content when the write reaches past the current end. An empty write returns the
content unchanged with no version bump; an offset plus length that exceeds `UInt64` range is
`.error .fbig`. A non-empty write bumps the content version by one. -/
def VirtualContent.written (content : VirtualContent) (offset : UInt64)
    (bytes : ByteArray) : Except Errno VirtualContent :=
  if bytes.size == 0 then
    .ok content
  else if offset.toNat + bytes.size > (2 ^ 64 - 1) then
    .error .fbig
  else
    let start := offset.toNat
    let finish := start + bytes.size
    let padded :=
      if finish ≤ content.data.size then
        content.data
      else
        content.data ++
          ByteArray.mk (Array.replicate (finish - content.data.size) (0 : UInt8))
    let data :=
      ((padded.extract 0 start).append bytes).append (padded.extract finish padded.size)
    .ok { version := content.version + 1, data := data }

/-- Append `bytes` at the current end of the virtual content. An empty append returns the content
unchanged with no version bump; otherwise it is a write at the current size bumping the version. -/
def VirtualContent.appended (content : VirtualContent) (bytes : ByteArray) :
    Except Errno VirtualContent :=
  if bytes.size == 0 then
    .ok content
  else
    content.written content.size bytes

/-- Grow the content to at least `size` bytes with zero fill, bumping the version by one only
when the content actually grows; a size at or below the current size returns the content
unchanged. -/
def VirtualContent.allocated (content : VirtualContent) (size : UInt64) : VirtualContent :=
  if size.toNat ≤ content.data.size then
    content
  else
    { version := content.version + 1
      data :=
        content.data ++
          ByteArray.mk (Array.replicate (size.toNat - content.data.size) (0 : UInt8)) }

/-- Zero the bytes of the bounded range `[offset, min(offset + length, size))` without changing
the content's size, bumping the version by one. An empty range or a range starting at or past
the end returns the content unchanged with no version bump. -/
def VirtualContent.punched (content : VirtualContent) (offset length : UInt64) :
    VirtualContent :=
  let start := offset.toNat
  let total := content.data.size
  let n := min length.toNat (if start ≥ total then 0 else total - start)
  if n == 0 then
    content
  else
    let data :=
      ((content.data.extract 0 start).append
        (ByteArray.mk (Array.replicate n (0 : UInt8)))).append
        (content.data.extract (start + n) total)
    { version := content.version + 1, data := data }

/-- Zero the byte range `[offset, offset + length)`, extending the content with zero bytes when
the range reaches past the end, and bumping the version by one. An empty range returns the
content unchanged with no version bump. The caller bounds `offset + length` to `UInt64` range. -/
def VirtualContent.zeroed (content : VirtualContent) (offset length : UInt64) :
    VirtualContent :=
  if length == 0 then
    content
  else
    let start := offset.toNat
    let finish := start + length.toNat
    let total := content.data.size
    let padded :=
      if finish ≤ total then
        content.data
      else
        content.data ++
          ByteArray.mk (Array.replicate (finish - total) (0 : UInt8))
    let data :=
      ((padded.extract 0 start).append
        (ByteArray.mk (Array.replicate length.toNat (0 : UInt8)))).append
        (padded.extract finish padded.size)
    { version := content.version + 1, data := data }

/-- The kind of a projected node. A backing node carries the kernel backing id; a virtual node
carries its versioned content. -/
inductive NodeKind where
  | directory
  | backing (backingId : Int32)
  | virtual (content : VirtualContent)
  deriving Repr, BEq, Inhabited

/-- How an open request is authorized. `mode` evaluates the POSIX read bits of the node's
attributes against the credential; `allow` grants without a mode check; `deny errno` refuses with
the given error. -/
inductive OpenPolicy where
  | mode
  | allow
  | deny (errno : Errno)
  deriving Repr, BEq, Inhabited

/-- A projected node: identity, kind, attributes, and open policy. `writable` is opt-in and
defaults off; only writable nodes accept write-intent opens or content mutation.
`symlinkTarget` is the raw symbolic-link target bytes when the node is a symbolic link and
`none` otherwise; a node carrying a symlink target denies both read and write opens with
`.loop`. -/
structure Node where
  id : NodeId
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy := .mode
  writable : Bool := false
  symlinkTarget : Option ByteArray := none
  deriving BEq, Inhabited

instance : Repr Node where
  reprPrec node _ :=
    "Node.mk " ++ repr node.id ++ " " ++ repr node.kind ++ " " ++ repr node.attr ++
      " " ++ repr node.openPolicy ++ " " ++ repr node.writable ++ " " ++
      (match node.symlinkTarget with
        | none => "none"
        | some target => "some " ++ reprBytes target)

/-- The caller's credential read from a request header.

Request headers carry `uid`, `gid`, and `pid`, not supplementary groups; the model has no
supplementary-group field. Group-sensitive policy therefore needs a documented source for groups
(later provider) or the kernel-side `default_permissions` option with fresh attributes. The
model's group permission check uses only the primary `gid` equality. -/
structure Credential where
  uid : UInt32
  gid : UInt32
  pid : UInt32
  deriving Repr, BEq, Inhabited

/-- Project a request header's caller identity into a credential. -/
def Credential.ofHeader (h : InHeader) : Credential :=
  { uid := h.uid, gid := h.gid, pid := h.pid }

/-- The result of opening a projected node. `passthrough` carries the backing node's id;
`virtual` carries the pinned content snapshot; `writable` carries the accepted live content
(post-truncation) and whether the handle appends; `denied` carries the refusal. -/
inductive OpenOutcome where
  | passthrough (backingId : Int32)
  | virtual (snapshot : VirtualContent)
  | writable (content : VirtualContent) (append : Bool)
  | denied (errno : Errno)
  deriving Repr, BEq, Inhabited

/-- The state stored for an open handle. A virtual handle pins the content snapshot captured at
open time, so later node content updates do not mutate it. A writable virtual handle references
the node's live provider content and records whether writes append at the current end. -/
inductive HandlePayload where
  | passthrough (backingId : Int32)
  | virtual (snapshot : VirtualContent)
  | writableVirtual (append : Bool)
  deriving Repr, BEq, Inhabited

/-- One open handle: its fresh file handle value, node identity, and payload. -/
structure Handle where
  fh : UInt64
  nodeId : NodeId
  payload : HandlePayload
  deriving Repr, BEq, Inhabited

/-- Pure handle table state, threaded by callers. Fresh handle values start at 1 and never
decrease. -/
structure HandleTable where
  nextFh : UInt64 := 1
  handles : List Handle := []
  deriving Repr, BEq, Inhabited

private def modeReadBit (attr : NodeAttr) (cred : Credential) : UInt32 :=
  if cred.uid == attr.uid then
    0x100
  else if cred.gid == attr.gid then
    0x20
  else
    0x4

private def authorize (node : Node) (cred : Credential) : Except Errno Unit :=
  match node.openPolicy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    if (node.attr.mode &&& modeReadBit node.attr cred) != 0 then
      .ok ()
    else
      .error .acces

private def modeWriteBit (attr : NodeAttr) (cred : Credential) : UInt32 :=
  if cred.uid == attr.uid then
    0x80
  else if cred.gid == attr.gid then
    0x10
  else
    0x2

private def authorizeWrite (node : Node) (cred : Credential) : Except Errno Unit :=
  match node.openPolicy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    if (node.attr.mode &&& modeWriteBit node.attr cred) != 0 then
      .ok ()
    else
      .error .acces

private def grant (table : HandleTable) (node : Node) (payload : HandlePayload)
    (outcome : OpenOutcome) : HandleTable × OpenOutcome :=
  let handle : Handle := { fh := table.nextFh, nodeId := node.id, payload }
  let table :=
    { table with
      nextFh := table.nextFh + 1
      handles := table.handles ++ [handle] }
  (table, outcome)

/-- Open a node with a credential. A node carrying a symlink target is denied with `.loop`
before any directory or policy check; a directory is denied with `.isdir` before policy is
evaluated; otherwise the node's open policy is evaluated against the node value supplied here.
A denial returns the table unchanged and consumes no handle value. A granted open allocates
`table.nextFh`, appends the handle with the corresponding payload (pinning a virtual node's
content snapshot), increments `nextFh`, and returns the matching outcome. -/
def HandleTable.openNode (table : HandleTable) (node : Node) (cred : Credential) :
    HandleTable × OpenOutcome :=
  if node.symlinkTarget.isSome then
    (table, .denied .loop)
  else
    match node.kind with
    | .directory => (table, .denied .isdir)
    | .backing backingId =>
      match authorize node cred with
      | .error errno => (table, .denied errno)
      | .ok () => grant table node (.passthrough backingId) (.passthrough backingId)
    | .virtual content =>
      match authorize node cred with
      | .error errno => (table, .denied errno)
      | .ok () => grant table node (.virtual content) (.virtual content)

/-- Open a projected node with write intent. A node carrying a symlink target is denied with
`.loop` before any directory or writability check; a directory is denied with `.isdir` first; a
backing node and a non-writable virtual node are denied with `.rofs` before policy is evaluated;
a writable virtual node evaluates its write policy/mode bits against the credential with owner,
group, and other precedence. When `truncate` is set the accepted content is truncated to empty
with its version bumped. A denial returns the table unchanged and consumes no handle value; a
grant stores a `.writableVirtual append` payload, allocates `table.nextFh`, increments `nextFh`,
and returns `.writable content' append`. -/
def HandleTable.openNodeWritable (table : HandleTable) (node : Node) (cred : Credential)
    (truncate append : Bool) : HandleTable × OpenOutcome :=
  if node.symlinkTarget.isSome then
    (table, .denied .loop)
  else
    match node.kind with
    | .directory => (table, .denied .isdir)
    | .backing _ => (table, .denied .rofs)
    | .virtual content =>
      if !node.writable then
        (table, .denied .rofs)
      else
        match authorizeWrite node cred with
        | .error errno => (table, .denied errno)
        | .ok () =>
          let content' := if truncate then content.truncated 0 else content
          grant table node (.writableVirtual append) (.writable content' append)

private def findHandleIn : List Handle → UInt64 → Option Handle
  | [], _ => none
  | handle :: rest, fh =>
    if handle.fh == fh then some handle else findHandleIn rest fh

/-- Observe the stored handle for `fh`, if any. -/
def HandleTable.findHandle? (table : HandleTable) (fh : UInt64) : Option Handle :=
  findHandleIn table.handles fh

private def removeHandle (fh : UInt64) : List Handle → List Handle
  | [] => []
  | handle :: rest =>
    if handle.fh == fh then rest else handle :: removeHandle fh rest

/-- Release the handle for `fh`. The table is unchanged for an unknown handle, and `nextFh`
never decreases. -/
def HandleTable.releaseHandle (table : HandleTable) (fh : UInt64) : HandleTable :=
  { table with handles := removeHandle fh table.handles }

end Projection

end Fuse
