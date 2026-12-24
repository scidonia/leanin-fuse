import WritableProjection.Types
import WritableProjection.Locks
import WritableProjection.Files
import Fuse.Mem
import LeanIn.Runtime.Blocking
import LeanIn.Task.Error
import LeanIn.Task.Sync

/-!
# `WritableProjection.Service`

The composed writable-projection service over public `Fuse.Provider`, `Fuse.Mem`, and
`Fuse.Projection` values and LeanIn runtime primitives.

Every request follows the order: closed check, metadata-target resolution for `.metadata.json`
targets (with write-intent refusal `EROFS` before metadata work, policy override check, fresh
`MetadataSource` load, render and persist under `cacheRoot/users/<uid>/<gid>/...`, and per-open
snapshot pinning; reached by `LOOKUP`, attribute queries including `STATX`, `OPEN`, `OPENDIR`,
and read `ACCESS`), write-intent-open promotion on a backing path (fresh write authorization,
download-on-miss through `RemoteStorage.fetch` when needed, persistence of the per-user cache file,
and installation of a writable virtual shadow entry), delegation to `Fuse.Mem.handleRequest`, and
write-through reconciliation of changed provider entries to `RemoteStorage` and the persistent cache
files.

The request header supplies both the `UserScope` used for cache and remote keys and the
`Credential` used for authorization. Denied requests and unauthorized write-intent opens perform no
fetch, metadata load, remote write, cache write, or counter increment other than the relevant
refusal counter.

Shared state is a short non-awaiting record under a `Std.Mutex`; waiting uses LeanIn
`Task.Sync.Mutex` and `Task.Async`, and blocking work runs on the `BlockingPool` through
`Runtime.spawnBlockingE`.
-/

namespace WritableProjection

open Fuse
open Fuse.Provider
open Fuse.Projection

private structure CoreState where
  mem : Fuse.Mem.State
  stats : Stats := {}
  closed : Bool := false

/-- The composed writable-projection service: configuration, injected remote storage and metadata
source, blocking pool, hooks, keyed locks, cache administration lock, and mutable state. -/
structure Service where
  private config : Config
  private remote : RemoteStorage
  private metadataSource : MetadataSource
  private pool : LeanIn.Runtime.BlockingPool
  private hooks : LeanIn.Runtime.Hooks
  private keyedLocks : KeyedLocks
  private admin : CacheAdmin
  private state : Std.Mutex CoreState

namespace Service

private def modifyState {α : Type} (service : Service)
    (f : CoreState → α × CoreState) : LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO <| service.state.atomically do
    let st ← get
    let (out, st') := f st
    set st'
    pure out

private def readState {α : Type} (service : Service) (f : CoreState → α) :
    LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO <| service.state.atomically do
    pure (f (← get))

private def modifyStats (service : Service) (f : Stats → Stats) :
    LeanIn.Task.Async Unit :=
  service.modifyState fun st => ((), { st with stats := f st.stats })

private def isPermissionErrno : Fuse.Errno → Bool
  | .acces | .perm | .rofs => true
  | _ => false

/-- Create a service over a configuration, remote storage, and metadata source. Refuses an invalid
configuration with `IO.Error.userError`; requests after `close` return `EIO`. -/
def new (config : Config) (remote : RemoteStorage) (metadataSource : MetadataSource) :
    IO Service := do
  if !config.valid then
    let detail :=
      if config.blockingWorkers == 0 then
        s!"blockingWorkers must be positive (got {config.blockingWorkers})"
      else
        "cacheRoot must not be empty"
    throw (ServiceError.invalidConfig detail).toIOError
  let state ← Std.Mutex.new ({ mem := Fuse.Mem.empty } : CoreState)
  let keyedLocks ← KeyedLocks.new
  let admin ← CacheAdmin.new
  let hooks ← LeanIn.Runtime.Hooks.new
  let pool ← LeanIn.Runtime.BlockingPool.new config.blockingWorkers
  pure
    { config := config
      remote := remote
      metadataSource := metadataSource
      pool := pool
      hooks := hooks
      keyedLocks := keyedLocks
      admin := admin
      state := state }

/-- Close the service idempotently: the first call marks it closed and shuts down and waits for
the blocking pool. Requests started after `close` return `EIO` without cache, remote, or metadata
work. -/
def close (service : Service) : IO Unit := do
  let shouldClose ← service.state.atomically do
    let st ← get
    if st.closed then
      pure false
    else
      set { st with closed := true }
      pure true
  if shouldClose then
    LeanIn.Runtime.BlockingPool.shutdownAndWait service.pool

/-- Read the current observable counters. -/
def stats (service : Service) : IO Stats :=
  service.state.atomically do
    pure (← get).stats

private def findStoredEntry? (provider : Provider.State) (path : Provider.Path) :
    Option Provider.Entry :=
  match provider.shadowEntries.find? (fun entry => entry.path == path) with
  | some entry => some entry
  | none => provider.baseEntries.find? (fun entry => entry.path == path)

private def cacheHasPath (state : Fuse.Mem.State) (path : Provider.Path) : Bool :=
  state.provider.cache.any (fun entry => entry.path == path)

private def cacheHasScopePath (state : Fuse.Mem.State) (scope : Provider.UserScope)
    (path : Provider.Path) : Bool :=
  state.provider.cache.any (fun entry =>
    entry.scope == scope && entry.path == path)

private def cacheNonEmpty (state : Fuse.Mem.State) : Bool :=
  state.provider.cache.any (fun _ => true)

/-- Apply a setup change under the cache administration mutex. When `update` reports that model
cache state was invalidated or replaced, bump the cache generation and perform the persistent file
deletions while still holding the mutex; a pure registration performs neither. A deletion failure
returns `EIO` after the state update and generation bump have been applied. -/
private def adminApply (service : Service)
    (update : CoreState → Bool × CoreState)
    (deleteFiles : LeanIn.Task.Async (Except Fuse.Errno Unit)) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.admin.withLock do
    let closed ← service.readState fun st => st.closed
    if closed then
      pure (.error .io)
    else
      let shouldClear ← service.modifyState fun st =>
        let (clear, st') := update st
        (clear, st')
      if shouldClear then
        let _ ← LeanIn.Task.Async.ofIO service.admin.bump
        let _ ← service.modifyStats fun s =>
          { s with invalidations := s.invalidations + 1 }
        deleteFiles
      else
        pure (.ok ())

/-- Apply an unconditional invalidation under the cache administration mutex: update the provider
state, bump the cache generation, and perform the persistent deletions. -/
private def adminInvalidate (service : Service)
    (update : CoreState → CoreState)
    (deleteFiles : LeanIn.Task.Async (Except Fuse.Errno Unit)) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminApply (fun st => (true, update st)) deleteFiles

/-- Replace any base entry at `entry.path` with `entry`. Persistent cache files for that path across
all scopes are removed, and the cache generation bumps, when prior model cache entries exist at the
path or the effective stored entry (shadow over base) changes; registering on a fresh model
preserves existing persistent files. -/
def putBaseEntry (service : Service) (entry : Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminApply
    (fun st =>
      let updated := Fuse.Mem.putBaseEntry st.mem entry
      let shouldClear :=
        cacheHasPath st.mem entry.path ||
        match findStoredEntry? st.mem.provider entry.path,
              findStoredEntry? updated.provider entry.path with
        | some before, some after => before != after
        | _, _ => false
      (shouldClear, { st with mem := updated }))
    (Files.removeCacheFileAcrossScopes service.pool service.hooks service.config entry.path)

/-- Replace any shadow entry at `entry.path` with `entry`. Persistent cache files for that path
across all scopes are removed, and the cache generation bumps, when prior model cache entries exist
at the path or the effective stored entry before and after differs; registering on a fresh model
preserves existing persistent files. -/
def putShadowEntry (service : Service) (entry : Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminApply
    (fun st =>
      let updated := Fuse.Mem.putShadowEntry st.mem entry
      let shouldClear :=
        cacheHasPath st.mem entry.path ||
        match findStoredEntry? st.mem.provider entry.path,
              findStoredEntry? updated.provider entry.path with
        | some before, some after => before != after
        | _, _ => false
      (shouldClear, { st with mem := updated }))
    (Files.removeCacheFileAcrossScopes service.pool service.hooks service.config entry.path)

/-- Append a remap rule. When prior model cache state is non-empty, every scope's persistent cache
tree is removed and the cache generation bumps; a pure registration on an empty model cache performs
neither. -/
def putRemap (service : Service) (rule : Provider.RemapRule) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminApply
    (fun st =>
      let shouldClear := cacheNonEmpty st.mem
      let mem := Fuse.Mem.putRemap st.mem rule
      (shouldClear, { st with mem := mem }))
    (Files.removeAllScopeTrees service.pool service.hooks service.config)

/-- Replace the policy override at `path`. Persistent cache files at that exact path across all
scopes are removed, and the cache generation bumps, when prior model cache entries exist at the path
or an existing policy record at the path differs from the new policy; registering on a fresh model
preserves existing persistent files. -/
def putPolicy (service : Service) (path : Provider.Path) (policy : OpenPolicy) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminApply
    (fun st =>
      let updated := Fuse.Mem.putPolicy st.mem path policy
      let shouldClear :=
        cacheHasPath st.mem path ||
        match st.mem.provider.policies.find? (fun record => record.path == path) with
        | some record => record.policy != policy
        | none => false
      (shouldClear, { st with mem := updated }))
    (Files.removeCacheFileAcrossScopes service.pool service.hooks service.config path)

/-- Replace metadata for `(scope, dir)` in the provider state. The persistent metadata cache file
for `(scope, dir ++ [".metadata.json"])` is removed, and the cache generation bumps, when prior
model cache entries exist for that metadata path or an existing metadata record differs; registering
on a fresh model preserves existing persistent metadata files. -/
def putMetadata (service : Service) (scope : Provider.UserScope) (dir : Provider.Path)
    (metadata : Provider.Metadata) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  let metadataPath := metadataStoragePath dir
  service.adminApply
    (fun st =>
      let updated := Fuse.Mem.putMetadata st.mem scope dir metadata
      let shouldClear :=
        cacheHasScopePath st.mem scope metadataPath ||
        match st.mem.provider.metadata.find?
            (fun record => record.scope == scope && record.path == dir) with
        | some record => record.metadata != metadata
        | none => false
      (shouldClear, { st with mem := updated }))
    (Files.removeCacheFileForScope service.pool service.hooks service.config scope
      metadataPath)

/-- Remove the model cache entry and persistent cache file for one `(scope, path)`
unconditionally. -/
def invalidate (service : Service) (scope : Provider.UserScope) (path : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminInvalidate
    (fun st => { st with mem := Fuse.Mem.invalidate st.mem scope path })
    (Files.removeCacheFileForScope service.pool service.hooks service.config scope path)

/-- Remove every model cache entry and the persistent cache tree for one scope unconditionally,
leaving other scopes' entries and files untouched. -/
def invalidateScope (service : Service) (scope : Provider.UserScope) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.adminInvalidate
    (fun st => { st with mem := Fuse.Mem.invalidateScope st.mem scope })
    (Files.removeScopeTree service.pool service.hooks service.config scope)

private def openFlagsWriteIntent (flags : UInt32) : Bool :=
  isWriteIntentOpen flags

private def requestWriteIntent : RequestBody → Bool
  | .open openIn => openFlagsWriteIntent openIn.flags
  | .opendir openIn => openFlagsWriteIntent openIn.flags
  | _ => false

private def metadataStorageInfo? (provider : Provider.State) (logicalPath : Provider.Path) :
    Option (Provider.Path × Provider.Path) :=
  if !Provider.Path.isNormal logicalPath then
    none
  else
    let storagePath := Provider.applyRemap provider.remaps logicalPath
    match storagePath.reverse with
    | name :: revRest =>
      if name == Provider.metadataFileName then
        let dir := revRest.reverse
        match findStoredEntry? provider dir with
        | some entry =>
          match entry.kind with
          | .directory => some (storagePath, dir)
          | _ => none
        | none => none
      else
        none
    | [] => none

private def decodeLookupName? (name : ByteArray) : Option String :=
  match String.fromUTF8? name with
  | none => none
  | some decoded =>
    if decoded == "" || decoded == "." || decoded == ".." ||
        decoded.toList.any (fun c => c == '/') then
      none
    else
      some decoded

private def metadataRequestTarget? (state : Fuse.Mem.State) (request : Fuse.Request)
    (scope : Provider.UserScope) : Option (Provider.Path × Provider.Path) :=
  let provider := state.provider
  match request.body with
  | .lookup name =>
    match decodeLookupName? name with
    | none => none
    | some childName =>
      match Fuse.Mem.nodePath? state request.header.nodeid with
      | none => none
      | some parentPath =>
        match Provider.resolve provider scope parentPath with
        | .found parent _ =>
          match parent.kind with
          | .directory => metadataStorageInfo? provider (parentPath ++ [childName])
          | _ => none
        | _ => none
  | .getattr _ | .open _ | .opendir _ | .statx _ =>
    match Fuse.Mem.nodePath? state request.header.nodeid with
    | none => none
    | some path => metadataStorageInfo? provider path
  | .access accessIn =>
    if (accessIn.mask &&& 2) != 0 then
      none
    else
      match Fuse.Mem.nodePath? state request.header.nodeid with
      | none => none
      | some path => metadataStorageInfo? provider path
  | _ => none

private def policyDenyAt (state : Fuse.Mem.State) (storagePath : Provider.Path) :
    Option Fuse.Errno :=
  match state.provider.policies.find? (fun record => record.path == storagePath) with
  | some record =>
    match record.policy with
    | .deny errno => some errno
    | _ => none
  | none => none

private structure MetadataSnapshot where
  closed : Bool
  deny : Option Fuse.Errno
  metadata : Option Provider.Metadata
  cached : Bool

private def metadataSnapshot (state : Fuse.Mem.State) (closed : Bool)
    (scope : Provider.UserScope) (dir : Provider.Path) (storagePath : Provider.Path) :
    MetadataSnapshot :=
  let metadata? :=
    match state.provider.metadata.find?
        (fun record => record.scope == scope && record.path == dir) with
    | some record => some record.metadata
    | none => none
  let cached :=
    match metadata? with
    | none => false
    | some metadata =>
      match state.provider.cache.find?
          (fun entry => entry.scope == scope && entry.path == storagePath) with
      | some entry => entry.version == metadata.version
      | none => false
  { closed := closed
    deny := policyDenyAt state storagePath
    metadata := metadata?
    cached := cached }

private def ensureMetadataCachedLocked (service : Service) (scope : Provider.UserScope)
    (dir : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let storagePath := metadataStoragePath dir
  let snapshot ← service.readState fun st =>
    metadataSnapshot st.mem st.closed scope dir storagePath
  if snapshot.closed then
    pure (.error .io)
  else
    match snapshot.deny with
    | some errno => pure (.error errno)
    | none =>
      match snapshot.metadata with
      | none => pure (.ok ())
      | some metadata =>
        if snapshot.cached then
          pure (.ok ())
        else
          match cachePath? service.config scope storagePath with
          | none => pure (.error .inval)
          | some file =>
            let rendered := Provider.Metadata.renderJson metadata
            let existing ← Files.readFileBytes? service.pool service.hooks file
            match existing with
            | .error errno => pure (.error errno)
            | .ok existingOpt =>
              let identical :=
                match existingOpt with
                | some bytes => bytes == rendered
                | none => false
              if identical then
                let _ ← service.modifyState fun st =>
                  let mem :=
                    Fuse.Mem.markCached st.mem scope storagePath metadata.version
                  ((), { st with
                         mem := mem
                         stats := { st.stats with
                           cacheHits := st.stats.cacheHits + 1 } })
                pure (.ok ())
              else
                let written ← Files.atomicWrite service.pool service.hooks file rendered
                match written with
                | .error errno => pure (.error errno)
                | .ok () =>
                  let _ ← service.modifyState fun st =>
                    let mem :=
                      Fuse.Mem.markCached st.mem scope storagePath metadata.version
                    ((), { st with
                           mem := mem
                           stats := { st.stats with
                             metadataPersists := st.stats.metadataPersists + 1 } })
                  pure (.ok ())

private partial def resolveMetadataAttempt (service : Service)
    (scope : Provider.UserScope) (storagePath dir : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let deny? ← service.readState fun st => policyDenyAt st.mem storagePath
  match deny? with
  | some errno =>
    let _ ← service.modifyStats fun s =>
      { s with permissionRefusals := s.permissionRefusals + 1 }
    pure (.error errno)
  | none =>
    let generationBefore ← LeanIn.Task.Async.ofIO service.admin.current
    let _ ← service.modifyStats fun s => { s with metadataLoads := s.metadataLoads + 1 }
    let loaded ← LeanIn.Runtime.spawnBlockingE service.pool service.hooks
      (service.metadataSource.load scope dir)
    match loaded with
    | .error error => pure (.error (mapIOError error))
    | .ok (.error errno) => pure (.error errno)
    | .ok (.ok metadataOpt) =>
      let outcome ← service.admin.withLock do
        let generationNow ← LeanIn.Task.Async.ofIO service.admin.current
        if generationNow != generationBefore then
          pure (.ok (false : Bool))
        else
          let denyNow? ← service.readState fun st => policyDenyAt st.mem storagePath
          match denyNow? with
          | some errno =>
            let _ ← service.modifyStats fun s =>
              { s with permissionRefusals := s.permissionRefusals + 1 }
            pure (.error errno)
          | none =>
            match metadataOpt with
            | none => pure ()
            | some metadata =>
              let _ ← service.modifyState fun st =>
                let stored :=
                  match st.mem.provider.metadata.find?
                      (fun record => record.scope == scope && record.path == dir) with
                  | some record => some record.metadata
                  | none => none
                let mem :=
                  match stored with
                  | some existing =>
                    if existing == metadata then st.mem
                    else Fuse.Mem.putMetadata st.mem scope dir metadata
                  | none => Fuse.Mem.putMetadata st.mem scope dir metadata
                ((), { st with mem := mem })
              pure ()
            let ensured ← ensureMetadataCachedLocked service scope dir
            match ensured with
            | .error errno => pure (.error errno)
            | .ok () => pure (.ok (true : Bool))
      match outcome with
      | .error errno => pure (.error errno)
      | .ok false => resolveMetadataAttempt service scope storagePath dir
      | .ok true => pure (.ok ())

private def resolveRequestMetadata (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let target? ← service.readState fun st =>
    metadataRequestTarget? st.mem request scope
  match target? with
  | none => pure (.ok ())
  | some (storagePath, dir) =>
    let deny? ← service.readState fun st => policyDenyAt st.mem storagePath
    match deny? with
    | some errno =>
      let _ ← service.modifyStats fun s =>
        { s with permissionRefusals := s.permissionRefusals + 1 }
      pure (.error errno)
    | none =>
      service.keyedLocks.withLock (scope, storagePath) do
        resolveMetadataAttempt service scope storagePath dir

private def persistMetadataMiss (service : Service) (scope : Provider.UserScope)
    (dir : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let storagePath := metadataStoragePath dir
  service.keyedLocks.withLock (scope, storagePath) do
    service.admin.withLock do
      ensureMetadataCachedLocked service scope dir

private def storedBackingSize? (state : Fuse.Mem.State) (storagePath : Provider.Path) :
    Option UInt64 :=
  let entry? :=
    match state.provider.shadowEntries.find?
        (fun entry => entry.path == storagePath) with
    | some entry => some entry
    | none =>
      state.provider.baseEntries.find? (fun entry => entry.path == storagePath)
  match entry? with
  | some entry =>
    match entry.kind with
    | .backing _ => some entry.attr.size
    | _ => none
  | none => none

private partial def ensureBackingCachedLocked (service : Service)
    (scope : Provider.UserScope) (storagePath : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let plan ← service.admin.withLock do
    let closed ← service.readState fun st => st.closed
    if closed then
      pure (.error .io)
    else
      let (cached, backingSize?) ← service.readState fun st =>
        let cached :=
          st.mem.provider.cache.any
            (fun entry => entry.scope == scope && entry.path == storagePath)
        (cached, storedBackingSize? st.mem storagePath)
      if cached then
        let _ ← service.modifyStats fun s => { s with cacheHits := s.cacheHits + 1 }
        pure (.ok (none : Option (Nat × UInt64)))
      else
        match backingSize? with
        | none => pure (.error .noent)
        | some size =>
          match cachePath? service.config scope storagePath with
          | none => pure (.error .inval)
          | some file =>
            let sizeResult ← Files.regularFileSize? service.pool service.hooks file
            match sizeResult with
            | .error errno => pure (.error errno)
            | .ok none =>
              let generation ← LeanIn.Task.Async.ofIO service.admin.current
              pure (.ok (some (generation, size)))
            | .ok (some fileSize) =>
              if fileSize == size then
                let _ ← service.modifyState fun st =>
                  let mem := Fuse.Mem.markCached st.mem scope storagePath 0
                  ((), { st with
                         mem := mem
                         stats := { st.stats with cacheHits := st.stats.cacheHits + 1 } })
                pure (.ok none)
              else
                let generation ← LeanIn.Task.Async.ofIO service.admin.current
                pure (.ok (some (generation, size)))
  match plan with
  | .error errno => pure (.error errno)
  | .ok none => pure (.ok ())
  | .ok (some (generation, size)) =>
    let _ ← service.modifyStats fun s => { s with fetches := s.fetches + 1 }
    let fetched ← LeanIn.Runtime.spawnBlockingE service.pool service.hooks
      (service.remote.fetch scope storagePath size)
    match fetched with
    | .error error =>
      let _ ← service.modifyStats fun s =>
        { s with fetchFailures := s.fetchFailures + 1 }
      pure (.error (mapIOError error))
    | .ok (.error errno) =>
      let _ ← service.modifyStats fun s =>
        { s with fetchFailures := s.fetchFailures + 1 }
      pure (.error errno)
    | .ok (.ok bytes) =>
      if UInt64.ofNat bytes.size != size then
        let _ ← service.modifyStats fun s =>
          { s with fetchFailures := s.fetchFailures + 1 }
        pure (.error .io)
      else
        let persisted ← service.admin.withLock do
          let closed ← service.readState fun st => st.closed
          if closed then
            pure (.error .io)
          else
            let generationNow ← LeanIn.Task.Async.ofIO service.admin.current
            if generationNow != generation then
              pure (.ok (false : Bool))
            else
              match cachePath? service.config scope storagePath with
              | none => pure (.error .inval)
              | some file =>
                let written ← Files.atomicWrite service.pool service.hooks file bytes
                match written with
                | .error errno => pure (.error errno)
                | .ok () =>
                  let _ ← service.modifyState fun st =>
                    let mem := Fuse.Mem.markCached st.mem scope storagePath 0
                    ((), { st with mem := mem })
                  pure (.ok (true : Bool))
        match persisted with
        | .error errno => pure (.error errno)
        | .ok false =>
          ensureBackingCachedLocked service scope storagePath
        | .ok true => pure (.ok ())

private def ensureBackingCached (service : Service) (scope : Provider.UserScope)
    (storagePath : Provider.Path) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.keyedLocks.withLock (scope, storagePath) do
    ensureBackingCachedLocked service scope storagePath

private def releaseOpenHandle (service : Service) (fh : UInt64) :
    LeanIn.Task.Async Unit := do
  let _ ← service.modifyState fun st =>
    let handles := HandleTable.releaseHandle st.mem.handles fh
    ((), { st with mem := { st.mem with handles := handles } })
  pure ()

private def satisfyMiss (service : Service) (scope : Provider.UserScope)
    (miss : Provider.CacheMissAction) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  match miss with
  | .none => pure (.ok ())
  | .fetchBacking storagePath _ _ =>
    ensureBackingCached service scope storagePath
  | .generateMetadata _ dir =>
    persistMetadataMiss service scope dir

private def handleReadOpen (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) (cred : Credential) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let opened ← LeanIn.Task.Async.ofIO <| service.state.atomically do
    let st ← get
    if st.closed then
      pure (Except.error (.io : Fuse.Errno) :
        Except Fuse.Errno (Provider.Path × Fuse.Mem.OpenResult))
    else
      match Fuse.Mem.nodePath? st.mem request.header.nodeid with
      | none => pure (Except.error .noent)
      | some logicalPath =>
        let result := Fuse.Mem.openPath st.mem scope cred logicalPath
        set { st with mem := result.state }
        pure (Except.ok (logicalPath, result))
  match opened with
  | .error errno => pure (.error errno)
  | .ok (_logicalPath, result) =>
    match result.outcome with
    | .denied errno =>
      if isPermissionErrno errno then
        let _ ← service.modifyStats fun s =>
          { s with permissionRefusals := s.permissionRefusals + 1 }
      pure (.error errno)
    | .passthrough backingId =>
      let missResult ← satisfyMiss service scope result.miss
      match missResult with
      | .error errno =>
        match result.fh with
        | some fh => releaseOpenHandle service fh
        | none => pure ()
        pure (.error errno)
      | .ok () =>
        let _ ←
          match result.miss with
          | .none =>
            service.modifyStats fun s => { s with cacheHits := s.cacheHits + 1 }
          | _ => pure ()
        let fh := result.fh.getD 0
        pure (.ok (Fuse.Reply.open
          { fh := fh, openFlags := 0, backingId := backingId }))
    | .virtual _snapshot =>
      let missResult ← satisfyMiss service scope result.miss
      match missResult with
      | .error errno =>
        match result.fh with
        | some fh => releaseOpenHandle service fh
        | none => pure ()
        pure (.error errno)
      | .ok () =>
        let fh := result.fh.getD 0
        pure (.ok (Fuse.Reply.open
          { fh := fh, openFlags := 0, backingId := 0 }))
    | .writable _content _append =>
      match result.fh with
      | some fh => releaseOpenHandle service fh
      | none => pure ()
      pure (.error .rofs)

private def writeAuthorized (policy : OpenPolicy) (attr : NodeAttr)
    (cred : Credential) : Except Fuse.Errno Unit :=
  match policy with
  | .allow => .ok ()
  | .deny errno => .error errno
  | .mode =>
    let bit : UInt32 :=
      if cred.uid == attr.uid then 0x80
      else if cred.gid == attr.gid then 0x10
      else 0x2
    if (attr.mode &&& bit) != 0 then .ok () else .error .acces

/-- On a write-intent open whose target resolves to a backing entry, authorize the write freshly,
ensure the backing file is downloaded and cached, and install a writable virtual shadow entry
carrying the downloaded bytes so the subsequent `Fuse.Mem.handleRequest` open uses the public
writable-virtual path. Returns `.ok true` when a promotion occurred and `.ok false` otherwise. -/
private def promoteBackingForWrite (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) (cred : Credential) :
    LeanIn.Task.Async (Except Fuse.Errno Bool) := do
  let target? ← service.readState fun st =>
    match Fuse.Mem.nodePath? st.mem request.header.nodeid with
    | none => none
    | some logicalPath =>
      match Provider.resolve st.mem.provider scope logicalPath with
      | .found target _ =>
        some (Provider.applyRemap st.mem.provider.remaps logicalPath, target)
      | _ => none
  match target? with
  | none => pure (.ok false)
  | some (storagePath, target) =>
    match target.kind with
    | .directory => pure (.ok false)
    | .virtual _ => pure (.ok false)
    | .backing _ =>
      match writeAuthorized target.openPolicy target.attr cred with
      | .error errno =>
        let _ ← service.modifyStats fun s =>
          { s with permissionRefusals := s.permissionRefusals + 1 }
        pure (.error errno)
      | .ok () =>
        let ensured ← service.keyedLocks.withLock (scope, storagePath) do
          ensureBackingCachedLocked service scope storagePath
        match ensured with
        | .error errno => pure (.error errno)
        | .ok () =>
          match cachePath? service.config scope storagePath with
          | none => pure (.error .inval)
          | some file =>
            let readResult ← Files.readFileBytes? service.pool service.hooks file
            match readResult with
            | .error errno => pure (.error errno)
            | .ok none => pure (.error .noent)
            | .ok (some bytes) =>
              let installed ← service.admin.withLock do
                let closed ← service.readState fun st => st.closed
                if closed then
                  pure (.error (.io : Fuse.Errno))
                else
                  let snapshot ← service.readState fun st =>
                    match findStoredEntry? st.mem.provider storagePath with
                    | some entry =>
                      match entry.kind with
                      | .backing _ => some entry
                      | _ => none
                    | none => none
                  match snapshot with
                  | none => pure (.error .inval)
                  | some stored =>
                    if UInt64.ofNat bytes.size != stored.attr.size then
                      pure (.error .io)
                    else
                      let content : VirtualContent := { version := 1, data := bytes }
                      let attr : NodeAttr :=
                        { stored.attr with size := UInt64.ofNat bytes.size }
                      let entry : Provider.Entry :=
                        { path := storagePath
                          kind := .virtual content
                          attr := attr
                          openPolicy := stored.openPolicy
                          writable := true
                          symlinkTarget := stored.symlinkTarget
                          xattrs := stored.xattrs
                          linkGroup := stored.linkGroup }
                      let _ ← service.modifyState fun st =>
                        let mem := Fuse.Mem.putShadowEntry st.mem entry
                        let mem := Fuse.Mem.markCached mem scope storagePath 0
                        ((), { st with mem := mem })
                      pure (.ok ())
              match installed with
              | .error errno => pure (.error errno)
              | .ok () => pure (.ok true)

-- Write-through reconciliation -------------------------------------------------------------

private def effectiveEntryList (provider : Provider.State) : List Provider.Entry :=
  let paths :=
    (provider.shadowEntries.map (fun entry => entry.path) ++
      provider.baseEntries.map (fun entry => entry.path)).foldl
      (fun acc path => if acc.contains path then acc else acc ++ [path]) []
  paths.filterMap (Provider.findEntry? provider)

private def atOrBelow (pre path : Provider.Path) : Bool :=
  Provider.Path.isPrefix pre path

private def bumpWriteThroughFailures (service : Service) : LeanIn.Task.Async Unit :=
  service.modifyStats fun s =>
    { s with writeThroughFailures := s.writeThroughFailures + 1 }

private def writeThroughPut (service : Service) (scope : Provider.UserScope)
    (path : Provider.Path) (bytes : ByteArray) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let remoteResult ← LeanIn.Runtime.spawnBlockingE service.pool service.hooks
    (service.remote.put scope path bytes)
  match remoteResult with
  | .error _ =>
    bumpWriteThroughFailures service
    pure (.error .io)
  | .ok (.error errno) =>
    bumpWriteThroughFailures service
    pure (.error errno)
  | .ok (.ok ()) =>
    match cachePath? service.config scope path with
    | none =>
      bumpWriteThroughFailures service
      pure (.error .inval)
    | some file =>
      service.admin.withLock do
        let closed ← service.readState fun st => st.closed
        if closed then
          bumpWriteThroughFailures service
          pure (.error .io)
        else
          let written ← Files.atomicWrite service.pool service.hooks file bytes
          match written with
          | .error errno =>
            bumpWriteThroughFailures service
            pure (.error errno)
          | .ok () =>
            let _ ← service.modifyState fun st =>
              let mem := Fuse.Mem.markCached st.mem scope path 0
              ((), { st with
                     mem := mem
                     stats := { st.stats with
                       writeThroughs := st.stats.writeThroughs + 1 } })
            pure (.ok ())

private def writeThroughDelete (service : Service) (scope : Provider.UserScope)
    (path : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let remoteResult ← LeanIn.Runtime.spawnBlockingE service.pool service.hooks
    (service.remote.delete scope path)
  match remoteResult with
  | .error _ =>
    bumpWriteThroughFailures service
    pure (.error .io)
  | .ok (.error errno) =>
    bumpWriteThroughFailures service
    pure (.error errno)
  | .ok (.ok ()) =>
    service.admin.withLock do
      let closed ← service.readState fun st => st.closed
      if closed then
        bumpWriteThroughFailures service
        pure (.error .io)
      else
        let removed ← Files.removeCacheFileForScope service.pool service.hooks
          service.config scope path
        match removed with
        | .error errno =>
          bumpWriteThroughFailures service
          pure (.error errno)
        | .ok () =>
          let _ ← service.modifyState fun st =>
            let mem := Fuse.Mem.invalidate st.mem scope path
            ((), { st with
                   mem := mem
                   stats := { st.stats with
                     writeThroughs := st.stats.writeThroughs + 1 } })
          pure (.ok ())

private def writeThroughMove (service : Service) (scope : Provider.UserScope)
    (oldPath newPath : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let remoteResult ← LeanIn.Runtime.spawnBlockingE service.pool service.hooks
    (service.remote.move scope oldPath newPath)
  match remoteResult with
  | .error _ =>
    bumpWriteThroughFailures service
    pure (.error .io)
  | .ok (.error errno) =>
    bumpWriteThroughFailures service
    pure (.error errno)
  | .ok (.ok ()) =>
    service.admin.withLock do
      let closed ← service.readState fun st => st.closed
      if closed then
        bumpWriteThroughFailures service
        pure (.error .io)
      else
        let moved ← Files.moveCacheFileForScope service.pool service.hooks
          service.config scope oldPath newPath
        match moved with
        | .error errno =>
          bumpWriteThroughFailures service
          pure (.error errno)
        | .ok () =>
          let _ ← service.modifyState fun st =>
            let mem := Fuse.Mem.invalidate st.mem scope oldPath
            let mem := Fuse.Mem.markCached mem scope newPath 0
            ((), { st with
                   mem := mem
                   stats := { st.stats with
                     writeThroughs := st.stats.writeThroughs + 1 } })
          pure (.ok ())

private def writeThroughRemoveTree (service : Service) (scope : Provider.UserScope)
    (path : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.admin.withLock do
    let closed ← service.readState fun st => st.closed
    if closed then
      bumpWriteThroughFailures service
      pure (.error .io)
    else
      let removed ← Files.removeCacheTreeForScope service.pool service.hooks
        service.config scope path
      match removed with
      | .error errno =>
        bumpWriteThroughFailures service
        pure (.error errno)
      | .ok () => pure (.ok ())

private def writeThroughRemoveMetadata (service : Service) (scope : Provider.UserScope)
    (dir : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.admin.withLock do
    let closed ← service.readState fun st => st.closed
    if closed then
      bumpWriteThroughFailures service
      pure (.error .io)
    else
      let removed ← Files.removeCacheFileForScope service.pool service.hooks
        service.config scope (metadataStoragePath dir)
      match removed with
      | .error errno =>
        bumpWriteThroughFailures service
        pure (.error errno)
      | .ok () => pure (.ok ())

private def writeThroughMoveMetadata (service : Service) (scope : Provider.UserScope)
    (oldDir newDir : Provider.Path) : LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  service.admin.withLock do
    let closed ← service.readState fun st => st.closed
    if closed then
      bumpWriteThroughFailures service
      pure (.error .io)
    else
      let moved ← Files.moveCacheFileForScope service.pool service.hooks service.config
        scope (metadataStoragePath oldDir) (metadataStoragePath newDir)
      match moved with
      | .error errno =>
        bumpWriteThroughFailures service
        pure (.error errno)
      | .ok () => pure (.ok ())

private inductive ContentProjection where
  | regular (bytes : ByteArray)
  | symlink (bytes : ByteArray)
  deriving BEq

private def contentProjection (entry : Provider.Entry) : Option ContentProjection :=
  match entry.kind, entry.symlinkTarget with
  | .virtual content, none => some (.regular content.data)
  | .virtual _, some target => some (.symlink target)
  | _, _ => none

private def contentProjectionBytes : ContentProjection → ByteArray
  | .regular bytes => bytes
  | .symlink bytes => bytes

private def contentProjectionChanged (prior : Option Provider.Entry) (next : Provider.Entry) : Bool :=
  match contentProjection next with
  | none => false
  | some nextProjection =>
    match prior with
    | none => true
    | some old =>
      match contentProjection old with
      | none => true
      | some oldProjection => oldProjection != nextProjection

private def reconcileAdded (service : Service) (scope : Provider.UserScope)
    (pre : Provider.State) (entries : List Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match entries with
  | [] => pure (.ok ())
  | entry :: rest =>
    if contentProjectionChanged (Provider.findEntry? pre entry.path) entry then
      match contentProjection entry with
      | none => reconcileAdded service scope pre rest
      | some projection =>
        match ← writeThroughPut service scope entry.path (contentProjectionBytes projection) with
        | .error errno => pure (.error errno)
        | .ok () => reconcileAdded service scope pre rest
    else
      reconcileAdded service scope pre rest

private def reconcileRemovedFiles (service : Service) (scope : Provider.UserScope)
    (post : Provider.State) (entries : List Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match entries with
  | [] => pure (.ok ())
  | entry :: rest =>
    match Provider.findEntry? post entry.path with
    | some _ => reconcileRemovedFiles service scope post rest
    | none =>
      match entry.kind with
      | .directory => reconcileRemovedFiles service scope post rest
      | _ =>
        match ← writeThroughDelete service scope entry.path with
        | .error errno => pure (.error errno)
        | .ok () => reconcileRemovedFiles service scope post rest

private def reconcileRemovedDirs (service : Service) (scope : Provider.UserScope)
    (post : Provider.State) (entries : List Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match entries with
  | [] => pure (.ok ())
  | entry :: rest =>
    match Provider.findEntry? post entry.path with
    | some _ => reconcileRemovedDirs service scope post rest
    | none =>
      match entry.kind with
      | .directory =>
        match ← writeThroughRemoveTree service scope entry.path with
        | .error errno => pure (.error errno)
        | .ok () => reconcileRemovedDirs service scope post rest
      | _ => reconcileRemovedDirs service scope post rest

private def reconcileRemovedMetadata (service : Service)
    (postRecords : List Provider.MetadataRecord)
    (records : List Provider.MetadataRecord) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match records with
  | [] => pure (.ok ())
  | record :: rest =>
    let present := postRecords.any (fun existing =>
      existing.scope == record.scope && existing.path == record.path)
    if present then
      reconcileRemovedMetadata service postRecords rest
    else
      match ← writeThroughRemoveMetadata service record.scope record.path with
      | .error errno => pure (.error errno)
      | .ok () => reconcileRemovedMetadata service postRecords rest

private def reconcileGeneric (service : Service) (scope : Provider.UserScope)
    (pre post : Fuse.Mem.State) : LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  let preEntries := effectiveEntryList pre.provider
  let postEntries := effectiveEntryList post.provider
  match ← reconcileAdded service scope pre.provider postEntries with
  | .error errno => pure (.error errno)
  | .ok () =>
    match ← reconcileRemovedFiles service scope post.provider preEntries with
    | .error errno => pure (.error errno)
    | .ok () =>
      match ← reconcileRemovedDirs service scope post.provider preEntries with
      | .error errno => pure (.error errno)
      | .ok () =>
        reconcileRemovedMetadata service post.provider.metadata pre.provider.metadata

private def reconcileRenameFiles (service : Service) (scope : Provider.UserScope)
    (oldStorage newStorage : Provider.Path) (entries : List Provider.Entry) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match entries with
  | [] => pure (.ok ())
  | entry :: rest =>
    if atOrBelow oldStorage entry.path then
      match entry.kind with
      | .directory => reconcileRenameFiles service scope oldStorage newStorage rest
      | _ =>
        let newPath := newStorage ++ entry.path.drop oldStorage.length
        match ← writeThroughMove service scope entry.path newPath with
        | .error errno => pure (.error errno)
        | .ok () => reconcileRenameFiles service scope oldStorage newStorage rest
    else
      reconcileRenameFiles service scope oldStorage newStorage rest

private def reconcileRenameMetadata (service : Service)
    (oldStorage newStorage : Provider.Path) (records : List Provider.MetadataRecord) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match records with
  | [] => pure (.ok ())
  | record :: rest =>
    if atOrBelow oldStorage record.path then
      let newDir := newStorage ++ record.path.drop oldStorage.length
      match ← writeThroughMoveMetadata service record.scope record.path newDir with
      | .error errno => pure (.error errno)
      | .ok () => reconcileRenameMetadata service oldStorage newStorage rest
    else
      reconcileRenameMetadata service oldStorage newStorage rest

private def reconcileRename (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) (pre _post : Fuse.Mem.State)
    (oldNameBytes newNameBytes : ByteArray) (newdir : UInt64) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) := do
  match decodeLookupName? oldNameBytes, decodeLookupName? newNameBytes with
  | some oldName, some newName =>
    match Fuse.Mem.nodePath? pre request.header.nodeid,
          Fuse.Mem.nodePath? pre newdir with
    | some oldParent, some newParent =>
      let oldLogical := oldParent ++ [oldName]
      let newLogical := newParent ++ [newName]
      let oldStorage := Provider.applyRemap pre.provider.remaps oldLogical
      let newStorage := Provider.applyRemap pre.provider.remaps newLogical
      if oldStorage == newStorage then
        pure (.ok ())
      else
        match Provider.findEntry? pre.provider oldStorage with
        | none => pure (.ok ())
        | some oldEntry =>
          let targetPre := Provider.findEntry? pre.provider newStorage
          let preEntries := effectiveEntryList pre.provider
          match targetPre with
          | some _ =>
            match ← writeThroughRemoveTree service scope newStorage with
            | .error errno => pure (.error errno)
            | .ok () =>
              match ← reconcileRenameFiles service scope oldStorage newStorage preEntries with
              | .error errno => pure (.error errno)
              | .ok () =>
                match ← reconcileRenameMetadata service oldStorage newStorage
                    pre.provider.metadata with
                | .error errno => pure (.error errno)
                | .ok () =>
                  match oldEntry.kind with
                  | .directory => writeThroughRemoveTree service scope oldStorage
                  | _ => pure (.ok ())
          | none =>
            match ← reconcileRenameFiles service scope oldStorage newStorage preEntries with
            | .error errno => pure (.error errno)
            | .ok () =>
              match ← reconcileRenameMetadata service oldStorage newStorage
                  pre.provider.metadata with
              | .error errno => pure (.error errno)
              | .ok () =>
                match oldEntry.kind with
                | .directory => writeThroughRemoveTree service scope oldStorage
                | _ => pure (.ok ())
    | _, _ => pure (.ok ())
  | _, _ => pure (.ok ())

private def isMutatingBody : RequestBody → Bool
  | .open _ => true
  | .write _ _ => true
  | .setattr _ => true
  | .create _ _ => true
  | .mkdir _ _ => true
  | .unlink _ => true
  | .rmdir _ => true
  | .rename _ _ _ => true
  | .rename2 _ _ _ => true
  | .symlink _ _ => true
  | .link _ _ => true
  | .mknod _ _ => true
  | .setxattr _ _ _ => true
  | .removexattr _ => true
  | .fallocate _ => true
  | .copyFileRange _ => true
  | _ => false

private def reconcileRequest (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) (pre post : Fuse.Mem.State) :
    LeanIn.Task.Async (Except Fuse.Errno Unit) :=
  match request.body with
  | .rename rename oldName newName =>
    reconcileRename service request scope pre post oldName newName rename.newdir
  | .rename2 rename2 oldName newName =>
    reconcileRename service request scope pre post oldName newName rename2.newdir
  | _ => reconcileGeneric service scope pre post

private def delegateAndReconcile (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let delegated ← LeanIn.Task.Async.ofIO <| service.state.atomically do
    let st ← get
    if st.closed then
      pure (Except.error (.io : Fuse.Errno) :
        Except Fuse.Errno (Fuse.Mem.State × Fuse.Mem.State × Except Fuse.Errno Fuse.Reply))
    else
      let pre := st.mem
      let (mem', reply) := Fuse.Mem.handleRequest st.mem request
      set { st with mem := mem' }
      pure (Except.ok (pre, mem', reply))
  match delegated with
  | .error errno => pure (.error errno)
  | .ok (pre, post, reply) =>
    match reply with
    | .error errno =>
      if isPermissionErrno errno then
        let _ ← service.modifyStats fun s =>
          { s with permissionRefusals := s.permissionRefusals + 1 }
      pure (.error errno)
    | .ok rep =>
      let reconcile ←
        if isMutatingBody request.body then
          reconcileRequest service request scope pre post
        else
          pure (.ok ())
      match reconcile with
      | .error errno => pure (.error errno)
      | .ok () => pure (.ok rep)

private def metadataFlow (service : Service) (request : Fuse.Request)
    (scope : Provider.UserScope) (cred : Credential) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let metadataResult ← resolveRequestMetadata service request scope
  match metadataResult with
  | .error errno => pure (.error errno)
  | .ok () =>
    match request.body with
    | .open openIn =>
      if isWriteIntentOpen openIn.flags then
        let promoted ← promoteBackingForWrite service request scope cred
        match promoted with
        | .error errno => pure (.error errno)
        | .ok _ => delegateAndReconcile service request scope
      else
        handleReadOpen service request scope cred
    | _ =>
      delegateAndReconcile service request scope

/-- Handle one decoded request asynchronously on LeanIn tasks. The order is closed gate,
metadata-target resolution for `.metadata.json` targets (write-intent refusal `EROFS` before
metadata work), write-intent-open promotion on a backing path, fresh read authorization and miss
handling for read opens, delegation to `Fuse.Mem.handleRequest`, and write-through reconciliation
of changed provider entries to the injected remote storage and persistent cache files. -/
def handleRequestAsync (service : Service) (request : Fuse.Request) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let scope := Provider.UserScope.ofHeader request.header
  let cred := Credential.ofHeader request.header
  let closed ← service.readState fun st => st.closed
  if closed then
    pure (.error .io)
  else
    let metadataTarget? ← service.readState fun st =>
      metadataRequestTarget? st.mem request scope
    let writeIntent := requestWriteIntent request.body
    match metadataTarget? with
    | some _ =>
      if writeIntent then
        let _ ← service.modifyStats fun s =>
          { s with metadataRefusals := s.metadataRefusals + 1 }
        pure (.error .rofs)
      else
        metadataFlow service request scope cred
    | none =>
      metadataFlow service request scope cred

end Service

end WritableProjection
