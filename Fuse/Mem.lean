import Fuse.Provider

open Fuse.Projection

/-!
# `Fuse.Mem`

The in-memory reference provider and request handler over the pure projection model. State threads
the provider model (`Fuse.Provider.State`) together with the open handle table, directory handles,
and the stable binding from logical paths to kernel node identifiers. Node identifiers start at
`rootId` for the root path and at 2 for every other logical path, are allocated on the first
successful resolution of a logical path, and are never reused; remapping changes the storage
target without changing the logical path's node identifier.

Setup operations delegate to the provider model and preserve handles, node bindings, and
directory handles. Resolution reports the resolved node and cache-miss action, and opening
evaluates the freshly resolved node's policy against the request credential through the
projection handle table, so a policy or attribute change is visible on the next open while an
open handle keeps its pinned virtual content snapshot. The request handler serves the read-only
Session-dispatched operations: lookup, getattr, open, read, release, opendir, readdir, releasedir,
access, and statfs. A file open whose POSIX flags request write intent is refused with `EROFS`
before path resolution or state mutation, while read opens preserve policy evaluation and handle
allocation; virtual reads are bounded by the pinned snapshot; passthrough reads answer
`ENOSYS` because backing data is read kernel-side; directory opens check the POSIX read bit with
owner, group, and other precedence; access refuses writes with `EROFS` and checks read and execute
bits; statfs reports fixed read-only constants.

The module is pure: it imports only `Fuse.Provider`, performs no `IO`, reads no clock, and touches
no backend, device, filesystem, or mount.
-/

namespace Fuse

namespace Mem

/-- One open directory handle: its fresh directory file handle value and its node identifier. -/
structure DirHandle where
  fh : UInt64
  nodeId : NodeId
  deriving Repr, BEq, Inhabited

/-- In-memory provider state: the provider model, open handles, directory handles, and the stable
logical-path to node-identifier bindings. The root path is bound to `rootId` (1); other node
identifiers start at 2 and never decrease or get reused. -/
structure State where
  provider : Provider.State := {}
  handles : HandleTable := {}
  dirHandles : List DirHandle := []
  nextDirFh : UInt64 := 1
  nodes : List (Provider.Path × NodeId) := []
  nextNodeId : NodeId := 2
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
    nextNodeId := 2 }

/-- Replace any base entry at `entry.path` in the provider state, preserving handles, node
bindings, and directory handles. -/
def putBaseEntry (state : State) (entry : Provider.Entry) : State :=
  { state with provider := Provider.putBaseEntry state.provider entry }

/-- Replace any shadow entry at `entry.path` in the provider state, preserving handles, node
bindings, and directory handles. -/
def putShadowEntry (state : State) (entry : Provider.Entry) : State :=
  { state with provider := Provider.putShadowEntry state.provider entry }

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

/-- The logical path bound to `nodeId`, if any. -/
def nodePath? (state : State) (nodeId : NodeId) : Option Provider.Path :=
  (state.nodes.find? (fun binding => binding.2 == nodeId)).map (fun binding => binding.1)

/-- The node identifier bound to `path`, if any, without allocating one. -/
def nodeId? (state : State) (path : Provider.Path) : Option NodeId :=
  (state.nodes.find? (fun binding => binding.1 == path)).map (fun binding => binding.2)

/-- Bind a logical path to a stable node identifier, allocating the next identifier if the path
is not yet bound. Existing bindings are unchanged. -/
def ensureNodeId (state : State) (path : Provider.Path) : State × NodeId :=
  match nodeId? state path with
  | some nodeId => (state, nodeId)
  | none =>
    let nodeId := state.nextNodeId
    ({ state with
       nodes := state.nodes ++ [(path, nodeId)]
       nextNodeId := nodeId + 1 }, nodeId)

/-- The result of resolving a logical path for the in-memory provider: a resolved node with its
cache-miss action, a pending resolution with its required action, or no target. -/
inductive ResolveResult where
  | found (node : Node) (miss : Provider.CacheMissAction)
  | pending (miss : Provider.CacheMissAction)
  | notFound
  deriving Repr, BEq, Inhabited

/-- Resolve a logical path for a user scope, allocating or reusing the stable node identifier on
a found target. Pending and not-found resolutions allocate no node identifier. -/
def resolveNode (state : State) (scope : Provider.UserScope) (path : Provider.Path) :
    State × ResolveResult :=
  match Provider.resolve state.provider scope path with
  | .found target miss =>
    let (state', nodeId) := ensureNodeId state path
    let node : Node :=
      { id := nodeId
        kind := target.kind
        attr := target.attr
        openPolicy := target.openPolicy }
    (state', .found node miss)
  | .pending miss => (state, .pending miss)
  | .notFound => (state, .notFound)

/-- The result of opening a logical path: the next state, the authorization outcome, the
cache-miss action, and the granted file handle value when the open succeeded. -/
structure OpenResult where
  state : State
  outcome : OpenOutcome
  miss : Provider.CacheMissAction
  fh : Option UInt64
  deriving Repr, BEq, Inhabited

/-- Open a logical path with a credential. The path is resolved freshly on every call and the
resolved node's current open policy is evaluated against the supplied credential through the
projection handle table. A denied, pending, or missing path grants no file handle and leaves the
next handle value unchanged. -/
def openPath (state : State) (scope : Provider.UserScope) (cred : Credential)
    (path : Provider.Path) : OpenResult :=
  match resolveNode state scope path with
  | (state', .found node miss) =>
    let priorNextFh := state'.handles.nextFh
    let (handles', outcome) := HandleTable.openNode state'.handles node cred
    let state'' := { state' with handles := handles' }
    let fh :=
      match outcome with
      | .denied _ => none
      | .passthrough _ => some priorNextFh
      | .virtual _ => some priorNextFh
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

private def kindTypeBits : NodeKind → UInt32
  | .directory => 0x4000
  | .backing _ => 0x8000
  | .virtual _ => 0x8000

/-- Project a projection node into a wire attribute: inode is the node identifier, the file type
bits encode directory or regular file, and validity/timeout fields not carried by the model are
zero. -/
def wireAttr (node : Node) : Attr :=
  { ino := node.id
    size := node.attr.size
    blocks := 0
    atime := 0
    mtime := node.attr.mtime
    ctime := 0
    atimensec := 0
    mtimensec := node.attr.mtimeNsec
    ctimensec := 0
    mode := node.attr.mode ||| kindTypeBits node.kind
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

private def buildDirents (dirPath : Provider.Path) (entries : List Provider.DirEntry)
    (state : State) : State × List (Nat × Dirent) :=
  let rec go (index : Nat) (st : State) (acc : List (Nat × Dirent)) :
      List Provider.DirEntry → State × List (Nat × Dirent)
    | [] => (st, acc.reverse)
    | entry :: rest =>
      let (st', childId) := ensureNodeId st (dirPath ++ [entry.name])
      let bytes := entry.name.toUTF8
      let dirent : Dirent :=
        { ino := childId
          off := UInt64.ofNat (index + 1)
          direntType := direntTypeOf entry.kind
          name := bytes }
      go (index + 1) st' ((Fuse.direntSize bytes.size, dirent) :: acc) rest
  go 0 state [] entries

private def packDirents (limit : Nat) : Nat → List (Nat × Dirent) → List Dirent
  | _, [] => []
  | used, (size, dirent) :: rest =>
    if used + size ≤ limit then
      dirent :: packDirents limit (used + size) rest
    else
      []

/-- Handle one decoded kernel request in the read-only model. The scope for path resolution is
the request header's user scope and the credential for open and access checks is the request
header's credential; both are read from the request on every call. Session-dispatched operations
return their typed reply or refusal with the updated state; operations not dispatched to this
handler return `EINVAL`. -/
def handleRequest (state : State) (request : Request) :
    State × Except Errno Reply :=
  let scope := Provider.UserScope.ofHeader request.header
  let cred := Credential.ofHeader request.header
  match request.body with
  | .lookup name =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some parentPath =>
      match resolveNode state scope parentPath with
      | (state', .found parent _) =>
        match parent.kind with
        | .directory =>
          match decodeLookupName name with
          | .error errno => (state', .error errno)
          | .ok childName =>
            let childPath := parentPath ++ [childName]
            match resolveNode state' scope childPath with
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
      match resolveNode state scope path with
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
      (state, .error .rofs)
    else
      match nodePath? state request.header.nodeid with
      | none => (state, .error .noent)
      | some path =>
        let result := openPath state scope cred path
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
  | .read readIn =>
    match state.handles.findHandle? readIn.fh with
    | none => (state, .error .badf)
    | some handle =>
      match handle.payload with
      | .virtual snapshot =>
        (state, .ok (.data (snapshot.read readIn.offset readIn.size)))
      | .passthrough _ => (state, .error .nosys)
  | .release releaseIn =>
    let handles := state.handles.releaseHandle releaseIn.fh
    ({ state with handles := handles }, .ok .empty)
  | .opendir _openIn =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some path =>
      match resolveNode state scope path with
      | (state', .found node _) =>
        match node.kind with
        | .directory =>
          match authorizeDirectory node.openPolicy node.attr cred with
          | .error errno => (state', .error errno)
          | .ok () =>
            let fh := state'.nextDirFh
            let state'' :=
              { state' with
                dirHandles := state'.dirHandles ++ [{ fh := fh, nodeId := node.id }]
                nextDirFh := fh + 1 }
            (state'', .ok (.open { fh := fh, openFlags := 0, backingId := 0 }))
        | _ => (state', .error .notdir)
      | (state', .pending _) => (state', .error .noent)
      | (state', .notFound) => (state', .error .noent)
  | .readdir readIn =>
    match state.dirHandles.find? (fun handle => handle.fh == readIn.fh) with
    | none => (state, .error .badf)
    | some dirHandle =>
      match nodePath? state dirHandle.nodeId with
      | none => (state, .error .badf)
      | some dirPath =>
        match Provider.list state.provider dirPath with
        | .error errno => (state, .error errno)
        | .ok entries =>
          let (state', indexed) := buildDirents dirPath entries state
          let selected :=
            packDirents readIn.size.toNat 0 (indexed.drop readIn.offset.toNat)
          (state', .ok (.directory selected))
  | .releasedir releaseIn =>
    let dirHandles :=
      state.dirHandles.filter (fun handle => handle.fh != releaseIn.fh)
    ({ state with dirHandles := dirHandles }, .ok .empty)
  | .access accessIn =>
    match nodePath? state request.header.nodeid with
    | none => (state, .error .noent)
    | some path =>
      match resolveNode state scope path with
      | (state', .found node _) =>
        let mask := accessIn.mask
        if (mask &&& 2) != 0 then
          (state', .error .rofs)
        else if (mask &&& 4) != 0 &&
            (node.attr.mode &&& readBit node.attr cred) == 0 then
          (state', .error .acces)
        else if (mask &&& 1) != 0 &&
            (node.attr.mode &&& execBit node.attr cred) == 0 then
          (state', .error .acces)
        else
          (state', .ok .empty)
      | (state', .pending _) => (state', .error .noent)
      | (state', .notFound) => (state', .error .noent)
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
  | .init _ | .forget _ | .batchForget _ _ | .interrupt _ | .destroy | .unknown _ =>
    (state, .error .inval)
  | .setattr _ | .write _ _ | .create _ _ | .mkdir _ _ | .unlink _ | .rmdir _
  | .rename _ _ _ | .rename2 _ _ _ | .flush _ | .fsync _ =>
    (state, .error .nosys)

end Mem

end Fuse
