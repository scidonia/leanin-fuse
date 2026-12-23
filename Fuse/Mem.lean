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
logical path's node identifier.

Installing or refreshing a scope snapshot reconciles the logical-path bindings with the new
snapshot: unchanged surviving paths keep their node identifiers, changed or removed paths drop
their binding and permanently retire the old identifier, and a changed path allocates a fresh
identifier on its next found resolution without ever reusing a retired one. When a snapshot is
installed for a request's scope, one request-handler call captures that snapshot once at entry and
uses it for every resolution and listing in that request (lookup, getattr, open, opendir, readdir,
and access); when no snapshot is installed for the scope, the static provider state is used as
before. A removed path fails new lookup and open with `.noent`, while an already-open handle keeps
reading its pinned virtual content snapshot until release.

Setup operations delegate to the provider model and preserve handles, node bindings, and
directory handles. Resolution reports the resolved node and cache-miss action, and opening
evaluates the freshly resolved node's policy against the request credential through the
projection handle table, so a policy or attribute change is visible on the next open while an
open handle keeps its pinned virtual content snapshot. The request handler serves the read-only
Session-dispatched operations: lookup, getattr, open, read, release, opendir, readdir, releasedir,
access, and statfs. Virtual reads are bounded by the pinned snapshot; passthrough reads answer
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

/-- One pinned directory stream: the directory handle and the sorted listing (including child node
identifiers and offsets) captured when the directory was opened. Repeated `readdir` calls on the
same handle pack this pinned listing, so a later snapshot refresh cannot mix generations or shift
offsets; `releasedir` removes the stream. -/
structure DirStream where
  fh : UInt64
  nodeId : NodeId
  entries : List Dirent := []
  error? : Option Errno := none
  deriving Repr, BEq, Inhabited

/-- In-memory provider state: the provider model, open handles, directory handles and pinned
directory streams, the stable logical-path to node-identifier bindings, and the installed
per-scope dynamic snapshots. The root path is bound to `rootId` (1); other node identifiers start
at 2 and never decrease or get reused. When no snapshot is installed for a request's scope the
static provider path is used, and a snapshot installed for a scope is reconciled with the existing
logical-path bindings so unchanged survivors keep their identifiers while changed or removed paths
retire the old identifier forever.
-/
structure State where
  provider : Provider.State := {}
  handles : HandleTable := {}
  dirHandles : List DirHandle := []
  dirStreams : List DirStream := []
  nextDirFh : UInt64 := 1
  nodes : List (Provider.Path × NodeId) := []
  nextNodeId : NodeId := 2
  snapshots : List Provider.Snapshot := []
  retiredNodeIds : List NodeId := []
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
       nodes := state.nodes ++ [(path, nodeId)]
       nextNodeId := nodeId + 1 }, nodeId)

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

/-- A comparable fingerprint of what a snapshot resolves for one logical path: either the
resolved target of a synthetic `.metadata.json` path (whose kind carries the versioned content) or
the stored entry's kind, attributes, policy, and effective content version. A path with no
resolvable target has fingerprint `none`. -/
private def pathFingerprint (snap : Provider.Snapshot) (logicalPath : Provider.Path) :
    Option (NodeKind × NodeAttr × Option UInt64) :=
  if !Provider.Path.isNormal logicalPath then
    none
  else
    let storagePath := Provider.applyRemap snap.remaps logicalPath
    match metadataParent? storagePath with
    | some _ =>
      match (Provider.Snapshot.resolve snap logicalPath).1 with
      | .found target _ => some (target.kind, target.attr, none)
      | _ => none
    | none =>
      match (Provider.Snapshot.lookup snap logicalPath).1 with
      | some entry => some (entry.kind, entry.attr, some entry.effectiveVersion)
      | none => none

private def baselineSnapshot (state : State) (scope : Provider.UserScope)
    (generation : UInt64) : Provider.Snapshot :=
  match snapshotFor? state scope with
  | some existing => existing
  | none => Provider.Snapshot.ofState state.provider scope generation

private def reconcileBindings (oldSnap newSnap : Provider.Snapshot) :
    List (Provider.Path × NodeId) → List (Provider.Path × NodeId) × List NodeId
  | [] => ([], [])
  | (path, nodeId) :: rest =>
    let (kept, retired) := reconcileBindings oldSnap newSnap rest
    if path.isEmpty || pathFingerprint oldSnap path == pathFingerprint newSnap path then
      ((path, nodeId) :: kept, retired)
    else
      (kept, nodeId :: retired)

private def addUniqueBindings (existing : List NodeId) (added : List NodeId) : List NodeId :=
  added.foldl (fun acc nodeId =>
    if acc.any (fun present => present == nodeId) then acc else acc ++ [nodeId]) existing

/-- Atomically install `snapshot` for its scope. Bindings for unchanged surviving logical paths
keep their node identifiers; bindings for changed or removed paths are dropped and their old node
identifiers are recorded permanently retired, so they are never reused and a changed path
allocates a fresh identifier on its next found resolution. The root path's binding is preserved.
-/
def installSnapshot (state : State) (snapshot : Provider.Snapshot) : State :=
  let scope := snapshot.scope
  let oldSnap := baselineSnapshot state scope snapshot.generation
  let (nodes, retired) := reconcileBindings oldSnap snapshot state.nodes
  { state with
    nodes := nodes
    retiredNodeIds := addUniqueBindings state.retiredNodeIds retired
    snapshots :=
      snapshot :: state.snapshots.filter (fun existing => existing.scope != scope) }

/-- Atomically refresh the installed snapshot for `scope` against `desired` and install it. When
no snapshot is installed for `scope`, the desired state is installed as a generation-zero
snapshot. Reconciliation with the existing logical-path bindings follows `installSnapshot`.
Returns the next state and the provider refresh report. -/
def refreshSnapshot (state : State) (scope : Provider.UserScope)
    (desired : Provider.State) : State × Provider.RefreshReport :=
  match snapshotFor? state scope with
  | some current =>
    let (next, report) := Provider.Snapshot.refresh current desired
    (installSnapshot state next, report)
  | none =>
    let snapshot := Provider.Snapshot.ofState desired scope 0
    (installSnapshot state snapshot, { generation := snapshot.generation })

private def resolveSnapshotResult (state : State) (path : Provider.Path)
    (result : Provider.Resolution) : State × ResolveResult :=
  match result with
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

private def resolveNodeWithSnapshot (state : State) (snapshot? : Option Provider.Snapshot)
    (scope : Provider.UserScope) (path : Provider.Path) : State × ResolveResult :=
  match snapshot? with
  | some snapshot =>
    resolveSnapshotResult state path (Provider.Snapshot.resolve snapshot path).1
  | none =>
    resolveSnapshotResult state path (Provider.resolve state.provider scope path)

/-- Resolve a logical path for a user scope using the installed snapshot for that scope when one
is present, else the static provider state, allocating or reusing the stable node identifier on a
found target. Pending and not-found resolutions allocate no node identifier. -/
def resolveNode (state : State) (scope : Provider.UserScope) (path : Provider.Path) :
    State × ResolveResult :=
  resolveNodeWithSnapshot state (snapshotFor? state scope) scope path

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
  | .open _openIn =>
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
            let (stateListed, entries, error?) :=
              match listResult with
              | .error errno =>
                (state', ([] : List Dirent), (some errno : Option Errno))
              | .ok entries =>
                let (stateIndexed, indexed) : State × List (Nat × Dirent) :=
                  buildDirents path entries state'
                (stateIndexed, indexed.map (fun item : Nat × Dirent => item.2),
                  (none : Option Errno))
            let stream : DirStream :=
              { fh := fh, nodeId := node.id, entries := entries, error? := error? }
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
      match resolveNodeWithSnapshot state snapshot? scope path with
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

end Mem

end Fuse
