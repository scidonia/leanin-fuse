import Fuse.Provider

open Fuse.Projection

/-!
# `Fuse.Mem`

The in-memory reference provider and request handler over the pure projection model. State threads
the provider model (`Fuse.Provider.State`) and any installed per-scope immutable
`Fuse.Provider.Snapshot` values together with the open handle table, directory handles, and the
binding from logical paths to kernel node identifiers. Node identifiers start at `rootId` for the
root path and at 2 for every other logical path, are allocated on the first successful resolution
of a logical path, and are never reused; remapping changes the storage target without changing the
logical path's node identifier. Hard-linked non-directory logical paths share one node
identifier: a resolved non-directory target carrying a provider link group reuses an existing
live binding whose resolved target has that same link group, and otherwise allocates a fresh
identifier that the group's other paths then share. Directory targets never bind as shared nodes
even when a raw stored entry carries a link group, and the resolution and snapshot layer
suppresses directory link groups and derives a grouped file leaf's nlink from its effective
member count (keeping a sole member's authored nlink).

Installing or refreshing a scope snapshot reconciles the logical-path bindings with the new
snapshot: unchanged surviving paths keep their node identifiers, while a changed or removed path
drops its binding; an old identifier is retired permanently only when no kept binding still uses
it, so an identifier shared by surviving hard links stays live while any linked path using it is
kept, and a dropped path allocates a fresh identifier on its next found resolution without ever
reusing a retired one. A grouped target's fingerprint normalizes `attr.nlink` out of the compared
attributes, so an alias add or remove that recounts nlink keeps a surviving alias's shared node
identifier live while its last alias's departure retires it; content, other attributes, extended
attributes, policy, version, and link-group changes still change the fingerprint. Read-only
projected entries keep their existing authorization paths and refusals for LINK, UNLINK, RENAME,
RENAME2, and write operations, including when the entry is a grouped read-only file leaf. When a snapshot is installed for a request's scope, one request-handler
call captures that snapshot once at entry and uses it for request-level resolutions (lookup,
getattr, read-intent open, opendir, access, readlink, getxattr, listxattr, and statx), while
write-intent opens resolve the live provider for promotion; directory reads (readdir and
readdirplus) serve the pinned directory stream captured at opendir. When no snapshot is installed
for the scope, the static provider state is used as before. A removed path fails new lookup and
open with `.noent`, while an already-open handle keeps reading its pinned virtual content
snapshot until release.

Setup operations delegate to the provider model and preserve handles, node bindings, and
directory handles. Resolution reports the resolved node and cache-miss action, and opening
evaluates the freshly resolved node's policy against the request credential through the
projection handle table, so a policy or attribute change is visible on the next open while an
open handle keeps its pinned virtual content snapshot; writable handles read and write the
provider's live content.

The request handler serves both read and write operations dispatched by the session: LOOKUP,
GETATTR, read-intent OPEN, write-intent OPEN, READ (pinned read-only virtual snapshot and live
writable content), WRITE, RELEASE, OPENDIR, READDIR, READDIRPLUS, RELEASEDIR, SETATTR, CREATE,
MKDIR, SYMLINK, READLINK, MKNOD, LINK, UNLINK, RMDIR, RENAME, RENAME2, FLUSH, FSYNC, FSYNCDIR,
LSEEK, STATX, ACCESS (read and execute bits plus write authorization), STATFS, SETXATTR, GETXATTR,
LISTXATTR, REMOVEXATTR, FALLOCATE, and COPY_FILE_RANGE.
SYMLINK creates a non-writable virtual entry
carrying its target bytes and attributes whose size is the target length and whose mode is
`0o777`; READLINK returns the raw target bytes for a bound symbolic link and refuses non-symlinks
with `EINVAL`; MKNOD creates a writable empty virtual regular file and refuses non-regular special
type bits with `EOPNOTSUPP`. Symbolic-link nodes report `S_IFLNK` type bits in wire attributes
and dirent type 10 in directory listings, and deny read and write opens with `ELOOP`.

LINK creates a second logical path to an existing node under an authorized parent directory: the
new entry copies the source entry's kind, attributes, policy, writability, content version,
symbolic-link target, and link group, both paths join a shared link group and bind to the same
node identifier, every entry in the group gains one link count with its `ctime` stamped at the
advanced logical clock while content and `mtime` stay unchanged, and the reply carries the shared
node identifier and the new link count. Namespace and content mutations keep grouped entries
synchronized through the provider's link-group update: WRITE, SETATTR, and truncating write-intent
OPEN update every entry in the group together. UNLINK of a grouped entry removes its storage
entry and logical-path binding; if other entries remain in the group their link count drops by
one with a stamped `ctime` at the advanced clock and the shared node identifier stays live, while
removing the last link retires the shared identifier (unless still bound) and leaves open handles
pinned until release. RENAME and RENAME2 move a grouped entry with its group and identifier, and
replacing a grouped target adjusts the target group's remaining link count (or retires its shared
identifier when it was the last link) before the move; non-grouped single-link UNLINK and RENAME
binding behavior is unchanged. Snapshot reconciliation preserves a shared identifier while any
linked binding is kept and retires only identifiers no kept binding uses.

Extended attributes live on the node as raw byte name/value pairs kept sorted ascending by
byte-lexicographic name with unique names; names are non-empty, NUL-free, and at most 255 bytes
(`EINVAL` for empty or NUL-carrying names, `ENAMETOOLONG` above 255 bytes), while values are
arbitrary bytes. SETXATTR requires a live writable stored entry and write authorization under the
entry's effective live policy, refuses the synthetic `.metadata.json` target with `EROFS`,
validates the declared value size, non-zero `setxattrFlags` hints (`EOPNOTSUPP`), create/replace
flags (`0`, `XATTR_CREATE`, `XATTR_REPLACE`, else `EINVAL`), and the name rules, then stores the
value across the link group while stamping `ctime` at the advanced clock and leaving `mtime`,
content, and content version unchanged. REMOVEXATTR follows the same node resolution, synthetic
metadata refusal, and write authorization, and treats an absent stored entry or absent attribute
name as `ENODATA`. GETXATTR and LISTXATTR resolve through the captured scope snapshot when
installed and otherwise the live provider, authorize read access under the target policy, and
query the stored attributes: a zero request size returns the required byte count, an undersized
buffer returns `ERANGE`, and otherwise the exact value bytes or the sorted NUL-terminated name
list are returned; the synthetic `.metadata.json` target yields `ENODATA` for GETXATTR and an
empty list for LISTXATTR. Every xattr refusal leaves the whole state unchanged.

OPENDIR captures one pinned listing generation: for each listed child it binds a link-group-aware
node identifier and records both the `Dirent` list served by READDIR and the aligned `DirentPlus`
records served by READDIRPLUS, whose `entry` carries the child node identifier with zero validity
fields and the wire attributes of the resolved child (including the synthetic `.metadata.json`
target and symlink type bits). A child whose resolution is pending uses a zero-attribute virtual
placeholder node while keeping the same identifier and `Dirent`. READDIRPLUS shares the directory
handle and stream lookup and error behavior of READDIR, drops the leading `offset` records, and
packs consecutive aligned `DirentPlus` records while their accumulated `direntPlusSize` fits the
request size. FSYNCDIR accepts a directory handle and flags `0` or `FUSE_FSYNC_FDATASYNC` and
replies empty without state change. LSEEK resolves a handle's content size from its pinned
snapshot or live writable entry, interprets the offset as a signed 64-bit value, and answers
SEEK_SET, SEEK_CUR, SEEK_END (with signed-overflow and negative checks), SEEK_DATA, and SEEK_HOLE
(refusing with `ENODATA` outside the data range); passthrough handles answer `ENOSYS` and unknown
or invalid handles answer `EBADF`. STATX validates the getattr flags and optional
`FUSE_GETATTR_FH` handle identity, resolves the node through the captured snapshot or live
provider, and replies with a fixed `STATX_BASIC_STATS` mask, mode type bits, ownership, link
count, inode, size, and signed-second timestamps. These read-side operations leave state unchanged.

FALLOCATE operates on an open writable virtual handle's live stored content: after validating the
handle payload, mode, node binding, stored entry, writability, and effective live write policy,
it applies allocate (`0`), keep-size (`KEEP_SIZE`), punch-hole (`PUNCH_HOLE|KEEP_SIZE`),
zero-range (`ZERO_RANGE`), and keep-size zero-range (`ZERO_RANGE|KEEP_SIZE`) semantics to the
dense content. Punch-hole without keep-size is `EINVAL` and any unsupported bit or combination is
`EOPNOTSUPP`. A zero length is an empty no-op and an overflowing offset plus length is `EFBIG`.
Allocate extends zero-filled content and size only past the current end; keep-size changes
nothing; punch-hole and keep-size zero-range clear the in-range bytes without changing the size
and change nothing when the range starts at or past the end; zero-range clears the whole range
and zero-extends past the end. Accepted mutations bump the content version, stamp `mtime`/`ctime`
at the advanced logical clock, update the link group when present, keep the attribute size equal
to the content size, and reply empty; refusals and no-ops leave the whole state unchanged.

COPY_FILE_RANGE copies up to `len` bytes from a source handle's pinned snapshot or live writable
content at `offIn` into a writable virtual destination's live content at `offOut` when the
destination handle belongs to `nodeidOut`. Non-zero flags and a destination node id that does
not match the destination handle are `EINVAL`; passthrough handles answer `ENOSYS`; a snapshot
destination handle and a missing, non-virtual, or non-writable source live entry are `EBADF`; a
non-writable or non-virtual destination is `EROFS` before the destination's effective live write
policy is authorized. The source slice is captured before the destination is written so
overlapping copies are deterministic; a zero-byte copy replies a zero-length write with no state
change, an overflowing destination offset is `EFBIG`, and an accepted copy zero-fills gaps,
bumps the destination content version and clock, stamps `mtime`/`ctime`, updates the link group
when present, and replies the copied byte count.

A write-intent open resolves the target, refuses directories with `EISDIR`, backing nodes and
non-writable virtual nodes with `EROFS`, and authorizes a writable virtual node against its write
policy and mode bits; a granted open records the append flag, allocates the node binding and a
writable handle, and truncates the content on `O_TRUNC`, while any refusal leaves state
unchanged. Read opens preserve policy evaluation and handle allocation, and pinned read-only
virtual snapshots stay immutable. WRITE overwrites or extends writable virtual content with
zero-filled gaps, appends at end of file for append handles, and bumps content version and
attributes on accepted non-empty mutations. SETATTR truncates or extends writable virtual
content and updates explicit or logical-clock timestamps under owner, root, or allow-policy
authorization, rejecting unsupported valid bits with `ENOTSUP`. Namespace mutations CREATE,
MKDIR, UNLINK, RMDIR, RENAME, and RENAME2 validate parent writability and names, create writable
virtual files and directories, remove entries or subtrees, and move entries, descendants,
metadata, and node bindings; the provider mutation helpers drop affected cache entries and
metadata records. Write authorization evaluates the node or parent policy (`.allow`,
`.deny errno`, `.mode`) and owner, group, and other mode bits with primary-group precedence;
typed refusals for non-writable, backing, read-only-policy, reserved-name, and wrong-handle
requests leave state unchanged. FLUSH and FSYNC validate file handles and fsync flags and reply
empty without mutating state. The deterministic logical `clock` in `State` is advanced when an
accepted mutation stamps timestamps; no wall clock is read. Passthrough reads and writes answer
`ENOSYS` because backing data is served kernel-side; directory opens check the POSIX read bit
with owner, group, and other precedence; ACCESS authorizes write requests against writability
and write policy or mode bits and checks read and execute bits; STATFS reports fixed read-only
constants.

The module is pure: it imports only `Fuse.Provider`, performs no `IO`, reads no wall clock, and
touches no backend, device, filesystem, or mount.
-/

namespace Fuse

namespace Mem

/-- One open directory handle: its fresh directory file handle value and its node identifier. -/
structure DirHandle where
  fh : UInt64
  nodeId : NodeId
  deriving Repr, BEq, Inhabited

/-- One pinned directory stream: the directory handle and the sorted listing (including child node
identifiers and offsets) captured when the directory was opened, together with the aligned
`READDIRPLUS` records from that same listing generation. Repeated `readdir` and `readdirplus`
calls on the same handle pack this pinned listing, so a later snapshot refresh cannot mix
generations or shift offsets; `releasedir` removes the stream. -/
structure DirStream where
  fh : UInt64
  nodeId : NodeId
  entries : List Dirent := []
  error? : Option Errno := none
  plusEntries : List DirentPlus := []
  deriving Repr, BEq, Inhabited

/-- A persistent balanced tree keyed by `cmp`, used to index node bindings without scanning the
binding list on every lookup. -/
inductive BindingTree (α β : Type) where
  | leaf
  | node (key : α) (value : β) (height : Nat) (left right : BindingTree α β)
  deriving Repr, BEq, Inhabited

private def treeHeight {α β : Type} : BindingTree α β → Nat
  | .leaf => 0
  | .node _ _ height _ _ => height

private def treeNode {α β : Type} (key : α) (value : β)
    (left right : BindingTree α β) : BindingTree α β :=
  .node key value (1 + max (treeHeight left) (treeHeight right)) left right

private def treeBalance {α β : Type} (key : α) (value : β)
    (left right : BindingTree α β) : BindingTree α β :=
  let hl := treeHeight left
  let hr := treeHeight right
  if hl > hr + 1 then
    match left with
    | .leaf => treeNode key value left right
    | .node lk lv _ ll lr =>
      if treeHeight ll >= treeHeight lr then
        treeNode lk lv ll (treeNode key value lr right)
      else
        match lr with
        | .leaf => treeNode key value left right
        | .node lrk lrv _ lrl lrr =>
          treeNode lrk lrv (treeNode lk lv ll lrl) (treeNode key value lrr right)
  else if hr > hl + 1 then
    match right with
    | .leaf => treeNode key value left right
    | .node rk rv _ rl rr =>
      if treeHeight rr >= treeHeight rl then
        treeNode rk rv (treeNode key value left rl) rr
      else
        match rl with
        | .leaf => treeNode key value left right
        | .node rlk rlv _ rll rlr =>
          treeNode rlk rlv (treeNode key value left rll) (treeNode rk rv rlr rr)
  else
    treeNode key value left right

private def treeLookup {α β : Type} (cmp : α → α → Ordering) (tree : BindingTree α β)
    (key : α) : Option β :=
  match tree with
  | .leaf => none
  | .node k v _ left right =>
    match cmp key k with
    | .eq => some v
    | .lt => treeLookup cmp left key
    | .gt => treeLookup cmp right key

private def treeInsert {α β : Type} (cmp : α → α → Ordering) (tree : BindingTree α β)
    (key : α) (value : β) : BindingTree α β :=
  match tree with
  | .leaf => treeNode key value .leaf .leaf
  | .node k v _ left right =>
    match cmp key k with
    | .eq => treeNode key value left right
    | .lt => treeBalance k v (treeInsert cmp left key value) right
    | .gt => treeBalance k v left (treeInsert cmp right key value)

private def treeInsertIfAbsent {α β : Type} (cmp : α → α → Ordering)
    (tree : BindingTree α β) (key : α) (value : β) : BindingTree α β :=
  match treeLookup cmp tree key with
  | some _ => tree
  | none => treeInsert cmp tree key value

private def comparePathList : Provider.Path → Provider.Path → Ordering
  | [], [] => .eq
  | [], _ => .lt
  | _, [] => .gt
  | a :: as, b :: bs =>
    match String.compare a b with
    | .eq => comparePathList as bs
    | other => other

private def compareNodeId (a b : NodeId) : Ordering :=
  if a < b then .lt else if a == b then .eq else .gt

private def compareGroup (a b : UInt64) : Ordering :=
  if a < b then .lt else if a == b then .eq else .gt

/-- A persistent index over node bindings, kept beside the binding list so repeated lookups do not
scan every binding. The binding list remains the authority for enumeration and reconciliation;
every binding change updates this index in logarithmic time, and a node lookup validates an
indexed entry against the path index or binding list and falls back to the list if the entry is
stale. `groupMap` maps a link-group identifier to a node identifier that shared it; a cached entry
is validated against the binding and the captured resolution before reuse. -/
structure NodeIndex where
  pathMap : BindingTree Provider.Path NodeId := .leaf
  nodeMap : BindingTree NodeId Provider.Path := .leaf
  groupMap : BindingTree UInt64 NodeId := .leaf
  groupIndexComplete : Bool := true
  deriving Repr, BEq, Inhabited

private def nodeIndexInsertPath (idx : NodeIndex) (path : Provider.Path) (nodeId : NodeId) :
    NodeIndex :=
  { idx with pathMap := treeInsert comparePathList idx.pathMap path nodeId }

private def nodeIndexSetIdPath (idx : NodeIndex) (nodeId : NodeId)
    (path : Provider.Path) : NodeIndex :=
  { idx with nodeMap := treeInsert compareNodeId idx.nodeMap nodeId path }

private def nodeIndexFromNodes (prev : NodeIndex)
    (nodes : List (Provider.Path × NodeId)) : NodeIndex :=
  let pathMap :=
    nodes.foldl (fun tree (path, nodeId) =>
      treeInsertIfAbsent comparePathList tree path nodeId) .leaf
  let nodeMap :=
    nodes.foldl (fun tree (path, nodeId) =>
      treeInsert compareNodeId tree nodeId path) .leaf
  { prev with pathMap := pathMap, nodeMap := nodeMap }

private def nodeIndexInsertGroup (idx : NodeIndex) (linkGroup : UInt64)
    (nodeId : NodeId) : NodeIndex :=
  { idx with groupMap := treeInsert compareGroup idx.groupMap linkGroup nodeId }

/-- In-memory provider state: the provider model, open handles, directory handles and pinned
directory streams, the stable logical-path to node-identifier bindings with their lookup index,
and the installed per-scope dynamic snapshots. The root path is bound to `rootId` (1); other node
identifiers start at 2 and never decrease or get reused. When no snapshot is installed for a
request's scope the static provider path is used, and a snapshot installed for a scope is
reconciled with the existing logical-path bindings so unchanged survivors keep their identifiers
while changed or removed paths retire the old identifier forever; a shared identifier stays live
while any linked path using it is kept, and only an identifier no kept binding uses is retired.
-/
structure State where
  provider : Provider.State := {}
  handles : HandleTable := {}
  dirHandles : List DirHandle := []
  dirStreams : List DirStream := []
  nextDirFh : UInt64 := 1
  nodes : List (Provider.Path × NodeId) := []
  nodeIndex : NodeIndex := {}
  nextNodeId : NodeId := 2
  snapshots : List Provider.Snapshot := []
  retiredNodeIds : List NodeId := []
  clock : UInt64 := 0
  deriving Repr, BEq, Inhabited

/-- The initial in-memory state: the provider has one directory base entry at the root path with
inode 1 and mode `0o755`; the root path is bound to `rootId`, no handles are open, and node
identifiers start at 2. -/
def empty : State :=
  let rootAttr : NodeAttr :=
    { ino := 1
      size := 0
      mode := 0x1ed
      nlink := 2
      uid := 0
      gid := 0
      mtime := 0
      mtimeNsec := 0 }
  let rootEntry : Provider.Entry :=
    { path := []
      kind := .directory
      attr := rootAttr
      openPolicy := .mode }
  { provider := { baseEntries := [rootEntry] }
    handles := {}
    dirHandles := []
    nextDirFh := 1
    nodes := [([], rootId)]
    nodeIndex := nodeIndexFromNodes {} [([], rootId)]
    nextNodeId := 2 }

/-- Replace any base entry at `entry.path` in the provider state, preserving handles, node
bindings, and directory handles. -/
def putBaseEntry (state : State) (entry : Provider.Entry) : State :=
  { state with
    provider := Provider.putBaseEntry state.provider entry
    nodeIndex := { state.nodeIndex with groupIndexComplete := false } }

/-- Replace any shadow entry at `entry.path` in the provider state, preserving handles, node
bindings, and directory handles. -/
def putShadowEntry (state : State) (entry : Provider.Entry) : State :=
  { state with
    provider := Provider.putShadowEntry state.provider entry
    nodeIndex := { state.nodeIndex with groupIndexComplete := false } }

/-- Append a remap rule to the provider state, clearing its cache entries while preserving
handles, node bindings, and directory handles. -/
def putRemap (state : State) (rule : Provider.RemapRule) : State :=
  { state with provider := Provider.addRemap state.provider rule }

/-- Replace metadata for `(scope, dir)` in the provider state, preserving handles, node bindings,
and directory handles. -/
def putMetadata (state : State) (scope : Provider.UserScope) (dir : Provider.Path)
    (metadata : Provider.Metadata) : State :=
  { state with provider := Provider.putMetadata state.provider scope dir metadata }

/-- Replace the policy override for `path` in the provider state, preserving handles, node
bindings, and directory handles. -/
def putPolicy (state : State) (path : Provider.Path) (policy : OpenPolicy) : State :=
  { state with provider := Provider.putPolicy state.provider path policy }

/-- Record that `(scope, path)` is cached at `version` in the provider state. -/
def markCached (state : State) (scope : Provider.UserScope) (path : Provider.Path)
    (version : UInt64) : State :=
  { state with provider := Provider.markCached state.provider scope path version }

/-- Remove the cache entry for `(scope, path)` from the provider state. -/
def invalidate (state : State) (scope : Provider.UserScope) (path : Provider.Path) : State :=
  { state with provider := Provider.invalidate state.provider scope path }

/-- Remove every cache entry for `scope` from the provider state. -/
def invalidateScope (state : State) (scope : Provider.UserScope) : State :=
  { state with provider := Provider.invalidateScope state.provider scope }

/-- The binding-list scan for the first-bound logical path bound to `nodeId`; the binding list
holds the newest binding first, so the oldest matching binding is the last one. -/
private def nodePathScan? (state : State) (nodeId : NodeId) : Option Provider.Path :=
  (state.nodes.reverse.find? (fun binding => binding.2 == nodeId)).map (fun binding => binding.1)

/-- The node identifier bound to `path`, from the binding index. Every binding insertion and
bulk binding change maintains the index from the binding list; a state carrying a binding list
without an index falls back to scanning that list. -/
def nodeId? (state : State) (path : Provider.Path) : Option NodeId :=
  match treeLookup comparePathList state.nodeIndex.pathMap path with
  | some nodeId => some nodeId
  | none =>
    match state.nodeIndex.pathMap with
    | .leaf =>
      (state.nodes.find? (fun binding => binding.1 == path)).map
        (fun binding => binding.2)
    | _ => none

/-- The logical path bound to `nodeId`, if any. An indexed entry is used only when the path still
resolves to `nodeId`; otherwise the binding list is scanned. -/
def nodePath? (state : State) (nodeId : NodeId) : Option Provider.Path :=
  match treeLookup compareNodeId state.nodeIndex.nodeMap nodeId with
  | some path =>
    if nodeId? state path == some nodeId then some path else nodePathScan? state nodeId
  | none => nodePathScan? state nodeId

/-- Observe whether `nodeId` has been retired: retired identifiers are never bound again and are
never allocated to another logical path. -/
def isRetiredNodeId (state : State) (nodeId : NodeId) : Bool :=
  state.retiredNodeIds.any (fun retired => retired == nodeId)

/-- Observe the installed snapshot for `scope`, if one is present. -/
def snapshotFor? (state : State) (scope : Provider.UserScope) : Option Provider.Snapshot :=
  state.snapshots.find? (fun snapshot => snapshot.scope == scope)

private def nextFreeNodeId : List NodeId → NodeId → NodeId
  | [], candidate => candidate
  | retired :: rest, candidate =>
    if retired == candidate then
      nextFreeNodeId rest (candidate + 1)
    else
      nextFreeNodeId rest candidate

/-- Bind a logical path to a stable node identifier, allocating the next identifier if the path
is not yet bound. Existing bindings are unchanged, and retired identifiers are skipped so they are
never allocated again. -/
def ensureNodeId (state : State) (path : Provider.Path) : State × NodeId :=
  match nodeId? state path with
  | some nodeId => (state, nodeId)
  | none =>
    let nodeId := nextFreeNodeId state.retiredNodeIds state.nextNodeId
    ({ state with
       nodes := (path, nodeId) :: state.nodes
       nodeIndex :=
         (nodeIndexSetIdPath (nodeIndexInsertPath state.nodeIndex path nodeId) nodeId path)
       nextNodeId := nodeId + 1 }, nodeId)

/-- Bind `path` to an existing node identifier, dropping any prior binding for that path first so
each logical path keeps at most one binding. -/
private def bindNodeId (state : State) (path : Provider.Path) (nodeId : NodeId) : State :=
  match nodeId? state path with
  | none =>
    { state with
      nodes := (path, nodeId) :: state.nodes
      nodeIndex :=
        { (nodeIndexInsertPath state.nodeIndex path nodeId) with
          nodeMap :=
            treeInsertIfAbsent compareNodeId state.nodeIndex.nodeMap nodeId path } }
  | some _ =>
    let nodes := (path, nodeId) :: state.nodes.filter (fun binding => binding.1 != path)
    let base := nodeIndexFromNodes state.nodeIndex nodes
    { state with
      nodes := nodes
      nodeIndex :=
        { (nodeIndexInsertPath base path nodeId) with
          nodeMap :=
            treeInsertIfAbsent compareNodeId base.nodeMap nodeId path } }

/-- Retire `nodeId` permanently when no live binding still uses it and it is not already retired. -/
private def retireNodeIdIfUnused (state : State) (nodeId : NodeId) : State :=
  if (nodePath? state nodeId).isSome || isRetiredNodeId state nodeId then
    state
  else
    { state with retiredNodeIds := state.retiredNodeIds ++ [nodeId] }

/-- The result of resolving a logical path for the in-memory provider: a resolved node with its
cache-miss action, a pending resolution with its required action, or no target. -/
inductive ResolveResult where
  | found (node : Node) (miss : Provider.CacheMissAction)
  | pending (miss : Provider.CacheMissAction)
  | notFound
  deriving Repr, BEq, Inhabited

private def metadataParent? (storagePath : Provider.Path) : Option Provider.Path :=
  match storagePath.reverse with
  | [] => none
  | name :: revRest =>
    if name == Provider.metadataFileName then
      some revRest.reverse
    else
      none

/-- Whether a node kind is a directory. -/
private def isDirectoryNodeKind : NodeKind → Bool
  | .directory => true
  | _ => false

/-- A comparable fingerprint of what a snapshot resolves for one logical path: either the
resolved target of a synthetic `.metadata.json` path (whose kind carries the versioned content) or
the stored entry's kind, attributes, policy, writability, symbolic-link target, extended
attributes, link group, and effective content version. A grouped target's derived nlink is
normalized out of the compared attributes so alias membership recounts keep a surviving shared
binding; a path with no resolvable target has fingerprint `none`. -/
private def pathFingerprint (snap : Provider.Snapshot) (logicalPath : Provider.Path) :
    Option (NodeKind × NodeAttr × OpenPolicy × Bool × Option ByteArray ×
      List (ByteArray × ByteArray) × Option UInt64 × Option UInt64) :=
  if !Provider.Path.isNormal logicalPath then
    none
  else
    match (Provider.Snapshot.resolve snap logicalPath).1 with
    | .found target _ =>
      let storagePath := Provider.applyRemap snap.remaps logicalPath
      let version? :=
        match metadataParent? storagePath with
        | some _ => none
        | none =>
          match (Provider.Snapshot.lookup snap logicalPath).1 with
          | some entry => some entry.effectiveVersion
          | none => none
      let attr :=
        match target.linkGroup with
        | some _ => { target.attr with nlink := 0 }
        | none => target.attr
      some (target.kind, attr, target.openPolicy, target.writable,
        target.symlinkTarget, target.xattrs, target.linkGroup, version?)
    | _ => none

/-- Resolve a logical path through a captured snapshot when one is installed, else through the
live provider state, without allocating or binding node identifiers. -/
private def resolutionAt (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (path : Provider.Path) : Provider.Resolution :=
  match snapshot? with
  | some snapshot => (Provider.Snapshot.resolve snapshot path).1
  | none => Provider.resolve state.provider scope path

/-- Find the first live binding whose resolved target carries `linkGroup`. -/
private def findLinkGroupBinding? (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (linkGroup : UInt64) : Option NodeId :=
  let rec go : List (Provider.Path × NodeId) → Option NodeId
    | [] => none
    | (path, nodeId) :: rest =>
      if state.retiredNodeIds.any (fun retired => retired == nodeId) then
        go rest
      else
        match resolutionAt state snapshot? scope path with
        | .found target _ =>
          if !isDirectoryNodeKind target.kind && target.linkGroup == some linkGroup then
            some nodeId
          else
            go rest
        | _ => go rest
  go state.nodes

/-- Whether `nodeId` is still a live shared binding for `linkGroup`: it has a live logical path
binding whose captured resolution is a non-directory target in that link group. -/
private def groupBindingValid (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (linkGroup : UInt64) (nodeId : NodeId) : Bool :=
  match nodePath? state nodeId with
  | none => false
  | some path =>
    match resolutionAt state snapshot? scope path with
    | .found target _ =>
      !isDirectoryNodeKind target.kind && target.linkGroup == some linkGroup
    | _ => false

/-- Find a live binding for `linkGroup`, consulting the cached group index first and falling back
to the binding-list scan when the cached entry is absent or stale. -/
private def findLinkGroupBindingCached (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (linkGroup : UInt64) : Option NodeId :=
  match treeLookup compareGroup state.nodeIndex.groupMap linkGroup with
  | some nodeId =>
    if groupBindingValid state snapshot? scope linkGroup nodeId then some nodeId
    else findLinkGroupBinding? state snapshot? scope linkGroup
  | none =>
    if state.nodeIndex.groupIndexComplete then none
    else findLinkGroupBinding? state snapshot? scope linkGroup

/-- Bind a logical path to the shared node identifier for `linkGroup?`: an existing path binding
is kept, otherwise an existing live binding whose resolved target carries the same link group is
reused, and otherwise a fresh identifier is allocated. The group-to-node index records the result
so later bindings of the same group do not rescan the binding list. -/
private def ensureSharedNodeId (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (path : Provider.Path)
    (linkGroup? : Option UInt64) : State × NodeId :=
  match nodeId? state path with
  | some nodeId => (state, nodeId)
  | none =>
    let allowedLinkGroup? :=
      match linkGroup? with
      | none => none
      | some linkGroup =>
        match resolutionAt state snapshot? scope path with
        | .found target _ =>
          if isDirectoryNodeKind target.kind then none else some linkGroup
        | _ => none
    match allowedLinkGroup? with
    | some linkGroup =>
      match findLinkGroupBindingCached state snapshot? scope linkGroup with
      | some nodeId =>
        let bound := bindNodeId state path nodeId
        ({ bound with
           nodeIndex := nodeIndexInsertGroup bound.nodeIndex linkGroup nodeId }, nodeId)
      | none =>
        let (fresh, nodeId) := ensureNodeId state path
        ({ fresh with
           nodeIndex := nodeIndexInsertGroup fresh.nodeIndex linkGroup nodeId }, nodeId)
    | none => ensureNodeId state path

private def baselineSnapshot (state : State) (scope : Provider.UserScope)
    (generation : UInt64) : Provider.Snapshot :=
  match snapshotFor? state scope with
  | some existing => existing
  | none => Provider.Snapshot.ofState state.provider scope generation

private def partitionBindings (oldSnap newSnap : Provider.Snapshot) :
    List (Provider.Path × NodeId) → List (Provider.Path × NodeId) × List NodeId
  | [] => ([], [])
  | (path, nodeId) :: rest =>
    let (kept, dropped) := partitionBindings oldSnap newSnap rest
    if path.isEmpty || pathFingerprint oldSnap path == pathFingerprint newSnap path then
      ((path, nodeId) :: kept, dropped)
    else
      (kept, nodeId :: dropped)

private def reconcileBindings (oldSnap newSnap : Provider.Snapshot)
    (bindings : List (Provider.Path × NodeId)) :
    List (Provider.Path × NodeId) × List NodeId :=
  let (kept, dropped) := partitionBindings oldSnap newSnap bindings
  let retired :=
    dropped.filter (fun nodeId => !kept.any (fun binding => binding.2 == nodeId))
  (kept, retired)

private def addUniqueBindings (existing : List NodeId) (added : List NodeId) : List NodeId :=
  added.foldl (fun acc nodeId =>
    if acc.any (fun present => present == nodeId) then acc else acc ++ [nodeId]) existing

/-- Atomically install `snapshot` for its scope. Bindings for unchanged surviving logical paths
keep their node identifiers; bindings for changed or removed paths are dropped, and an old node
identifier is recorded permanently retired only when no kept binding still uses it, so an
identifier shared by surviving hard links stays live and a dropped path allocates a fresh
identifier on its next found resolution. The root path's binding is preserved.
-/
def installSnapshot (state : State) (snapshot : Provider.Snapshot) : State :=
  let scope := snapshot.scope
  let oldSnap := baselineSnapshot state scope snapshot.generation
  let (nodes, retired) := reconcileBindings oldSnap snapshot state.nodes
  { state with
    nodes := nodes
    nodeIndex := nodeIndexFromNodes state.nodeIndex nodes
    retiredNodeIds := addUniqueBindings state.retiredNodeIds retired
    snapshots :=
      snapshot :: state.snapshots.filter (fun existing => existing.scope != scope) }

/-- Atomically refresh the installed snapshot for `scope` against `desired`, install it, and make
`desired` the live provider state. When no snapshot is installed for `scope`, the desired state is
installed as a generation-zero snapshot. Reconciliation with the existing logical-path bindings
follows `installSnapshot`. Returns the next state and the provider refresh report. -/
def refreshSnapshot (state : State) (scope : Provider.UserScope)
    (desired : Provider.State) : State × Provider.RefreshReport :=
  match snapshotFor? state scope with
  | some current =>
    let (next, report) := Provider.Snapshot.refresh current desired
    let refreshed := installSnapshot state next
    ({ refreshed with provider := desired }, report)
  | none =>
    let snapshot := Provider.Snapshot.ofState desired scope 0
    let installed := installSnapshot state snapshot
    ({ installed with provider := desired }, { generation := snapshot.generation })

private def resolveSnapshotResult (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (path : Provider.Path)
    (result : Provider.Resolution) : State × ResolveResult :=
  match result with
  | .found target miss =>
    let (state', nodeId) :=
      ensureSharedNodeId state snapshot? scope path target.linkGroup
    let node : Node :=
      { id := nodeId
        kind := target.kind
        attr := target.attr
        openPolicy := target.openPolicy
        writable := target.writable
        symlinkTarget := target.symlinkTarget }
    (state', .found node miss)
  | .pending miss => (state, .pending miss)
  | .notFound => (state, .notFound)

private def resolveNodeWithSnapshot (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (path : Provider.Path) : State × ResolveResult :=
  match snapshot? with
  | some snapshot =>
    resolveSnapshotResult state (some snapshot) scope path
      (Provider.Snapshot.resolve snapshot path).1
  | none =>
    resolveSnapshotResult state none scope path
      (Provider.resolve state.provider scope path)

/-- Resolve a logical path for a user scope using the installed snapshot for that scope when one
is present, else the static provider state, allocating or reusing the stable node identifier on a
found target. Pending and not-found resolutions allocate no node identifier. -/
def resolveNode (state : State) (scope : Provider.UserScope) (path : Provider.Path) :
    State × ResolveResult :=
  resolveNodeWithSnapshot state (snapshotFor? state scope) scope path

/-- Resolve a logical path against the live provider state, ignoring any installed snapshot. -/
private def resolveLiveNode (state : State) (scope : Provider.UserScope) (path : Provider.Path) :
    State × ResolveResult :=
  resolveSnapshotResult state none scope path
    (Provider.resolve state.provider scope path)

/-- The result of opening a logical path: the next state, the authorization outcome, the
cache-miss action, and the granted file handle value when the open succeeded. -/
structure OpenResult where
  state : State
  outcome : OpenOutcome
  miss : Provider.CacheMissAction
  fh : Option UInt64
  deriving Repr, BEq, Inhabited

/-- Open a logical path for a scope against an already captured snapshot (or the static provider
state when none is installed), pinning the resulting handle through the projection handle table.
-/
private def openPathWithSnapshot (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (cred : Credential) (path : Provider.Path) : OpenResult :=
  match resolveNodeWithSnapshot state snapshot? scope path with
  | (state', .found node miss) =>
    let priorNextFh := state'.handles.nextFh
    let (handles', outcome) := HandleTable.openNode state'.handles node cred
    let state'' := { state' with handles := handles' }
    let fh :=
      match outcome with
      | .denied _ => none
      | .passthrough _ => some priorNextFh
      | .virtual _ => some priorNextFh
      | .writable _ _ => some priorNextFh
    { state := state''
      outcome := outcome
      miss := miss
      fh := fh }
  | (state', .pending miss) =>
    { state := state'
      outcome := .denied .noent
      miss := miss
      fh := none }
  | (state', .notFound) =>
    { state := state'
      outcome := .denied .noent
      miss := .none
      fh := none }

/-- Open a logical path with a credential. The path is resolved freshly on every call through the
scope's installed snapshot when present, else the static provider state, and the resolved node's
current open policy is evaluated against the supplied credential through the projection handle
table. A denied, pending, or missing path grants no file handle and leaves the next handle value
unchanged. -/
def openPath (state : State) (scope : Provider.UserScope) (cred : Credential)
    (path : Provider.Path) : OpenResult :=
  openPathWithSnapshot state (snapshotFor? state scope) scope cred path

private def kindTypeBits (node : Node) : UInt32 :=
  if node.symlinkTarget.isSome then
    0xA000
  else
    match node.kind with
    | .directory => 0x4000
    | .backing _ => 0x8000
    | .virtual _ => 0x8000

/-- Project a projection node into a wire attribute: inode is the node identifier, the file type
bits encode directory, regular file, or symbolic link, and validity/timeout fields not carried by
the model are zero. -/
def wireAttr (node : Node) : Attr :=
  { ino := node.id
    size := node.attr.size
    blocks := 0
    atime := node.attr.atime
    mtime := node.attr.mtime
    ctime := node.attr.ctime
    atimensec := node.attr.atimeNsec
    mtimensec := node.attr.mtimeNsec
    ctimensec := node.attr.ctimeNsec
    mode := node.attr.mode ||| kindTypeBits node
    nlink := node.attr.nlink
    uid := node.attr.uid
    gid := node.attr.gid
    rdev := 0
    blksize := 4096
    flags := 0 }

private def permBit (attr : NodeAttr) (cred : Credential)
    (owner group other : UInt32) : UInt32 :=
  if cred.uid == attr.uid then
    owner
  else if cred.gid == attr.gid then
    group
  else
    other

private def readBit (attr : NodeAttr) (cred : Credential) : UInt32 :=
  permBit attr cred 0x100 0x20 0x4

private def execBit (attr : NodeAttr) (cred : Credential) : UInt32 :=
  permBit attr cred 0x40 0x8 0x1

private def writeBit (attr : NodeAttr) (cred : Credential) : UInt32 :=
  permBit attr cred 0x80 0x10 0x2

private def authorizeDirectory (policy : OpenPolicy) (attr : NodeAttr)
    (cred : Credential) : Except Errno Unit :=
  match policy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    if (attr.mode &&& readBit attr cred) != 0 then
      .ok ()
    else
      .error .acces

/-- Authorize write permission against a policy and the owner/group/other write bit: an explicit
deny returns its error, `.allow` permits, and `.mode` requires the selected write bit. -/
private def authorizeWrite (policy : OpenPolicy) (attr : NodeAttr)
    (cred : Credential) : Except Errno Unit :=
  match policy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    if (attr.mode &&& writeBit attr cred) != 0 then
      .ok ()
    else
      .error .acces

/-- Authorize read permission against a policy and the owner/group/other read bit: an explicit
deny returns its error, `.allow` permits, and `.mode` requires the selected read bit. -/
private def authorizeRead (policy : OpenPolicy) (attr : NodeAttr)
    (cred : Credential) : Except Errno Unit :=
  match policy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    if (attr.mode &&& readBit attr cred) != 0 then
      .ok ()
    else
      .error .acces

/-- Validate an extended-attribute name: non-empty and free of NUL bytes, at most 255 bytes
long. Empty or NUL-carrying names are `EINVAL`; over-long names are `ENAMETOOLONG`. -/
private def validateXattrName (name : ByteArray) : Except Errno Unit :=
  if name.size == 0 || name.toList.any (fun byte => byte == 0) then
    .error .inval
  else if name.size > 255 then
    .error .nametoolong
  else
    .ok ()

/-- Authorize a namespace mutation of a directory: the node must be writable first (a
non-writable node refuses with `EROFS`), then the policy is evaluated (`.deny errno` returns its
error, `.allow` bypasses the mode bits), and `.mode` requires both the selected write bit and the
selected execute bit. -/
private def authorizeDirectoryMutation (writable : Bool) (policy : OpenPolicy)
    (attr : NodeAttr) (cred : Credential) : Except Errno Unit :=
  if !writable then
    .error .rofs
  else
    match policy with
    | .allow => .ok ()
    | .deny errno => .error errno
    | .mode =>
      if (attr.mode &&& writeBit attr cred) != 0 &&
          (attr.mode &&& execBit attr cred) != 0 then
        .ok ()
      else
        .error .acces

/-- Validate a namespace mutation name: valid UTF-8, non-empty, neither `.` nor `..`, no slash,
and at most 255 bytes. Malformed syntax is `EINVAL`; an over-long name is `ENAMETOOLONG`. -/
private def decodeMutationName (name : ByteArray) : Except Errno String :=
  match String.fromUTF8? name with
  | none => .error .inval
  | some decoded =>
    if decoded == "" || decoded == "." || decoded == ".." ||
        decoded.toList.any (fun c => c == '/') then
      .error .inval
    else if name.size > 255 then
      .error .nametoolong
    else
      .ok decoded

/-- Resolve a request header nodeid to its logical path and effective target, requiring the
target to be a directory. Uses the installed snapshot for the request's scope when one is
present, else the live provider state. -/
private def resolveDirectoryParent (state : State) (scope : Provider.UserScope)
    (nodeid : UInt64) : Except Errno (Provider.Path × Provider.ResolvedTarget) :=
  match nodePath? state nodeid with
  | none => .error .noent
  | some path =>
    match resolutionAt state (snapshotFor? state scope) scope path with
    | .found target _ =>
      if isDirectoryNodeKind target.kind then
        .ok (path, target)
      else
        .error .notdir
    | .pending _ => .error .noent
    | .notFound => .error .noent

/-- Bind a logical path to a fresh node identifier, clearing any stale binding at that path so an
identifier is never reused for a new entry. -/
private def allocateFreshNodeId (state : State) (path : Provider.Path) : State × NodeId :=
  let nodes := state.nodes.filter (fun binding => binding.1 != path)
  let cleared :=
    { state with nodes := nodes, nodeIndex := nodeIndexFromNodes state.nodeIndex nodes }
  ensureNodeId cleared path

/-- Whether the provider stores any entry strictly below `pre` in the base or shadow lists.
Synthetic metadata is not stored and does not count. -/
private def hasStoredDescendant (state : State) (pre : Provider.Path) : Bool :=
  let below (entry : Provider.Entry) : Bool :=
    Provider.Path.isPrefix pre entry.path && entry.path != pre
  state.provider.baseEntries.any below || state.provider.shadowEntries.any below

/-- Rebind logical node identities for a moved subtree: every binding at or below `oldPrefix`
moves to the corresponding path under `newPrefix`, and any binding at or below `newPrefix`
belonging to a replaced target is dropped. -/
private def rebindMovedSubtree (state : State) (oldPrefix newPrefix : Provider.Path) : State :=
  let rewrite (binding : Provider.Path × NodeId) : Option (Provider.Path × NodeId) :=
    if Provider.Path.isPrefix oldPrefix binding.1 then
      some (newPrefix ++ binding.1.drop oldPrefix.length, binding.2)
    else if Provider.Path.isPrefix newPrefix binding.1 then
      none
    else
      some binding
  let nodes := state.nodes.filterMap rewrite
  { state with nodes := nodes, nodeIndex := nodeIndexFromNodes state.nodeIndex nodes }

private def nodeFromEntry (nodeId : NodeId) (entry : Provider.Entry) : Node :=
  { id := nodeId
    kind := entry.kind
    attr := entry.attr
    openPolicy := entry.openPolicy
    writable := entry.writable
    symlinkTarget := entry.symlinkTarget }

private def entryOutOf (node : Node) : EntryOut :=
  { nodeid := node.id
    generation := 0
    entryValid := 0
    attrValid := 0
    entryValidNsec := 0
    attrValidNsec := 0
    attr := wireAttr node }

/-- `FUSE_FSYNC_FDATASYNC` from `<linux/fuse.h>`: the only fsync flag bit accepted besides `0`. -/
private def fsyncDataSyncFlag : UInt32 := 1

/-- `FALLOC_FL_KEEP_SIZE`, `FALLOC_FL_PUNCH_HOLE`, and `FALLOC_FL_ZERO_RANGE` from
`<linux/falloc.h>`. -/
private def fallocKeepSize : UInt32 := 1
private def fallocPunchHole : UInt32 := 2
private def fallocZeroRange : UInt32 := 16

/-- Validate a FALLOCATE mode: bits outside the modeled set are `EOPNOTSUPP`; `PUNCH_HOLE`
without `KEEP_SIZE` is `EINVAL`; the combination of `PUNCH_HOLE` and `ZERO_RANGE` is
`EOPNOTSUPP`; the remaining modes are the accepted allocate, keep-size, punch-hole, zero-range,
and keep-size zero-range forms. -/
private def validateFallocateMode (mode : UInt32) : Except Errno Unit :=
  if (mode &&& 0xffffffec) != 0 then
    .error .notsupp
  else if (mode &&& fallocPunchHole) != 0 && (mode &&& fallocKeepSize) == 0 then
    .error .inval
  else if (mode &&& fallocPunchHole) != 0 && (mode &&& fallocZeroRange) != 0 then
    .error .notsupp
  else
    .ok ()

/-- Bounds of a signed 64-bit integer, used to detect `SEEK_END` overflow. -/
private def int64Min : Int := -9223372036854775808
private def int64Max : Int := 9223372036854775807

private def setattrSupportedMask : UInt32 :=
  fattrSize ||| fattrAtime ||| fattrMtime ||| fattrCtime ||| fattrAtimeNow |||
    fattrMtimeNow ||| fattrFh

private def setattrTimeMask : UInt32 :=
  fattrAtime ||| fattrMtime ||| fattrCtime ||| fattrAtimeNow ||| fattrMtimeNow

/-- Authorize a timestamp-only SETATTR: an explicit deny returns its error, `.allow` permits, and
`.mode` requires the caller to be the owner or root. -/
private def authorizeTimestamp (node : Node) (cred : Credential) : Except Errno Unit :=
  match node.openPolicy with
  | .deny errno => .error errno
  | .allow => .ok ()
  | .mode =>
    if cred.uid == node.attr.uid || cred.uid == 0 then
      .ok ()
    else
      .error .perm

private def applySetattrTimes (attr : NodeAttr) (sa : SetattrIn) (valid : UInt32)
    (now : UInt64) : NodeAttr :=
  let attr :=
    if (valid &&& fattrAtime) != 0 then
      { attr with atime := sa.atime, atimeNsec := sa.atimensec }
    else if (valid &&& fattrAtimeNow) != 0 then
      { attr with atime := now, atimeNsec := 0 }
    else
      attr
  let attr :=
    if (valid &&& fattrMtime) != 0 then
      { attr with mtime := sa.mtime, mtimeNsec := sa.mtimensec }
    else if (valid &&& fattrMtimeNow) != 0 then
      { attr with mtime := now, mtimeNsec := 0 }
    else
      attr
  if (valid &&& fattrCtime) != 0 then
    { attr with ctime := sa.ctime, ctimeNsec := sa.ctimensec }
  else
    attr

private def setattrReply : Node → Reply := fun node =>
  .attr
    { attrValid := 0
      attrValidNsec := 0
      dummy := 0
      attr := wireAttr node }

private def handleSetattr (state : State) (scope : Provider.UserScope)
    (cred : Credential) (nodeid : UInt64) (sa : SetattrIn) : State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    match resolveLiveNode state scope path with
    | (state1, .found node _) =>
      let valid := sa.valid
      let handleCheck : Except Errno Unit :=
        if (valid &&& fattrFh) != 0 && sa.fh != 0 then
          match state1.handles.findHandle? sa.fh with
          | none => .error .badf
          | some handle =>
            if handle.nodeId == node.id then .ok () else .error .inval
        else
          .ok ()
      match handleCheck with
      | .error errno => (state1, .error errno)
      | .ok () =>
        if (valid &&& setattrSupportedMask) != valid then
          (state1, .error .notsupp)
        else if ((valid &&& fattrAtime) != 0 && (valid &&& fattrAtimeNow) != 0) ||
            ((valid &&& fattrMtime) != 0 && (valid &&& fattrMtimeNow) != 0) then
          (state1, .error .inval)
        else
          let hasSize := (valid &&& fattrSize) != 0
          let hasTime := (valid &&& setattrTimeMask) != 0
          let sizeChangesContent :=
            match node.kind with
            | .virtual content => hasSize && sa.size != content.size
            | _ => false
          let sizeAuth : Except Errno Unit :=
            if !hasSize then
              .ok ()
            else
              match node.kind with
              | .directory => .error .isdir
              | .backing _ => .error .rofs
              | .virtual _ =>
                if !node.writable then
                  .error .rofs
                else
                  authorizeWrite node.openPolicy node.attr cred
          match sizeAuth with
          | .error errno => (state1, .error errno)
          | .ok () =>
            let timeAuth : Except Errno Unit :=
              if sizeChangesContent || !hasTime then
                .ok ()
              else
                authorizeTimestamp node cred
            match timeAuth with
            | .error errno => (state1, .error errno)
            | .ok () =>
              if !hasSize && !hasTime then
                (state1, .ok (setattrReply node))
              else
                let storagePath := Provider.applyRemap state1.provider.remaps path
                match Provider.findEntry? state1.provider storagePath with
                | none => (state1, .error .rofs)
                | some entry =>
                  match entry.kind with
                  | .virtual content =>
                    let sizeChanged := hasSize && sa.size != content.size
                    if hasSize && !sizeChanged && !hasTime then
                      (state1, .ok (setattrReply node))
                    else
                      let now := state1.clock + 1
                      let contentOpt : Option VirtualContent :=
                        if sizeChanged then
                          some (content.truncated sa.size)
                        else
                          none
                      let attrStage : NodeAttr :=
                        if sizeChanged then
                          { entry.attr with
                            size := sa.size
                            mtime := now
                            ctime := now
                            mtimeNsec := 0
                            ctimeNsec := 0 }
                        else
                          entry.attr
                      let attrFinal :=
                        if hasTime then
                          applySetattrTimes attrStage sa valid now
                        else
                          attrStage
                      let contentFinal : VirtualContent :=
                        match contentOpt with
                        | some content' => content'
                        | none => content
                      if contentFinal == content && attrFinal == entry.attr then
                        (state1, .ok (setattrReply node))
                      else
                        let kind' :=
                          match contentOpt with
                          | some content' => NodeKind.virtual content'
                          | none => entry.kind
                        let entry' := { entry with kind := kind', attr := attrFinal }
                        let provider' :=
                          match entry.linkGroup with
                          | some linkGroup =>
                            Provider.updateLinkGroup state1.provider linkGroup
                              (fun existing =>
                                { existing with kind := kind', attr := attrFinal })
                          | none => Provider.updateEntry state1.provider entry'
                        let state2 :=
                          { state1 with provider := provider', clock := now }
                        let node' := { node with kind := kind', attr := attrFinal }
                        (state2, .ok (setattrReply node'))
                  | _ =>
                    if hasSize then
                      (state1, .error .rofs)
                    else
                      let now := state1.clock + 1
                      let attrFinal := applySetattrTimes entry.attr sa valid now
                      if attrFinal == entry.attr then
                        (state1, .ok (setattrReply node))
                      else
                        let entry' := { entry with attr := attrFinal }
                        let provider' :=
                          match entry.linkGroup with
                          | some linkGroup =>
                            Provider.updateLinkGroup state1.provider linkGroup
                              (fun existing =>
                                { existing with attr := attrFinal })
                          | none => Provider.updateEntry state1.provider entry'
                        let state2 :=
                          { state1 with provider := provider', clock := now }
                        let node' := { node with attr := attrFinal }
                        (state2, .ok (setattrReply node'))
    | (state1, .pending _) => (state1, .error .noent)
    | (state1, .notFound) => (state1, .error .noent)

private def writeIntentOpen (state : State) (scope : Provider.UserScope)
    (cred : Credential) (nodeid : UInt64) (flags : UInt32) :
    State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    match Provider.resolve state.provider scope path with
    | .notFound => (state, .error .noent)
    | .pending _ => (state, .error .noent)
    | .found target _ =>
      let append := (flags &&& 0x400) != 0
      let truncate := (flags &&& 0x200) != 0
      let pendingNodeId :=
        match nodeId? state path with
        | some id => id
        | none => state.nextNodeId
      let node : Node :=
        { id := pendingNodeId
          kind := target.kind
          attr := target.attr
          openPolicy := target.openPolicy
          writable := target.writable
          symlinkTarget := target.symlinkTarget }
      let priorNextFh := state.handles.nextFh
      let (handles', outcome) :=
        HandleTable.openNodeWritable state.handles node cred truncate append
      match outcome with
      | .denied errno => (state, .error errno)
      | .writable content' _ =>
        let (state0, boundId) := ensureNodeId state path
        let state1 :=
          match target.linkGroup with
          | some linkGroup =>
            if isDirectoryNodeKind target.kind then state0
            else
              { state0 with
                nodeIndex :=
                  nodeIndexInsertGroup state0.nodeIndex linkGroup boundId }
          | none => state0
        let state2 := { state1 with handles := handles' }
        let state3 :=
          if truncate then
            let newClock := state2.clock + 1
            let storagePath := Provider.applyRemap state2.provider.remaps path
            match Provider.findEntry? state2.provider storagePath with
            | some entry =>
              let attr' :=
                { entry.attr with
                  size := content'.size
                  mtime := newClock
                  ctime := newClock
                  mtimeNsec := 0
                  ctimeNsec := 0 }
              let entry' := { entry with kind := .virtual content', attr := attr' }
              let provider' :=
                match entry.linkGroup with
                | some linkGroup =>
                  Provider.updateLinkGroup state2.provider linkGroup
                    (fun existing =>
                      { existing with kind := .virtual content', attr := attr' })
                | none => Provider.updateEntry state2.provider entry'
              { state2 with
                provider := provider'
                clock := newClock }
            | none => state2
          else state2
        (state3, .ok (.open { fh := priorNextFh, openFlags := 0, backingId := 0 }))
      | _ => (state, .error .inval)

private def handleCreate (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (create : CreateIn) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .exist)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | some _ => (state, .error .exist)
          | none =>
            let newClock := state.clock + 1
            let (state1, nodeId) := allocateFreshNodeId state childPath
            let mode := (create.mode &&& 0o7777) &&& ~~~create.umask
            let content : VirtualContent :=
              { version := 1, data := ByteArray.mk #[] }
            let attr : NodeAttr :=
              { ino := nodeId
                size := 0
                mode := mode
                nlink := 1
                uid := header.uid
                gid := header.gid
                mtime := newClock
                mtimeNsec := 0
                atime := newClock
                atimeNsec := 0
                ctime := newClock
                ctimeNsec := 0 }
            let entry : Provider.Entry :=
              { path := storagePath
                kind := .virtual content
                attr := attr
                openPolicy := .mode
                writable := true }
            let provider' := Provider.createEntry state1.provider entry
            let writeIntent := isWriteIntentOpen create.flags
            let append := (create.flags &&& 0x400) != 0
            let payload : HandlePayload :=
              if writeIntent then
                .writableVirtual append
              else
                .virtual content
            let fh := state1.handles.nextFh
            let handle : Handle := { fh := fh, nodeId := nodeId, payload := payload }
            let handles' :=
              { state1.handles with
                nextFh := state1.handles.nextFh + 1
                handles := state1.handles.handles ++ [handle] }
            let state2 :=
              { state1 with
                provider := provider'
                handles := handles'
                clock := newClock }
            let node := nodeFromEntry nodeId entry
            (state2, .ok (.create (entryOutOf node)
              { fh := fh, openFlags := 0, backingId := 0 }))

private def handleMkdir (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (mkdir : MkdirIn) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .exist)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | some _ => (state, .error .exist)
          | none =>
            let newClock := state.clock + 1
            let (state1, nodeId) := allocateFreshNodeId state childPath
            let mode := (mkdir.mode &&& 0o7777) &&& ~~~mkdir.umask
            let attr : NodeAttr :=
              { ino := nodeId
                size := 0
                mode := mode
                nlink := 2
                uid := header.uid
                gid := header.gid
                mtime := newClock
                mtimeNsec := 0
                atime := newClock
                atimeNsec := 0
                ctime := newClock
                ctimeNsec := 0 }
            let entry : Provider.Entry :=
              { path := storagePath
                kind := .directory
                attr := attr
                openPolicy := .mode
                writable := true }
            let provider' := Provider.createEntry state1.provider entry
            let state2 :=
              { state1 with provider := provider', clock := newClock }
            let node := nodeFromEntry nodeId entry
            (state2, .ok (.entry (entryOutOf node)))

/-- Whether any effective stored entry in `provider` belongs to `linkGroup`. -/
private def hasGroupMember (provider : Provider.State) (linkGroup : UInt64) : Bool :=
  let shadowPaths := provider.shadowEntries.map (fun entry => entry.path)
  provider.shadowEntries.any (fun entry =>
    entry.linkGroup == some linkGroup && !isDirectoryNodeKind entry.kind) ||
    provider.baseEntries.any (fun entry =>
      entry.linkGroup == some linkGroup && !isDirectoryNodeKind entry.kind &&
        !shadowPaths.any (fun path => path == entry.path))

private def handleUnlink (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .rofs)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | none => (state, .error .noent)
          | some entry =>
            if isDirectoryNodeKind entry.kind then
              (state, .error .isdir)
            else
              match entry.linkGroup with
              | none =>
                let provider' := Provider.removeEntry state.provider storagePath
                ({ state with provider := provider' }, .ok .empty)
              | some linkGroup =>
                let removedNodeId? := nodeId? state childPath
                let provider1 := Provider.removeEntry state.provider storagePath
                let remainingNodes :=
                  state.nodes.filter (fun binding => binding.1 != childPath)
                let state1 :=
                  { state with
                    provider := provider1
                    nodes := remainingNodes
                    nodeIndex :=
                      nodeIndexFromNodes state.nodeIndex remainingNodes }
                if hasGroupMember provider1 linkGroup then
                  let newClock := state1.clock + 1
                  let provider2 :=
                    Provider.updateLinkGroup provider1 linkGroup (fun member =>
                      { member with
                        attr :=
                          { member.attr with
                            nlink := member.attr.nlink - 1
                            ctime := newClock
                            ctimeNsec := 0 } })
                  ({ state1 with provider := provider2, clock := newClock }, .ok .empty)
                else
                  let state2 :=
                    match removedNodeId? with
                    | some nodeId => retireNodeIdIfUnused state1 nodeId
                    | none => retireNodeIdIfUnused state1 linkGroup
                  (state2, .ok .empty)

private def handleRmdir (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .rofs)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | none => (state, .error .noent)
          | some entry =>
            if !isDirectoryNodeKind entry.kind then
              (state, .error .notdir)
            else if storagePath == [] then
              (state, .error .busy)
            else if hasStoredDescendant state storagePath then
              (state, .error .notempty)
            else
              let provider' := Provider.removeSubtree state.provider storagePath
              ({ state with provider := provider' }, .ok .empty)

private def handleRename (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (newdir : UInt64) (flags : UInt32)
    (oldNameBytes newNameBytes : ByteArray) : State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (oldParentPath, oldParentTarget) =>
    match resolveDirectoryParent state scope newdir with
    | .error errno => (state, .error errno)
    | .ok (newParentPath, newParentTarget) =>
      match authorizeDirectoryMutation oldParentTarget.writable oldParentTarget.openPolicy
          oldParentTarget.attr cred with
      | .error errno => (state, .error errno)
      | .ok () =>
        match authorizeDirectoryMutation newParentTarget.writable newParentTarget.openPolicy
            newParentTarget.attr cred with
        | .error errno => (state, .error errno)
        | .ok () =>
          match decodeMutationName oldNameBytes with
          | .error errno => (state, .error errno)
          | .ok oldName =>
            match decodeMutationName newNameBytes with
            | .error errno => (state, .error errno)
            | .ok newName =>
              if oldName == Provider.metadataFileName ||
                  newName == Provider.metadataFileName then
                (state, .error .rofs)
              else
                let oldLogical := oldParentPath ++ [oldName]
                let newLogical := newParentPath ++ [newName]
                let oldStorage := Provider.applyRemap state.provider.remaps oldLogical
                let newStorage := Provider.applyRemap state.provider.remaps newLogical
                match Provider.findEntry? state.provider oldStorage with
                | none => (state, .error .noent)
                | some oldEntry =>
                  if oldStorage == [] || newStorage == [] then
                    (state, .error .busy)
                  else if oldStorage == newStorage then
                    (state, .ok .empty)
                  else if (flags &&& ~~~renameNoreplace) != 0 then
                    (state, .error .notsupp)
                  else
                    let oldIsDir := isDirectoryNodeKind oldEntry.kind
                    let intoOwnDescendant :=
                      oldIsDir && Provider.Path.isPrefix oldStorage newStorage &&
                        oldStorage != newStorage
                    if intoOwnDescendant then
                      (state, .error .inval)
                    else
                      match Provider.findEntry? state.provider newStorage with
                      | none =>
                        let provider1 :=
                          Provider.movePath state.provider oldStorage newStorage
                        let state2 := rebindMovedSubtree
                          { state with provider := provider1 } oldLogical newLogical
                        (state2, .ok .empty)
                      | some targetEntry =>
                        let targetIsDir := isDirectoryNodeKind targetEntry.kind
                        if (flags &&& renameNoreplace) != 0 then
                          (state, .error .exist)
                        else if oldIsDir && !targetIsDir then
                          (state, .error .notdir)
                        else if !oldIsDir && targetIsDir then
                          (state, .error .isdir)
                        else if targetIsDir && hasStoredDescendant state newStorage then
                          (state, .error .notempty)
                        else
                          let targetNodeId? := nodeId? state newLogical
                          let providerBase :=
                            if targetIsDir then
                              Provider.removeSubtree state.provider newStorage
                            else
                              Provider.removeEntry state.provider newStorage
                          match (if isDirectoryNodeKind targetEntry.kind then none
                              else targetEntry.linkGroup) with
                          | some targetGroup =>
                            if hasGroupMember providerBase targetGroup then
                              let newClock := state.clock + 1
                              let providerAdjusted :=
                                Provider.updateLinkGroup providerBase targetGroup
                                  (fun member =>
                                    { member with
                                      attr :=
                                        { member.attr with
                                          nlink := member.attr.nlink - 1
                                          ctime := newClock
                                          ctimeNsec := 0 } })
                              let provider2 :=
                                Provider.movePath providerAdjusted oldStorage newStorage
                              let state2 := rebindMovedSubtree
                                { state with provider := provider2, clock := newClock }
                                oldLogical newLogical
                              (state2, .ok .empty)
                            else
                              let provider2 :=
                                Provider.movePath providerBase oldStorage newStorage
                              let state2 := rebindMovedSubtree
                                { state with provider := provider2 } oldLogical newLogical
                              let state3 :=
                                match targetNodeId? with
                                | some nodeId => retireNodeIdIfUnused state2 nodeId
                                | none => retireNodeIdIfUnused state2 targetGroup
                              (state3, .ok .empty)
                          | none =>
                            let provider2 :=
                              Provider.movePath providerBase oldStorage newStorage
                            let state2 := rebindMovedSubtree
                              { state with provider := provider2 } oldLogical newLogical
                            (state2, .ok .empty)

/-- Create a symbolic link under the request's parent directory. The parent directory is
resolved and authorized for mutation, the child name is validated, the synthetic metadata name
and any existing storage child are refused with `EEXIST`, and the link target bytes must be
non-empty (else `EINVAL`) and at most 4095 bytes (else `ENAMETOOLONG`). The created entry is a
non-writable virtual node with empty content, storing the target bytes, size equal to the target
length, mode `0o777`, caller ownership, and the advanced logical clock on `mtime`, `atime`, and
`ctime`; the logical path is bound to a fresh node identifier and the reply carries the new
entry with `S_IFLNK` wire type bits. A refusal leaves state unchanged. -/
private def handleSymlink (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (name target : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .exist)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | some _ => (state, .error .exist)
          | none =>
            if target.size == 0 then
              (state, .error .inval)
            else if target.size > 4095 then
              (state, .error .nametoolong)
            else
              let newClock := state.clock + 1
              let (state1, nodeId) := allocateFreshNodeId state childPath
              let content : VirtualContent :=
                { version := 1, data := ByteArray.mk #[] }
              let attr : NodeAttr :=
                { ino := nodeId
                  size := UInt64.ofNat target.size
                  mode := 0o777
                  nlink := 1
                  uid := header.uid
                  gid := header.gid
                  mtime := newClock
                  mtimeNsec := 0
                  atime := newClock
                  atimeNsec := 0
                  ctime := newClock
                  ctimeNsec := 0 }
              let entry : Provider.Entry :=
                { path := storagePath
                  kind := .virtual content
                  attr := attr
                  openPolicy := .mode
                  writable := false
                  symlinkTarget := some target }
              let provider' := Provider.createEntry state1.provider entry
              let state2 :=
                { state1 with provider := provider', clock := newClock }
              let node := nodeFromEntry nodeId entry
              (state2, .ok (.entry (entryOutOf node)))

/-- Resolve a path for an extended-attribute read through the captured snapshot when one is
installed, else the live provider. `none` means the path is unbound, pending, or not found;
`some (target, none)` is the synthetic `.metadata.json` target (no stored attributes); `some
(target, some xattrs)` carries the effective stored entry's extended attributes. -/
private def xattrReadView (state : State) (scope : Provider.UserScope)
    (snapshot? : Option Provider.Snapshot) (path : Provider.Path) :
    Option (Provider.ResolvedTarget × Option (List (ByteArray × ByteArray))) :=
  match snapshot? with
  | some snapshot =>
    match (Provider.Snapshot.resolve snapshot path).1 with
    | .found target _ =>
      if Provider.Snapshot.isMetadataTarget snapshot path then
        some (target, none)
      else
        some (target, (Provider.Snapshot.lookup snapshot path).1.map
          (fun entry => entry.xattrs))
    | _ => none
  | none =>
    match Provider.resolve state.provider scope path with
    | .found target _ =>
      if Provider.isMetadataTarget state.provider path then
        some (target, none)
      else
        let storagePath := Provider.applyRemap state.provider.remaps path
        some (target, (Provider.findEntry? state.provider storagePath).map
          (fun entry => entry.xattrs))
    | _ => none

/-- Set one extended attribute on the live stored entry bound to the request's node identifier
(or refuse the synthetic `.metadata.json` target with `EROFS`). The entry must be writable and
authorize write access under its effective live policy; the declared value size must match the
value, non-zero `setxattrFlags` hints are unsupported, flags must be `0`/`XATTR_CREATE`/
`XATTR_REPLACE`, and the name is validated. With `XATTR_CREATE` an existing name is `EEXIST`;
with `XATTR_REPLACE` an absent name is `ENODATA`. On success the value is stored across the link
group with `ctime` stamped at the advanced logical clock and `mtime`, content, and version
unchanged; a refusal leaves state unchanged. -/
private def handleSetxattr (state : State) (scope : Provider.UserScope)
    (cred : Credential) (nodeid : UInt64) (setxattr : SetxattrIn)
    (name value : ByteArray) : State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    if Provider.isMetadataTarget state.provider path then
      (state, .error .rofs)
    else
      let storagePath := Provider.applyRemap state.provider.remaps path
      match Provider.findEntry? state.provider storagePath with
      | none => (state, .error .noent)
      | some entry =>
        if !entry.writable then
          (state, .error .rofs)
        else
          let policy :=
            match Provider.resolve state.provider scope path with
            | .found target _ => target.openPolicy
            | _ => entry.openPolicy
          match authorizeWrite policy entry.attr cred with
          | .error errno => (state, .error errno)
          | .ok () =>
            if setxattr.size.toNat != value.size then
              (state, .error .inval)
            else if setxattr.setxattrFlags != 0 then
              (state, .error .notsupp)
            else if setxattr.flags != 0 && setxattr.flags != 1 && setxattr.flags != 2 then
              (state, .error .inval)
            else
              match validateXattrName name with
              | .error errno => (state, .error errno)
              | .ok () =>
                let existing := Provider.xattrLookup? entry.xattrs name
                if setxattr.flags == 1 && existing.isSome then
                  (state, .error .exist)
                else if setxattr.flags == 2 && existing.isNone then
                  (state, .error .nodata)
                else
                  let newClock := state.clock + 1
                  let provider' :=
                    match entry.linkGroup with
                    | some linkGroup =>
                      Provider.updateLinkGroup state.provider linkGroup
                        (fun member =>
                          { member with
                            attr :=
                              { member.attr with ctime := newClock, ctimeNsec := 0 }
                            xattrs := Provider.xattrSet member.xattrs name value })
                    | none =>
                      Provider.updateEntry state.provider
                        { entry with
                          attr := { entry.attr with ctime := newClock, ctimeNsec := 0 }
                          xattrs := Provider.xattrSet entry.xattrs name value }
                  ({ state with provider := provider', clock := newClock }, .ok .empty)

/-- Remove one extended attribute from the live stored entry bound to the request's node
identifier. Resolution, synthetic `.metadata.json` refusal (`EROFS`), write authorization, and
name validation match `SETXATTR`; an absent stored entry or absent attribute name is `ENODATA`.
On success the name is removed across the link group with `ctime` stamped at the advanced logical
clock and `mtime`, content, and version unchanged; a refusal leaves state unchanged. -/
private def handleRemovexattr (state : State) (scope : Provider.UserScope)
    (cred : Credential) (nodeid : UInt64) (name : ByteArray) :
    State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    if Provider.isMetadataTarget state.provider path then
      (state, .error .rofs)
    else
      let storagePath := Provider.applyRemap state.provider.remaps path
      match Provider.findEntry? state.provider storagePath with
      | none => (state, .error .nodata)
      | some entry =>
        if !entry.writable then
          (state, .error .rofs)
        else
          let policy :=
            match Provider.resolve state.provider scope path with
            | .found target _ => target.openPolicy
            | _ => entry.openPolicy
          match authorizeWrite policy entry.attr cred with
          | .error errno => (state, .error errno)
          | .ok () =>
            match validateXattrName name with
            | .error errno => (state, .error errno)
            | .ok () =>
              match Provider.xattrLookup? entry.xattrs name with
              | none => (state, .error .nodata)
              | some _ =>
                let newClock := state.clock + 1
                let provider' :=
                  match entry.linkGroup with
                  | some linkGroup =>
                    Provider.updateLinkGroup state.provider linkGroup
                      (fun member =>
                        { member with
                          attr :=
                            { member.attr with ctime := newClock, ctimeNsec := 0 }
                          xattrs := Provider.xattrRemove member.xattrs name })
                  | none =>
                    Provider.updateEntry state.provider
                      { entry with
                        attr := { entry.attr with ctime := newClock, ctimeNsec := 0 }
                        xattrs := Provider.xattrRemove entry.xattrs name }
                ({ state with provider := provider', clock := newClock }, .ok .empty)

/-- Read one extended attribute of the node bound to the request's node identifier. The target
is resolved through the captured snapshot when installed, else the live provider, and read
authorization and name validation apply. The synthetic `.metadata.json` target and an absent
attribute name are `ENODATA`. A zero request size returns the value size; a buffer smaller than
the value is `ERANGE`; otherwise the reply carries the exact value bytes. State is unchanged. -/
private def handleGetxattr (state : State) (scope : Provider.UserScope)
    (cred : Credential) (snapshot? : Option Provider.Snapshot) (nodeid : UInt64)
    (getxattr : GetxattrIn) (name : ByteArray) : State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    match xattrReadView state scope snapshot? path with
    | none => (state, .error .noent)
    | some (target, xattrs?) =>
      match authorizeRead target.openPolicy target.attr cred with
      | .error errno => (state, .error errno)
      | .ok () =>
        match validateXattrName name with
        | .error errno => (state, .error errno)
        | .ok () =>
          match xattrs? with
          | none => (state, .error .nodata)
          | some xattrs =>
            match Provider.xattrLookup? xattrs name with
            | none => (state, .error .nodata)
            | some value =>
              if getxattr.size == 0 then
                (state, .ok (.xattrSize
                  { size := UInt32.ofNat value.size, padding := 0 }))
              else if value.size > getxattr.size.toNat then
                (state, .error .range)
              else
                (state, .ok (.data value))

/-- List the extended-attribute names of the node bound to the request's node identifier. The
target is resolved through the captured snapshot when installed, else the live provider, and
read authorization applies. The synthetic `.metadata.json` target lists no attributes. Names are
sorted by byte-lexicographic order and each followed by one NUL byte; a zero request size
returns the total payload size, a buffer smaller than that payload is `ERANGE`, and otherwise the
reply carries the payload bytes. State is unchanged. -/
private def handleListxattr (state : State) (scope : Provider.UserScope)
    (cred : Credential) (snapshot? : Option Provider.Snapshot) (nodeid : UInt64)
    (getxattr : GetxattrIn) : State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    match xattrReadView state scope snapshot? path with
    | none => (state, .error .noent)
    | some (target, xattrs?) =>
      match authorizeRead target.openPolicy target.attr cred with
      | .error errno => (state, .error errno)
      | .ok () =>
        let xattrs :=
          match xattrs? with
          | some xattrs => Provider.normalizeXattrs xattrs
          | none => []
        let names := xattrs.map (fun pair => pair.1)
        let total := names.foldl (fun acc name => acc + name.size + 1) 0
        let payload :=
          names.foldl (fun acc name =>
            acc.append (name.append (ByteArray.mk #[(0 : UInt8)])))
            (ByteArray.mk #[])
        if getxattr.size == 0 then
          (state, .ok (.xattrSize { size := UInt32.ofNat total, padding := 0 }))
        else if total > getxattr.size.toNat then
          (state, .error .range)
        else
          (state, .ok (.data payload))

/-- Read the target of a symbolic link bound to the request's node identifier. The path is
resolved through the captured snapshot when one is installed, else the live provider, and a
bound node resolving to a stored target returns the raw target bytes; a non-symlink target
returns `EINVAL`. No policy or mode check is performed and state is unchanged. -/
private def handleReadlink (state : State) (scope : Provider.UserScope)
    (snapshot? : Option Provider.Snapshot) (nodeid : UInt64) :
    State × Except Errno Reply :=
  match nodePath? state nodeid with
  | none => (state, .error .noent)
  | some path =>
    match resolveNodeWithSnapshot state snapshot? scope path with
    | (state1, .found node _) =>
      match node.symlinkTarget with
      | some target => (state1, .ok (.data target))
      | none => (state1, .error .inval)
    | (state1, .pending _) => (state1, .error .noent)
    | (state1, .notFound) => (state1, .error .noent)

/-- Create a node under the request's parent directory. The parent directory is resolved and
authorized for mutation, the child name is validated, and the synthetic metadata name and any
existing storage child are refused with `EEXIST`. Type bits `0` or `S_IFREG` (`0x8000`) create a
writable empty virtual regular file with mode `(mode &&& 0o7777) &&& ~~~umask`, caller ownership,
and the advanced logical clock on `mtime`, `atime`, and `ctime`; any other type bits are refused
with `EOPNOTSUPP` and no state mutation. The logical path is bound to a fresh node identifier and
the reply carries the new entry without allocating a file handle. -/
private def handleMknod (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (mknod : MknodIn) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .exist)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | some _ => (state, .error .exist)
          | none =>
            let typeBits := mknod.mode &&& 0xF000
            if typeBits != 0 && typeBits != 0x8000 then
              (state, .error .notsupp)
            else
              let newClock := state.clock + 1
              let (state1, nodeId) := allocateFreshNodeId state childPath
              let mode := (mknod.mode &&& 0o7777) &&& ~~~mknod.umask
              let content : VirtualContent :=
                { version := 1, data := ByteArray.mk #[] }
              let attr : NodeAttr :=
                { ino := nodeId
                  size := 0
                  mode := mode
                  nlink := 1
                  uid := header.uid
                  gid := header.gid
                  mtime := newClock
                  mtimeNsec := 0
                  atime := newClock
                  atimeNsec := 0
                  ctime := newClock
                  ctimeNsec := 0 }
              let entry : Provider.Entry :=
                { path := storagePath
                  kind := .virtual content
                  attr := attr
                  openPolicy := .mode
                  writable := true }
              let provider' := Provider.createEntry state1.provider entry
              let state2 :=
                { state1 with provider := provider', clock := newClock }
              let node := nodeFromEntry nodeId entry
              (state2, .ok (.entry (entryOutOf node)))

/-- Create a hard link under the request's parent directory to the existing node identifier
`linkIn.oldnodeid`. The parent directory is resolved and authorized for mutation, the child name
is validated, the synthetic metadata name and any existing storage child are refused with
`EEXIST`, and the source node must be bound to a logical path, resolve in the live provider
(synthetic metadata source refuses `EROFS`, directory source refuses `EPERM`). The new entry
copies the source entry's kind, attributes, policy, writability, content version, and symbolic
link target; both source and new entry join a shared link group, every entry in the group gains
one link count with its `ctime` stamped at the advanced logical clock while content and `mtime`
stay unchanged, and the new logical path binds to the same node identifier. The reply carries the
shared node identifier and the updated attributes. A refusal leaves state unchanged. -/
private def handleLink (state : State) (scope : Provider.UserScope)
    (cred : Credential) (header : InHeader) (linkIn : LinkIn) (name : ByteArray) :
    State × Except Errno Reply :=
  match resolveDirectoryParent state scope header.nodeid with
  | .error errno => (state, .error errno)
  | .ok (parentPath, parentTarget) =>
    match authorizeDirectoryMutation parentTarget.writable parentTarget.openPolicy
        parentTarget.attr cred with
    | .error errno => (state, .error errno)
    | .ok () =>
      match decodeMutationName name with
      | .error errno => (state, .error errno)
      | .ok childName =>
        if childName == Provider.metadataFileName then
          (state, .error .exist)
        else
          let childPath := parentPath ++ [childName]
          let storagePath := Provider.applyRemap state.provider.remaps childPath
          match Provider.findEntry? state.provider storagePath with
          | some _ => (state, .error .exist)
          | none =>
            match nodePath? state linkIn.oldnodeid with
            | none => (state, .error .noent)
            | some sourceLogical =>
              let sourceStorage :=
                Provider.applyRemap state.provider.remaps sourceLogical
              let syntheticSource :=
                match metadataParent? sourceStorage with
                | some parent =>
                  match Provider.findEntry? state.provider parent with
                  | some parentEntry => isDirectoryNodeKind parentEntry.kind
                  | none => false
                | none => false
              if syntheticSource then
                (state, .error .rofs)
              else
                match Provider.resolve state.provider scope sourceLogical with
                | .notFound => (state, .error .noent)
                | .pending _ => (state, .error .noent)
                | .found target _ =>
                  if isDirectoryNodeKind target.kind then
                    (state, .error .perm)
                  else
                    match Provider.findEntry? state.provider sourceStorage with
                    | none => (state, .error .noent)
                    | some sourceEntry =>
                      let groupId : UInt64 :=
                        match sourceEntry.linkGroup with
                        | some existing => existing
                        | none => linkIn.oldnodeid
                      let newEntry : Provider.Entry :=
                        { sourceEntry with
                          path := storagePath
                          xattrs := sourceEntry.xattrs
                          linkGroup := some groupId }
                      let provider1 := Provider.createEntry state.provider newEntry
                      let provider2 :=
                        match sourceEntry.linkGroup with
                        | some _ => provider1
                        | none =>
                          match Provider.findEntry? provider1 sourceStorage with
                          | some current =>
                            Provider.updateEntry provider1
                              { current with linkGroup := some groupId }
                          | none => provider1
                      let newClock := state.clock + 1
                      let provider3 :=
                        Provider.updateLinkGroup provider2 groupId (fun entry =>
                          { entry with
                            attr :=
                              { entry.attr with
                                nlink := entry.attr.nlink + 1
                                ctime := newClock
                                ctimeNsec := 0 } })
                      let updatedEntry :=
                        match Provider.findEntry? provider3 storagePath with
                        | some entry => entry
                        | none => newEntry
                      let state1 :=
                        { state with
                          provider := provider3
                          clock := newClock }
                      let state2 :=
                        bindNodeId state1 childPath linkIn.oldnodeid
                      let state2 :=
                        { state2 with
                          nodeIndex :=
                            nodeIndexInsertGroup state2.nodeIndex groupId
                              linkIn.oldnodeid }
                      let node := nodeFromEntry linkIn.oldnodeid updatedEntry
                      (state2, .ok (.entry (entryOutOf node)))

private def decodeLookupName (name : ByteArray) : Except Errno String :=
  match String.fromUTF8? name with
  | none => .error .inval
  | some decoded =>
    if decoded == "" || decoded == "." || decoded == ".." ||
        decoded.toList.any (fun c => c == '/') then
      .error .inval
    else
      .ok decoded

private def direntTypeOf : Provider.EntryKind → UInt32
  | .directory => 4
  | .backing => 8
  | .virtual => 8
  | .symlink => 10

/-- The node built for a listed directory child at OPENDIR: the resolved snapshot or live target
with the allocated child identifier, or a zero-attribute virtual placeholder when the child
resolution is pending (the synthetic `.metadata.json` without installed metadata) or absent. -/
private def listingChildNode (childId : NodeId) (resolution : Provider.Resolution) : Node :=
  match resolution with
  | .found target _ =>
    { id := childId
      kind := target.kind
      attr := target.attr
      openPolicy := target.openPolicy
      writable := target.writable
      symlinkTarget := target.symlinkTarget }
  | _ =>
    { id := childId
      kind := .virtual { version := 1, data := ByteArray.mk #[] }
      attr :=
        { ino := 0
          size := 0
          mode := 0
          nlink := 0
          uid := 0
          gid := 0
          mtime := 0
          mtimeNsec := 0 }
      openPolicy := .mode
      writable := false
      symlinkTarget := none }

/-- The dirent and aligned plus-entry lists captured for one directory listing generation. -/
private structure ListingScan where
  state : State
  entries : List Dirent
  plusEntries : List DirentPlus

private def buildDirents (dirPath : Provider.Path) (entries : List Provider.DirEntry)
    (snapshot? : Option Provider.Snapshot) (scope : Provider.UserScope)
    (state : State) : ListingScan :=
  let rec go (index : Nat) (st : State) (accD : List Dirent) (accP : List DirentPlus) :
      List Provider.DirEntry → ListingScan
    | [] => { state := st, entries := accD.reverse, plusEntries := accP.reverse }
    | entry :: rest =>
      let childPath := dirPath ++ [entry.name]
      let resolution := resolutionAt st snapshot? scope childPath
      let linkGroup? :=
        match resolution with
        | .found target _ => target.linkGroup
        | _ => none
      let (st', childId) := ensureSharedNodeId st snapshot? scope childPath linkGroup?
      let bytes := entry.name.toUTF8
      let dirent : Dirent :=
        { ino := childId
          off := UInt64.ofNat (index + 1)
          direntType := direntTypeOf entry.kind
          name := bytes }
      let plus : DirentPlus :=
        { entry := entryOutOf (listingChildNode childId resolution)
          ino := childId
          off := UInt64.ofNat (index + 1)
          direntType := direntTypeOf entry.kind
          name := bytes }
      go (index + 1) st' (dirent :: accD) (plus :: accP) rest
  go 0 state [] [] entries

private def packDirents (limit : Nat) : Nat → List (Nat × Dirent) → List Dirent
  | _, [] => []
  | used, (size, dirent) :: rest =>
    if used + size ≤ limit then
      dirent :: packDirents limit (used + size) rest
    else
      []

private def packDirentsPlus (limit : Nat) : Nat → List (Nat × DirentPlus) → List DirentPlus
  | _, [] => []
  | used, (size, record) :: rest =>
    if used + size ≤ limit then
      record :: packDirentsPlus limit (used + size) rest
    else
      []

/-- Handle one FSYNCDIR request: the handle must name an open directory handle and the flags must
be `0` or `FUSE_FSYNC_FDATASYNC`; success replies empty and state is unchanged. -/
private def handleFsyncdir (state : State) (fsync : FsyncIn) : State × Except Errno Reply :=
  match state.dirHandles.find? (fun handle => handle.fh == fsync.fh) with
  | none => (state, .error .badf)
  | some _ =>
    if fsync.fsyncFlags != 0 && fsync.fsyncFlags != fsyncDataSyncFlag then
      (state, .error .inval)
    else
      (state, .ok .empty)

/-- Handle one READDIRPLUS request: the handle and stream lookup and stored error behavior match
READDIR; the leading `offset` records are dropped and consecutive aligned `DirentPlus` records
are packed while their accumulated `direntPlusSize` fits the requested size. -/
private def handleReaddirplus (state : State) (readIn : ReadIn) :
    State × Except Errno Reply :=
  match state.dirHandles.find? (fun handle => handle.fh == readIn.fh) with
  | none => (state, .error .badf)
  | some _dirHandle =>
    match state.dirStreams.find? (fun stream => stream.fh == readIn.fh) with
    | none => (state, .error .badf)
    | some stream =>
      match stream.error? with
      | some errno => (state, .error errno)
      | none =>
        let indexed :=
          stream.plusEntries.map (fun record =>
            (Fuse.direntPlusSize record.name.size, record))
        let selected :=
          packDirentsPlus readIn.size.toNat 0 (indexed.drop readIn.offset.toNat)
        (state, .ok (.readdirplus selected))

/-- Handle one LSEEK request. A passthrough handle answers `ENOSYS`; a pinned virtual snapshot
handle uses its snapshot size and a writable virtual handle uses the live stored entry's content
size (`EBADF` when that entry is missing or not a writable virtual entry). The offset is a signed
64-bit value: `SEEK_SET` and `SEEK_CUR` return a non-negative supplied position, `SEEK_END` adds
the signed offset to the size with signed-overflow (`EOVERFLOW`) and negative (`EINVAL`) checks,
`SEEK_DATA` returns an offset before the size or `ENODATA` at or past it, `SEEK_HOLE` returns the
size at or before it or `ENODATA` beyond it, and any other whence is `EINVAL`. State is unchanged. -/
private def handleLseek (state : State) (lseekIn : LseekIn) : State × Except Errno Reply :=
  match state.handles.findHandle? lseekIn.fh with
  | none => (state, .error .badf)
  | some handle =>
    let sizeResult : Except Errno UInt64 :=
      match handle.payload with
      | .passthrough _ => .error .nosys
      | .virtual snapshot => .ok snapshot.size
      | .writableVirtual _ =>
        match nodePath? state handle.nodeId with
        | none => .error .badf
        | some path =>
          let storagePath := Provider.applyRemap state.provider.remaps path
          match Provider.findEntry? state.provider storagePath with
          | none => .error .badf
          | some entry =>
            match entry.kind with
            | .virtual content =>
              if entry.writable then .ok content.size else .error .badf
            | _ => .error .badf
    match sizeResult with
    | .error errno => (state, .error errno)
    | .ok size =>
      let offset := (Int64.ofUInt64 lseekIn.offset).toInt
      let sizeInt : Int := Int.ofNat size.toNat
      let finish : Except Errno Int → State × Except Errno Reply := fun result =>
        match result with
        | .error errno => (state, .error errno)
        | .ok value => (state, .ok (.lseek { offset := UInt64.ofNat value.toNat }))
      -- `fuse_lseek_in.whence`: SEEK_SET 0, SEEK_CUR 1, SEEK_END 2, SEEK_DATA 3, SEEK_HOLE 4.
      match lseekIn.whence with
      | 0 =>
        if offset < 0 then (state, .error .inval) else finish (.ok offset)
      | 1 =>
        if offset < 0 then (state, .error .inval) else finish (.ok offset)
      | 2 =>
        let sum := sizeInt + offset
        if sum > int64Max || sum < int64Min then
          (state, .error .overflow)
        else if sum < 0 then
          (state, .error .inval)
        else
          finish (.ok sum)
      | 3 =>
        if offset < 0 then
          (state, .error .inval)
        else if offset < sizeInt then
          finish (.ok offset)
        else
          (state, .error .nodata)
      | 4 =>
        if offset < 0 then
          (state, .error .inval)
        else if offset <= sizeInt then
          finish (.ok sizeInt)
        else
          (state, .error .nodata)
      | _ => (state, .error .inval)

/-- Build the `STATX` reply for one node: fixed `STATX_BASIC_STATS` mask `0x7ff`, `blksize` 4096,
zero attributes/blocks/device numbers, the wire mode with type bits, ownership, link count, inode,
size, and atime/mtime/ctime `SxTime` values with a zero btime. -/
private def statxOutOf (node : Node) : StatxOut :=
  let attr := wireAttr node
  let stat : Statx :=
    { mask := 0x7ff
      blksize := 4096
      attributes := 0
      nlink := attr.nlink
      uid := attr.uid
      gid := attr.gid
      mode := UInt16.ofNat attr.mode.toNat
      spare0 := 0
      ino := node.id
      size := attr.size
      blocks := 0
      attributesMask := 0
      atime :=
        { sec := Int64.ofUInt64 node.attr.atime
          nsec := node.attr.atimeNsec
          reserved := 0 }
      btime := { sec := 0, nsec := 0, reserved := 0 }
      ctime :=
        { sec := Int64.ofUInt64 node.attr.ctime
          nsec := node.attr.ctimeNsec
          reserved := 0 }
      mtime :=
        { sec := Int64.ofUInt64 node.attr.mtime
          nsec := node.attr.mtimeNsec
          reserved := 0 }
      rdevMajor := 0
      rdevMinor := 0
      devMajor := 0
      devMinor := 0 }
  { attrValid := 0, attrValidNsec := 0, flags := 0, spare := (0, 0), stat := stat }

/-- Handle one STATX request: `getattrFlags` must be `0` or `FUSE_GETATTR_FH` (`1`); the header
node id must be bound; with `FUSE_GETATTR_FH` and a non-zero `fh` the handle must exist and belong
to that node; the node resolves through the captured snapshot or live provider. The reply carries
zero validity/flags/spare and the fixed stat attributes; state is unchanged. -/
private def handleStatx (state : State) (scope : Provider.UserScope)
    (snapshot? : Option Provider.Snapshot) (nodeid : UInt64) (statx : StatxIn) :
    State × Except Errno Reply :=
  if statx.getattrFlags != 0 && statx.getattrFlags != 1 then
    (state, .error .inval)
  else
    match nodePath? state nodeid with
    | none => (state, .error .noent)
    | some path =>
      let handleCheck : Except Errno Unit :=
        if (statx.getattrFlags &&& 1) != 0 && statx.fh != 0 then
          match state.handles.findHandle? statx.fh with
          | none => .error .badf
          | some handle =>
            if handle.nodeId == nodeid then .ok () else .error .inval
        else
          .ok ()
      match handleCheck with
      | .error errno => (state, .error errno)
      | .ok () =>
        match resolveNodeWithSnapshot state snapshot? scope path with
        | (_, .found node _) => (state, .ok (.statx (statxOutOf node)))
        | (_, .pending _) => (state, .error .noent)
        | (_, .notFound) => (state, .error .noent)

/-- Handle one FALLOCATE request on an open writable virtual handle. An unknown handle is
`EBADF`, a passthrough handle is `ENOSYS`, and a pinned snapshot handle is `EBADF`; the mode is
validated next, then the bound logical path and its remapped storage entry must resolve; a
non-virtual or non-writable entry is `EROFS` before the entry's effective live write policy is
authorized. A zero length is an empty no-op and an overflowing offset plus length is `EFBIG`.
Allocate extends zero-filled content and size only past the current end; keep-size changes
nothing; punch-hole and keep-size zero-range clear the in-range bytes without changing the size
and change nothing when the offset is at or past the end; zero-range clears the whole range and
zero-extends past the end. Accepted mutations bump the content version, stamp `mtime`/`ctime` at
the advanced logical clock, update the link group when present, keep the attribute size equal to
the content size, and reply empty; refusals and no-ops leave the whole state unchanged. -/
private def handleFallocate (state : State) (scope : Provider.UserScope)
    (cred : Credential) (falloc : FallocateIn) : State × Except Errno Reply :=
  match state.handles.findHandle? falloc.fh with
  | none => (state, .error .badf)
  | some handle =>
    match handle.payload with
    | .passthrough _ => (state, .error .nosys)
    | .virtual _ => (state, .error .badf)
    | .writableVirtual _ =>
      match validateFallocateMode falloc.mode with
      | .error errno => (state, .error errno)
      | .ok () =>
        match nodePath? state handle.nodeId with
        | none => (state, .error .badf)
        | some path =>
          let storagePath := Provider.applyRemap state.provider.remaps path
          match Provider.findEntry? state.provider storagePath with
          | none => (state, .error .badf)
          | some entry =>
            match entry.kind with
            | .virtual content =>
              if !entry.writable then
                (state, .error .rofs)
              else
                let policy :=
                  match Provider.resolve state.provider scope path with
                  | .found target _ => target.openPolicy
                  | _ => entry.openPolicy
                match authorizeWrite policy entry.attr cred with
                | .error errno => (state, .error errno)
                | .ok () =>
                  if falloc.length == 0 then
                    (state, .ok .empty)
                  else
                    let endNat := falloc.offset.toNat + falloc.length.toNat
                    if endNat > 2 ^ 64 - 1 then
                      (state, .error .fbig)
                    else
                      let newClock := state.clock + 1
                      let commit (content' : VirtualContent) (attr' : NodeAttr) :
                          State × Except Errno Reply :=
                        let provider' :=
                          match entry.linkGroup with
                          | some linkGroup =>
                            Provider.updateLinkGroup state.provider linkGroup
                              (fun existing =>
                                { existing with kind := .virtual content', attr := attr' })
                          | none =>
                            Provider.updateEntry state.provider
                              { entry with kind := .virtual content', attr := attr' }
                        ({ state with provider := provider', clock := newClock }, .ok .empty)
                      let stamped : NodeAttr :=
                        { entry.attr with
                          size := content.size
                          mtime := newClock
                          ctime := newClock
                          mtimeNsec := 0
                          ctimeNsec := 0 }
                      if (falloc.mode &&& fallocZeroRange) != 0 then
                        if (falloc.mode &&& fallocKeepSize) != 0 then
                          if falloc.offset.toNat ≥ content.data.size then
                            (state, .ok .empty)
                          else
                            commit (content.punched falloc.offset falloc.length) stamped
                        else
                          let content' := content.zeroed falloc.offset falloc.length
                          commit content' { stamped with size := content'.size }
                      else if (falloc.mode &&& fallocPunchHole) != 0 then
                        if falloc.offset.toNat ≥ content.data.size then
                          (state, .ok .empty)
                        else
                          commit (content.punched falloc.offset falloc.length) stamped
                      else if (falloc.mode &&& fallocKeepSize) != 0 then
                        (state, .ok .empty)
                      else if endNat ≤ content.data.size then
                        (state, .ok .empty)
                      else
                        let content' := content.allocated (UInt64.ofNat endNat)
                        commit content' { stamped with size := content'.size }
            | _ => (state, .error .rofs)

/-- Handle one COPY_FILE_RANGE request. Non-zero flags and a destination node id that does not
match the destination handle are `EINVAL`; an unknown source or destination handle is `EBADF`
and a passthrough handle is `ENOSYS`; a pinned snapshot destination handle is `EBADF`. The
source bytes come from a pinned snapshot or the live writable stored entry, whose absence,
non-virtual kind, or non-writability is `EBADF`; the destination binding and remapped stored
entry must resolve (`EBADF`), and a non-virtual or non-writable destination is `EROFS` before its
effective live write policy is authorized. The copied count is at most `len` and the source
bytes available from `offIn`; a zero-byte copy replies a zero-length write with no state change
and an overflowing destination offset is `EFBIG`. Otherwise the captured source slice is written
at `offOut` with zero-filled gaps and overwrite semantics, bumping the destination content
version, stamping `mtime`/`ctime` at the advanced logical clock, updating the link group when
present, and replying the copied byte count. -/
private def handleCopyFileRange (state : State) (scope : Provider.UserScope)
    (cred : Credential) (copyIn : CopyFileRangeIn) : State × Except Errno Reply :=
  if copyIn.flags != 0 then
    (state, .error .inval)
  else
    match state.handles.findHandle? copyIn.fhIn with
    | none => (state, .error .badf)
    | some srcHandle =>
      match srcHandle.payload with
      | .passthrough _ => (state, .error .nosys)
      | _ =>
        match state.handles.findHandle? copyIn.fhOut with
        | none => (state, .error .badf)
        | some dstHandle =>
          match dstHandle.payload with
          | .passthrough _ => (state, .error .nosys)
          | .virtual _ => (state, .error .badf)
          | .writableVirtual _ =>
            if copyIn.nodeidOut != dstHandle.nodeId then
              (state, .error .inval)
            else
              let sourceData : Except Errno ByteArray :=
                match srcHandle.payload with
                | .virtual snapshot => .ok snapshot.data
                | .passthrough _ => .error .nosys
                | .writableVirtual _ =>
                  match nodePath? state srcHandle.nodeId with
                  | none => .error .badf
                  | some srcPath =>
                    let srcStorage := Provider.applyRemap state.provider.remaps srcPath
                    match Provider.findEntry? state.provider srcStorage with
                    | none => .error .badf
                    | some srcEntry =>
                      match srcEntry.kind with
                      | .virtual content =>
                        if srcEntry.writable then .ok content.data else .error .badf
                      | _ => .error .badf
              match sourceData with
              | .error errno => (state, .error errno)
              | .ok bytes =>
                match nodePath? state dstHandle.nodeId with
                | none => (state, .error .badf)
                | some dstPath =>
                  let dstStorage := Provider.applyRemap state.provider.remaps dstPath
                  match Provider.findEntry? state.provider dstStorage with
                  | none => (state, .error .badf)
                  | some dstEntry =>
                    match dstEntry.kind with
                    | .virtual dstContent =>
                      if !dstEntry.writable then
                        (state, .error .rofs)
                      else
                        let policy :=
                          match Provider.resolve state.provider scope dstPath with
                          | .found target _ => target.openPolicy
                          | _ => dstEntry.openPolicy
                        match authorizeWrite policy dstEntry.attr cred with
                        | .error errno => (state, .error errno)
                        | .ok () =>
                          let start := copyIn.offIn.toNat
                          let available :=
                            if start ≥ bytes.size then 0 else bytes.size - start
                          let copied := min copyIn.len.toNat available
                          if copied == 0 then
                            (state, .ok (.write { size := 0, padding := 0 }))
                          else if copyIn.offOut.toNat + copied > 2 ^ 64 - 1 then
                            (state, .error .fbig)
                          else
                            let chunk := bytes.extract start (start + copied)
                            match dstContent.written copyIn.offOut chunk with
                            | .error errno => (state, .error errno)
                            | .ok dstContent' =>
                              let newClock := state.clock + 1
                              let attr' :=
                                { dstEntry.attr with
                                  size := dstContent'.size
                                  mtime := newClock
                                  ctime := newClock
                                  mtimeNsec := 0
                                  ctimeNsec := 0 }
                              let provider' :=
                                match dstEntry.linkGroup with
                                | some linkGroup =>
                                  Provider.updateLinkGroup state.provider linkGroup
                                    (fun existing =>
                                      { existing with
                                        kind := .virtual dstContent'
                                        attr := attr' })
                                | none =>
                                  Provider.updateEntry state.provider
                                    { dstEntry with
                                      kind := .virtual dstContent'
                                      attr := attr' }
                              ({ state with provider := provider', clock := newClock },
                                .ok (.write
                                  { size := UInt32.ofNat copied, padding := 0 }))
                    | _ => (state, .error .rofs)

/-- Handle one decoded kernel request in the in-memory pure model, covering the read and write
operations dispatched to this handler. The scope for path resolution is the request header's
user scope and the credential for open, access, and authorization checks is the request header's
credential; both are read from the request on every call. Dispatched operations return their
typed reply or refusal with the updated state; operations not dispatched to this handler return
`EINVAL`. -/
def handleRequest (state : State) (request : Request) :
    State × Except Errno Reply :=
  let scope := Provider.UserScope.ofHeader request.header
  let cred := Credential.ofHeader request.header
  let snapshot? := snapshotFor? state scope
  match request.body with
  | .lookup name =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some parentPath =>
      match resolveNodeWithSnapshot state snapshot? scope parentPath with
      | (state', .found parent _) =>
        match parent.kind with
        | .directory =>
          match decodeLookupName name with
          | .error errno => (state', .error errno)
          | .ok childName =>
            let childPath := parentPath ++ [childName]
            match resolveNodeWithSnapshot state' snapshot? scope childPath with
            | (state'', .found node _) =>
              (state'', .ok (.entry
                { nodeid := node.id
                  generation := 0
                  entryValid := 0
                  attrValid := 0
                  entryValidNsec := 0
                  attrValidNsec := 0
                  attr := wireAttr node }))
            | (state'', .pending _) => (state'', .error .noent)
            | (state'', .notFound) => (state'', .error .noent)
        | _ => (state', .error .notdir)
      | (state', .pending _) => (state', .error .noent)
      | (state', .notFound) => (state', .error .noent)
  | .getattr _ =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some path =>
      match resolveNodeWithSnapshot state snapshot? scope path with
      | (state', .found node _) =>
        (state', .ok (.attr
          { attrValid := 0
            attrValidNsec := 0
            dummy := 0
            attr := wireAttr node }))
      | (state', .pending _) => (state', .error .noent)
      | (state', .notFound) => (state', .error .noent)
  | .open openIn =>
    if isWriteIntentOpen openIn.flags then
      writeIntentOpen state scope cred request.header.nodeid openIn.flags
    else
      match nodePath? state request.header.nodeid with
      | none => (state, .error .noent)
      | some path =>
        let result := openPathWithSnapshot state snapshot? scope cred path
        match result.outcome with
        | .denied errno => (result.state, .error errno)
        | .passthrough backingId =>
          let fh :=
            match result.fh with
            | some value => value
            | none => 0
          (result.state, .ok (.open
            { fh := fh, openFlags := 0, backingId := backingId }))
        | .virtual _ =>
          let fh :=
            match result.fh with
            | some value => value
            | none => 0
          (result.state, .ok (.open
            { fh := fh, openFlags := 0, backingId := 0 }))
        | .writable _ _ =>
          let fh :=
            match result.fh with
            | some value => value
            | none => 0
          (result.state, .ok (.open
            { fh := fh, openFlags := 0, backingId := 0 }))
  | .read readIn =>
    match state.handles.findHandle? readIn.fh with
    | none => (state, .error .badf)
    | some handle =>
      match handle.payload with
      | .virtual snapshot =>
        (state, .ok (.data (snapshot.read readIn.offset readIn.size)))
      | .passthrough _ => (state, .error .nosys)
      | .writableVirtual _ =>
        match nodePath? state handle.nodeId with
        | none => (state, .error .badf)
        | some path =>
          let storagePath := Provider.applyRemap state.provider.remaps path
          match Provider.findEntry? state.provider storagePath with
          | none => (state, .error .badf)
          | some entry =>
            match entry.kind with
            | .virtual content =>
              if entry.writable then
                (state, .ok (.data (content.read readIn.offset readIn.size)))
              else
                (state, .error .badf)
            | _ => (state, .error .badf)
  | .release releaseIn =>
    let handles := state.handles.releaseHandle releaseIn.fh
    ({ state with handles := handles }, .ok .empty)
  | .opendir _openIn =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some path =>
      match resolveNodeWithSnapshot state snapshot? scope path with
      | (state', .found node _) =>
        match node.kind with
        | .directory =>
          match authorizeDirectory node.openPolicy node.attr cred with
          | .error errno => (state', .error errno)
          | .ok () =>
            let fh := state'.nextDirFh
            let listResult :=
              match snapshot? with
              | some snapshot => (Provider.Snapshot.list snapshot path).1
              | none => Provider.list state'.provider path
            let (stateListed, entries, plusEntries, error?) :=
              match listResult with
              | .error errno =>
                (state', ([] : List Dirent), ([] : List DirentPlus),
                  (some errno : Option Errno))
              | .ok entries =>
                let listed := buildDirents path entries snapshot? scope state'
                (listed.state, listed.entries, listed.plusEntries,
                  (none : Option Errno))
            let stream : DirStream :=
              { fh := fh
                nodeId := node.id
                entries := entries
                error? := error?
                plusEntries := plusEntries }
            let state'' :=
              { stateListed with
                dirHandles := stateListed.dirHandles ++ [{ fh := fh, nodeId := node.id }]
                dirStreams := stateListed.dirStreams ++ [stream]
                nextDirFh := fh + 1 }
            (state'', .ok (.open { fh := fh, openFlags := 0, backingId := 0 }))
        | _ => (state', .error .notdir)
      | (state', .pending _) => (state', .error .noent)
      | (state', .notFound) => (state', .error .noent)
  | .readdir readIn =>
    match state.dirHandles.find? (fun handle => handle.fh == readIn.fh) with
    | none => (state, .error .badf)
    | some _dirHandle =>
      match state.dirStreams.find? (fun stream => stream.fh == readIn.fh) with
      | none => (state, .error .badf)
      | some stream =>
        match stream.error? with
        | some errno => (state, .error errno)
        | none =>
          let indexed :=
            stream.entries.map (fun dirent => (Fuse.direntSize dirent.name.size, dirent))
          let selected :=
            packDirents readIn.size.toNat 0 (indexed.drop readIn.offset.toNat)
          (state, .ok (.directory selected))
  | .releasedir releaseIn =>
    let dirHandles :=
      state.dirHandles.filter (fun handle => handle.fh != releaseIn.fh)
    let dirStreams :=
      state.dirStreams.filter (fun stream => stream.fh != releaseIn.fh)
    ({ state with dirHandles := dirHandles, dirStreams := dirStreams }, .ok .empty)
  | .access accessIn =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some path =>
      let mask := accessIn.mask
      let writeAuth (node : Node) : Except Errno Unit :=
        match node.kind with
        | .directory =>
          authorizeDirectoryMutation node.writable node.openPolicy node.attr cred
        | .backing _ => .error .rofs
        | .virtual _ =>
          if !node.writable then
            .error .rofs
          else
            authorizeWrite node.openPolicy node.attr cred
      let (stateW, writeCheck) : State × Except Errno Unit :=
        if (mask &&& 2) != 0 then
          match resolveLiveNode state scope path with
          | (state', .found node _) => (state', writeAuth node)
          | (state', .pending _) => (state', .error .noent)
          | (state', .notFound) => (state', .error .noent)
        else
          (state, .ok ())
      match writeCheck with
      | .error errno => (stateW, .error errno)
      | .ok () =>
        if (mask &&& 4) != 0 || (mask &&& 1) != 0 then
          match resolveNodeWithSnapshot stateW snapshot? scope path with
          | (state', .found node _) =>
            if (mask &&& 4) != 0 &&
                (node.attr.mode &&& readBit node.attr cred) == 0 then
              (state', .error .acces)
            else if (mask &&& 1) != 0 &&
                (node.attr.mode &&& execBit node.attr cred) == 0 then
              (state', .error .acces)
            else
              (state', .ok .empty)
          | (state', .pending _) => (state', .error .noent)
          | (state', .notFound) => (state', .error .noent)
        else
          (stateW, .ok .empty)
  | .write writeIn data =>
    match state.handles.findHandle? writeIn.fh with
    | none => (state, .error .badf)
    | some handle =>
      match handle.payload with
      | .virtual _ => (state, .error .badf)
      | .passthrough _ => (state, .error .nosys)
      | .writableVirtual append =>
        if data.size != writeIn.size.toNat then
          (state, .error .inval)
        else
          match nodePath? state handle.nodeId with
          | none => (state, .error .badf)
          | some path =>
            let storagePath := Provider.applyRemap state.provider.remaps path
            match Provider.findEntry? state.provider storagePath with
            | none => (state, .error .badf)
            | some entry =>
              match entry.kind with
              | .virtual content =>
                if !entry.writable then
                  (state, .error .rofs)
                else
                  let policy :=
                    match Provider.resolve state.provider scope path with
                    | .found target _ => target.openPolicy
                    | _ => entry.openPolicy
                  match authorizeWrite policy entry.attr cred with
                  | .error errno => (state, .error errno)
                  | .ok () =>
                    let offset := if append then content.size else writeIn.offset
                    match content.written offset data with
                    | .error errno => (state, .error errno)
                    | .ok content' =>
                      if data.size == 0 then
                        (state, .ok (.write { size := 0, padding := 0 }))
                      else
                        let newClock := state.clock + 1
                        let attr' :=
                          { entry.attr with
                            size := content'.size
                            mtime := newClock
                            ctime := newClock
                            mtimeNsec := 0
                            ctimeNsec := 0 }
                        let entry' := { entry with kind := .virtual content', attr := attr' }
                        let provider' :=
                          match entry.linkGroup with
                          | some linkGroup =>
                            Provider.updateLinkGroup state.provider linkGroup
                              (fun existing =>
                                { existing with kind := .virtual content', attr := attr' })
                          | none => Provider.updateEntry state.provider entry'
                        ({ state with provider := provider', clock := newClock },
                          .ok (.write { size := UInt32.ofNat data.size, padding := 0 }))
              | _ => (state, .error .rofs)
  | .statfs =>
    (state, .ok (.statfs
      { st :=
        { blocks := 0
          bfree := 0
          bavail := 0
          files := 0
          ffree := 0
          bsize := 4096
          namelen := 255
          frsize := 4096
          padding := 0 } }))
  | .readlink =>
    handleReadlink state scope snapshot? request.header.nodeid
  | .link linkIn name =>
    handleLink state scope cred request.header linkIn name
  | .symlink name target =>
    handleSymlink state scope cred request.header name target
  | .mknod mknod name =>
    handleMknod state scope cred request.header mknod name
  | .setxattr setxattr name value =>
    handleSetxattr state scope cred request.header.nodeid setxattr name value
  | .getxattr getxattr name =>
    handleGetxattr state scope cred snapshot? request.header.nodeid getxattr name
  | .listxattr getxattr =>
    handleListxattr state scope cred snapshot? request.header.nodeid getxattr
  | .removexattr name =>
    handleRemovexattr state scope cred request.header.nodeid name
  | .fsyncdir fsyncIn =>
    handleFsyncdir state fsyncIn
  | .readdirplus readIn =>
    handleReaddirplus state readIn
  | .lseek lseekIn =>
    handleLseek state lseekIn
  | .statx statxIn =>
    handleStatx state scope snapshot? request.header.nodeid statxIn
  | .fallocate fallocateIn =>
    handleFallocate state scope cred fallocateIn
  | .copyFileRange copyIn =>
    handleCopyFileRange state scope cred copyIn
  | .init _ | .forget _ | .batchForget _ _ | .interrupt _ | .destroy | .unknown _ =>
    (state, .error .inval)
  | .setattr setattrIn =>
    handleSetattr state scope cred request.header.nodeid setattrIn
  | .create create name =>
    handleCreate state scope cred request.header create name
  | .mkdir mkdir name =>
    handleMkdir state scope cred request.header mkdir name
  | .unlink name =>
    handleUnlink state scope cred request.header name
  | .rmdir name =>
    handleRmdir state scope cred request.header name
  | .rename rename oldname newname =>
    handleRename state scope cred request.header rename.newdir 0 oldname newname
  | .rename2 rename2 oldname newname =>
    handleRename state scope cred request.header rename2.newdir rename2.flags oldname newname
  | .flush flushIn =>
    match state.handles.findHandle? flushIn.fh with
    | some _ => (state, .ok .empty)
    | none => (state, .error .badf)
  | .fsync fsyncIn =>
    match state.handles.findHandle? fsyncIn.fh with
    | none => (state, .error .badf)
    | some _ =>
      if fsyncIn.fsyncFlags != 0 && fsyncIn.fsyncFlags != fsyncDataSyncFlag then
        (state, .error .inval)
      else
        (state, .ok .empty)

end Mem

end Fuse
