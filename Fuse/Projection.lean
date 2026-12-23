import Fuse.Op

/-!
# `Fuse.Projection`

The pure, transport-neutral projection and authorization model. A projected node is a directory,
a backing node carrying a kernel backing id, or a virtual node carrying versioned content; each
node carries its own transport-neutral attributes and open policy. Opening a node evaluates the
policy against the caller credential and returns a passthrough, virtual, or denied outcome, and a
granted virtual open pins the node's content as an immutable handle snapshot.

The module is pure: it imports only `Fuse.Op`, performs no `IO`, and contains no backend. The
POSIX open-flag write-intent predicate (`isWriteIntentOpen`) is modeled; write-authorization
policy is not modeled here.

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

/-- A projected node: identity, kind, attributes, and open policy. -/
structure Node where
  id : NodeId
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy := .mode
  deriving Repr, BEq, Inhabited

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
`virtual` carries the pinned content snapshot; `denied` carries the refusal. -/
inductive OpenOutcome where
  | passthrough (backingId : Int32)
  | virtual (snapshot : VirtualContent)
  | denied (errno : Errno)
  deriving Repr, BEq, Inhabited

/-- The state stored for an open handle. A virtual handle pins the content snapshot captured at
open time, so later node content updates do not mutate it. -/
inductive HandlePayload where
  | passthrough (backingId : Int32)
  | virtual (snapshot : VirtualContent)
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

private def grant (table : HandleTable) (node : Node) (payload : HandlePayload)
    (outcome : OpenOutcome) : HandleTable × OpenOutcome :=
  let handle : Handle := { fh := table.nextFh, nodeId := node.id, payload }
  let table :=
    { table with
      nextFh := table.nextFh + 1
      handles := table.handles ++ [handle] }
  (table, outcome)

/-- Open a node with a credential. A directory is denied with `.isdir` before policy is
evaluated; otherwise the node's open policy is evaluated against the node value supplied here.
A denial returns the table unchanged and consumes no handle value. A granted open allocates
`table.nextFh`, appends the handle with the corresponding payload (pinning a virtual node's
content snapshot), increments `nextFh`, and returns the matching outcome. -/
def HandleTable.openNode (table : HandleTable) (node : Node) (cred : Credential) :
    HandleTable × OpenOutcome :=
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
