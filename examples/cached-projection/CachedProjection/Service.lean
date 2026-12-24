import CachedProjection.Types
import CachedProjection.Locks
import CachedProjection.Files
import Fuse.Mem
import LeanIn.Runtime.Blocking
import LeanIn.Task.Error
import LeanIn.Task.Sync

/-!
# `CachedProjection.Service`

The composed cached-projection service over public `Fuse.Provider`, `Fuse.Mem`, and
`Fuse.Projection` values and LeanIn runtime primitives.

Every request follows the order: closed check, read-only flag gate for `.open` and `.opendir`,
metadata resolution for a `.metadata.json` target, fresh authorization and miss handling for an
allowed OPEN through `Fuse.Mem.openPath`, and delegation of the remaining read-only operations to
`Fuse.Mem.handleRequest`. The request header supplies both the `UserScope` used for cache keys and
the `Credential` used for authorization. Denied requests and write-intent opens perform no fetch,
metadata load, or cache read.

Shared state is a short non-awaiting record under a `Std.Mutex`; waiting uses LeanIn
`Task.Sync.Mutex` and `Task.Async`, and blocking work runs on the `BlockingPool` through
`Runtime.spawnBlockingE`.
-/

namespace CachedProjection

open Fuse
open Fuse.Provider
open Fuse.Projection

private structure CoreState where
  mem : Fuse.Mem.State
  stats : Stats := {}
  closed : Bool := false

/-- The composed cached-projection service: configuration, injected fetcher and metadata source,
blocking pool, hooks, keyed locks, cache administration lock, and mutable state. -/
structure Service where
  private config : Config
  private fetcher : Fetcher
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

/-- Create a service over a configuration, fetcher, and metadata source. Refuses an invalid
configuration with `IO.Error.userError`; requests after `close` return `EIO`. -/
def new (config : Config) (fetcher : Fetcher) (metadataSource : MetadataSource) : IO Service := do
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
      fetcher := fetcher
      metadataSource := metadataSource
      pool := pool
      hooks := hooks
      keyedLocks := keyedLocks
      admin := admin
      state := state }

/-- Close the service idempotently: the first call marks it closed and shuts down and waits for
the blocking pool. Requests started after `close` return `EIO` without cache, fetcher, or metadata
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
  (flags &&& 0x3) != 0 || (flags &&& 0x200) != 0 || (flags &&& 0x400) != 0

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
  | .getattr _ | .open _ | .opendir _ =>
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

/-- Persist and mark the current stored metadata for `(scope, dir)` when its model cache marker is
absent or stale. The caller holds both the metadata key lock and the cache administration lock.
Checks the exact storage-path policy override before persisting; an equal existing metadata file is
a cache hit that marks the cache without rewriting, and a missing or different file is written
atomically and counted as a persist. -/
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
  | some errno => pure (.error errno)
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
          | some errno => pure (.error errno)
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
    | some errno => pure (.error errno)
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
      (service.fetcher.fetch scope storagePath size)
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

private def handleOpen (service : Service) (request : Fuse.Request)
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
    | .denied errno => pure (.error errno)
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

/-- Handle one decoded request asynchronously on LeanIn tasks. The order is closed gate,
read-only flag gate, metadata resolution for `.metadata.json` targets, fresh authorization and miss
handling for `.open`, and delegation of all other read-only operations to `Fuse.Mem.handleRequest`.
The request header supplies the scope for cache keys and fetcher/metadata calls and the credential
for policy evaluation. -/
def handleRequestAsync (service : Service) (request : Fuse.Request) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let scope := Provider.UserScope.ofHeader request.header
  let cred := Credential.ofHeader request.header
  let closed ← service.readState fun st => st.closed
  if closed then
    pure (.error .io)
  else
    if requestWriteIntent request.body then
      let _ ← service.modifyStats fun s =>
        { s with readOnlyRefusals := s.readOnlyRefusals + 1 }
      pure (.error .rofs)
    else
      let metadataResult ← resolveRequestMetadata service request scope
      match metadataResult with
      | .error errno => pure (.error errno)
      | .ok () =>
        match request.body with
        | .open _ => handleOpen service request scope cred
        | _ =>
          let delegated ← LeanIn.Task.Async.ofIO <| service.state.atomically do
            let st ← get
            if st.closed then
              pure (Except.error (.io : Fuse.Errno) : Except Fuse.Errno Fuse.Reply)
            else
              let (mem', reply) := Fuse.Mem.handleRequest st.mem request
              set { st with mem := mem' }
              pure reply
          pure delegated

end Service

end CachedProjection
