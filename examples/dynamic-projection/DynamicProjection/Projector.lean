import DynamicProjection.Types
import DynamicProjection.ProviderPlan
import DynamicProjection.Cache
import Fuse.Mem
import LeanInFuse.Dynamic

/-!
# `DynamicProjection.Projector`

The dynamic cached-projection projector. It owns one `Std.Mutex Fuse.Mem.State` shared between
the dynamic `StateCell` (which installs and refreshes per-scope snapshots and performs
generation-checked cache fills) and the static `Fuse.Mem` request handler, so refresh and request
handling observe one atomic state.

Per-scope layouts are keyed by `Fuse.Provider.UserScope` `(uid, gid)`; installing or refreshing
one scope leaves every other scope's snapshot, metadata, cache, and open records untouched.
Refreshes rebuild the desired `Fuse.Provider.State` from the scope's layout and run through a
`LeanInFuse.Dynamic.Refresher`; the resulting `RefreshReport` is mapped onto external backing
specs, metadata specs, content-cache keys, pending fill targets, open-handle retirement, and
exactly-once backing-resource retirement. Cache fills are accepted only at the observed snapshot
generation; a stale fill modifies no snapshot entry and writes no cache file. Backing opens fetch
on a miss, fill at the observed generation, write the cache file only on acceptance, and acquire
an external backing resource; virtual opens allocate no external resource. Metadata reloads go
through the injected `MetadataSource` and update only that scope's layout metadata spec.
-/

namespace DynamicProjection

open Fuse
open Fuse.Projection
open Fuse.Provider

/-- The result of one projector refresh: the provider refresh report, derived kernel
invalidations, the sink emission summary, and the projector's mapped `RefreshEffects`. -/
structure RefreshResult where
  report : Provider.RefreshReport
  invalidations : List Fuse.Invalidation
  emission : LeanInFuse.Dynamic.EmissionSummary
  effects : RefreshEffects
  deriving Repr, BEq, Inhabited

private structure ProjectorMeta where
  defaultLayout : Layout
  layouts : List (UserScope × Layout) := []
  appliedLayouts : List (UserScope × Layout) := []
  stats : Stats := {}
  openRecords : List OpenRecord := []
  closed : Bool := false

/-- A per-scope dynamic projector over one shared `Std.Mutex Fuse.Mem.State`. -/
structure Projector where
  config : Config
  /-- The one state mutex shared by `cell`, the refresher, and request handling. -/
  mutex : Std.Mutex Fuse.Mem.State
  /-- The dynamic state cell wrapping `mutex`. -/
  cell : LeanInFuse.Dynamic.StateCell
  refresher : LeanInFuse.Dynamic.Refresher
  fetcher : Fetcher
  metadataSource : MetadataSource
  resources : BackingResources
  admin : Std.Mutex ProjectorMeta

private def Projector.ensureOpen (p : Projector) : IO Unit := do
  let closed ← p.admin.atomically do
    pure (← get).closed
  if closed then
    throw (ProjectorError.toIOError .closed)
  else
    pure ()

private def Projector.modifyStats (p : Projector) (f : Stats → Stats) : IO Unit :=
  p.admin.atomically do
    let m ← get
    set { m with stats := f m.stats }

private def findLayout? (entries : List (UserScope × Layout)) (scope : UserScope) :
    Option Layout :=
  match entries.find? (fun entry => entry.1 == scope) with
  | some entry => some entry.2
  | none => none

/-- Create a projector over `config`, a default `layout`, the injected fetcher, metadata source,
and backing-resource pool, and a refresher sink. The projector owns one blocking pool of
`config.blockingWorkers` workers through its `Refresher`. An invalid configuration is refused with
`ProjectorError.invalidConfig` before any resource is created. -/
def Projector.new (config : Config) (layout : Layout) (fetcher : Fetcher)
    (metadataSource : MetadataSource) (resources : BackingResources)
    (sink : LeanInFuse.Dynamic.Sink := LeanInFuse.Dynamic.Sink.noop) :
    IO Projector := do
  if !config.valid then
    throw (ProjectorError.toIOError (.invalidConfig
      s!"cacheRoot must be non-empty and blockingWorkers positive (blockingWorkers={config.blockingWorkers})"))
  let mutex ← Std.Mutex.new Fuse.Mem.empty
  let cell := LeanInFuse.Dynamic.StateCell.ofMutex mutex
  let refresher ← LeanInFuse.Dynamic.Refresher.new cell sink config.blockingWorkers
  let admin ← Std.Mutex.new
    ({ defaultLayout := layout } : ProjectorMeta)
  pure
    { config, mutex, cell, refresher, fetcher, metadataSource, resources, admin }

/-- Shut down the projector's owned blocking pool. Idempotent. -/
def Projector.close (p : Projector) : IO Unit := do
  let shouldClose ← p.admin.atomically do
    let m ← get
    if m.closed then
      pure false
    else
      set { m with closed := true }
      pure true
  if shouldClose then
    LeanInFuse.Dynamic.Refresher.close p.refresher
  else
    pure ()

/-- Observe a copy of the projector's counters. -/
def Projector.stats (p : Projector) : IO Stats :=
  p.admin.atomically do
    pure (← get).stats

/-- The layout configured for `scope`: its per-scope override when set, otherwise the default. -/
def Projector.layoutFor (p : Projector) (scope : UserScope) : IO Layout :=
  p.admin.atomically do
    let m ← get
    match findLayout? m.layouts scope with
    | some layout => pure layout
    | none => pure m.defaultLayout

/-- Set the layout for `scope` only, leaving every other scope's layout unchanged. -/
def Projector.setLayout (p : Projector) (scope : UserScope) (layout : Layout) : IO Unit := do
  p.ensureOpen
  p.admin.atomically do
    let m ← get
    set { m with
      layouts := (scope, layout) :: m.layouts.filter (fun entry => entry.1 != scope) }

/-- Observe the open records for all scopes. -/
def Projector.openRecords (p : Projector) : IO (List OpenRecord) :=
  p.admin.atomically do
    pure (← get).openRecords

/-- Observe one open record by file handle. -/
def Projector.openRecord? (p : Projector) (fh : UInt64) : IO (Option OpenRecord) :=
  p.admin.atomically do
    pure ((← get).openRecords.find? (fun record => record.fh == fh))

/-- Install a scope's initial snapshot from its layout at generation zero. -/
def Projector.installScope (p : Projector) (scope : UserScope) :
    IO LeanInFuse.Dynamic.RefreshOutcome := do
  p.ensureOpen
  let layout ← p.layoutFor scope
  let desired := ProviderPlan.ofLayout layout scope
  let outcome ← LeanInFuse.Dynamic.StateCell.refresh p.cell scope desired
  p.admin.atomically do
    let m ← get
    set { m with
      appliedLayouts :=
        (scope, layout) :: m.appliedLayouts.filter (fun entry => entry.1 != scope)
      stats := { m.stats with refreshes := m.stats.refreshes + 1 } }
  pure outcome

private def metadataParent? (path : Provider.Path) : Option Provider.Path :=
  match path.reverse with
  | name :: rest =>
    if name == Provider.metadataFileName then some rest.reverse else none
  | [] => none

private def layoutKnowsDir (layout : Layout) (dir : Provider.Path) : Bool :=
  layout.dirs.any (fun spec => spec.path == dir) ||
    layout.metadata.any (fun spec => spec.dir == dir)

private def deleteInvalidatedCache (p : Projector) (scope : UserScope)
    (keys : List (Provider.Path × UInt64)) : IO Unit := do
  for (path, version) in keys do
    Cache.remove p.config { scope := scope, path := path, version := version }

private def applyRefreshEffects (p : Projector) (scope : UserScope)
    (newLayout oldLayout : Layout) (oldSnapshot? : Option Provider.Snapshot)
    (report : Provider.RefreshReport) : IO RefreshEffects := do
  let changedMetaPaths :=
    report.changed.filter fun path =>
      match metadataParent? path with
      | some parent =>
        layoutKnowsDir newLayout parent || layoutKnowsDir oldLayout parent
      | none => false
  let removedMetaPaths :=
    report.removed.filter fun path =>
      match metadataParent? path with
      | some parent =>
        layoutKnowsDir newLayout parent || layoutKnowsDir oldLayout parent
      | none => false
  let metadataUpdated :=
    changedMetaPaths.filterMap fun path =>
      match metadataParent? path with
      | some parent => newLayout.metadataSpec? parent
      | none => none
  let metadataRemoved :=
    removedMetaPaths ++
      (changedMetaPaths.filter fun path =>
        match metadataParent? path with
        | some parent => (newLayout.metadataSpec? parent).isNone
        | none => false)
  let changedBackings :=
    report.changed.filterMap fun path =>
      if changedMetaPaths.any (fun metaPath => metaPath == path) then none
      else newLayout.backingSpec? path
  let removedBackings :=
    report.removed.filterMap fun path =>
      if removedMetaPaths.any (fun metaPath => metaPath == path) then none
      else oldLayout.backingSpec? path
  let pendingFills := changedBackings.map (fun spec => (spec.path, spec.version))
  let invalidatedKeys :=
    report.invalidatedCache.filterMap fun path =>
      oldSnapshot?.bind fun snapshot =>
        match Provider.Snapshot.cacheEntry? snapshot path with
        | some entry => some (path, entry.version)
        | none => none
  deleteInvalidatedCache p scope invalidatedKeys
  let affected := report.changed ++ report.removed
  let (retiredFhs, retiredIds, allRetiredBackings) ← p.admin.atomically do
    let m ← get
    let affectedRecords :=
      m.openRecords.filter fun record =>
        record.scope == scope && !record.retired &&
          affected.any (fun path => path == record.storagePath)
    let fhs := affectedRecords.map (fun record => record.fh)
    let ids := affectedRecords.filterMap fun record =>
      if record.resourceRetired then none else record.resource
    let affectedFhs := fhs
    let records := m.openRecords.map fun record =>
      if affectedFhs.any (fun fh => fh == record.fh) then
        let retiredRecord := { record with retired := true }
        match record.resource with
        | some _ => { retiredRecord with resourceRetired := true }
        | none => retiredRecord
      else record
    set { m with
      openRecords := records
      appliedLayouts :=
        (scope, newLayout) :: m.appliedLayouts.filter (fun entry => entry.1 != scope)
      stats := { m.stats with
        refreshes := m.stats.refreshes + 1
        retiredHandles := m.stats.retiredHandles + fhs.length
        retiredBackings := m.stats.retiredBackings + ids.length } }
    pure (fhs, ids, ids)
  for id in retiredIds do
    p.resources.retire id
  pure
    { generation := report.generation
      changed := report.changed
      removed := report.removed
      invalidatedCache := report.invalidatedCache
      invalidatedCacheKeys := invalidatedKeys
      changedBackings := changedBackings
      removedBackings := removedBackings
      metadataChanged := changedMetaPaths
      metadataUpdated := metadataUpdated
      metadataRemoved := metadataRemoved
      pendingFills := pendingFills
      pendingFillGeneration := report.generation
      retiredHandles := retiredFhs
      retiredBackings := allRetiredBackings }

/-- Refresh `scope`'s snapshot from its configured layout through the shared refresher, map the
report onto external effects, retire open handles and backing resources for changed or removed
paths, and delete only the invalidated content-cache files. Other scopes are untouched. -/
def Projector.refreshScope (p : Projector) (scope : UserScope) :
    LeanIn.Task.Async (Except LeanInFuse.Dynamic.RefreshError RefreshResult) := do
  let closed ← LeanIn.Task.Async.ofIO <| p.admin.atomically do
    pure (← get).closed
  if closed then
    pure (.error (.blockingFailed "projector is closed"))
  else
    let layout ← LeanIn.Task.Async.ofIO (p.layoutFor scope)
    let oldLayout ← LeanIn.Task.Async.ofIO <| p.admin.atomically do
      let m ← get
      match findLayout? m.appliedLayouts scope with
      | some applied => pure applied
      | none =>
        match findLayout? m.layouts scope with
        | some configured => pure configured
        | none => pure m.defaultLayout
    let oldSnapshot? ← LeanIn.Task.Async.ofIO <| p.mutex.atomically do
      pure (Fuse.Mem.snapshotFor? (← get) scope)
    let desired := ProviderPlan.ofLayout layout scope
    let refreshed ← LeanInFuse.Dynamic.Refresher.refresh p.refresher scope desired
    match refreshed with
    | .error err => pure (.error err)
    | .ok outcome =>
      let effects ← LeanIn.Task.Async.ofIO
        (applyRefreshEffects p scope layout oldLayout oldSnapshot? outcome.report)
      pure (.ok
        { report := outcome.report
          invalidations := outcome.invalidations
          emission := outcome.emission
          effects := effects })

private def currentVersion? (state : Fuse.Mem.State) (scope : UserScope)
    (path : Provider.Path) : Option UInt64 :=
  match Fuse.Mem.snapshotFor? state scope with
  | some snapshot => (Provider.Snapshot.contentVersion? snapshot path).1
  | none =>
    if !Provider.Path.isNormal path then
      none
    else
      let storagePath := Provider.applyRemap state.provider.remaps path
      match metadataParent? storagePath with
      | some parent =>
        let parentEntry? :=
          match state.provider.shadowEntries.find? (fun entry => entry.path == parent) with
          | some entry => some entry
          | none => state.provider.baseEntries.find? (fun entry => entry.path == parent)
        match parentEntry? with
        | some entry =>
          if entry.kind == .directory then
            (state.provider.metadata.find? (fun record =>
              record.scope == scope && record.path == parent)).map
              (fun record => record.metadata.version)
          else
            match state.provider.shadowEntries.find? (fun e => e.path == storagePath) with
            | some entry => some entry.effectiveVersion
            | none =>
              (state.provider.baseEntries.find? (fun e => e.path == storagePath)).map
                Provider.Entry.effectiveVersion
        | none =>
          match state.provider.shadowEntries.find? (fun e => e.path == storagePath) with
          | some entry => some entry.effectiveVersion
          | none =>
            (state.provider.baseEntries.find? (fun e => e.path == storagePath)).map
              Provider.Entry.effectiveVersion
      | none =>
        match state.provider.shadowEntries.find? (fun e => e.path == storagePath) with
        | some entry => some entry.effectiveVersion
        | none =>
          (state.provider.baseEntries.find? (fun e => e.path == storagePath)).map
            Provider.Entry.effectiveVersion

private def observe (p : Projector) (scope : UserScope) (path : Provider.Path) :
    IO (UInt64 × Provider.Resolution × Provider.Path × Option UInt64) :=
  p.mutex.atomically do
    let state ← get
    let snapshot? := Fuse.Mem.snapshotFor? state scope
    let generation :=
      match snapshot? with
      | some snapshot => snapshot.generation
      | none => 0
    let resolution :=
      match snapshot? with
      | some snapshot => (Provider.Snapshot.resolve snapshot path).1
      | none => Provider.resolve state.provider scope path
    let storagePath :=
      match snapshot? with
      | some snapshot => Provider.applyRemap snapshot.remaps path
      | none => Provider.applyRemap state.provider.remaps path
    let version? :=
      match resolution with
      | .found target _ =>
        match target.kind with
        | .virtual content => some content.version
        | .backing _ => currentVersion? state scope path
        | .directory => none
      | _ => none
    pure (generation, resolution, storagePath, version?)

private def recordOpen (p : Projector) (record : OpenRecord) : IO Unit :=
  p.admin.atomically do
    let m ← get
    set { m with
      openRecords :=
        m.openRecords.filter (fun existing : OpenRecord => existing.fh != record.fh) ++
          [record]
      stats := { m.stats with opens := m.stats.opens + 1 } }

private def openGranted (p : Projector) (scope : UserScope) (cred : Credential)
    (path storagePath : Provider.Path) (fallbackVersion? : Option UInt64) :
    IO (Except Fuse.Errno OpenRecord) := do
  let (openResult, version?) ← p.mutex.atomically do
    let state ← get
    let result := Fuse.Mem.openPath state scope cred path
    set result.state
    let version? := currentVersion? result.state scope path
    pure (result, version?)
  match openResult.outcome with
  | .denied errno => pure (.error errno)
  | .passthrough backingId =>
    let fh := openResult.fh.getD 0
    let nodeId :=
      match openResult.state.handles.findHandle? fh with
      | some handle => handle.nodeId
      | none => 0
    let version :=
      match version? with
      | some value => value
      | none =>
        match fallbackVersion? with
        | some value => value
        | none => 0
    let resource ← p.resources.acquire scope storagePath backingId version
    let record : OpenRecord :=
      { scope, fh, nodeId, path, storagePath, version, backingId := some backingId,
        resource := some resource }
    recordOpen p record
    pure (.ok record)
  | .virtual content =>
    let fh := openResult.fh.getD 0
    let nodeId :=
      match openResult.state.handles.findHandle? fh with
      | some handle => handle.nodeId
      | none => 0
    let record : OpenRecord :=
      { scope, fh, nodeId, path, storagePath, version := content.version }
    recordOpen p record
    pure (.ok record)
  | .writable _ _ => pure (.error .rofs)

/-- Perform a generation-checked cache fill of `path` at `version` with `bytes`. A fill accepted
at the observed snapshot generation writes the content-cache file under the scope/path/version
key; a stale or mismatched generation is rejected without modifying the snapshot or writing any
file. -/
def Projector.fillCache (p : Projector) (scope : UserScope)
    (observedGeneration : UInt64) (path : Provider.Path) (version : UInt64)
    (bytes : ByteArray) : IO FillResult := do
  p.ensureOpen
  let result ← LeanInFuse.Dynamic.StateCell.fillCache p.cell scope
    observedGeneration path version
  if result.accepted then
    match contentCachePath? p.config scope path version with
    | none =>
      pure { accepted := true, generation := result.generation,
             written := false, cachePath := none }
    | some file =>
      Cache.atomicWriteFile file bytes
      p.modifyStats (fun s => { s with cacheWrites := s.cacheWrites + 1 })
      pure { accepted := true, generation := result.generation,
             written := true, cachePath := some file }
  else
    p.modifyStats (fun s => { s with staleFills := s.staleFills + 1 })
    pure { accepted := false, generation := result.generation,
           written := false, cachePath := none }

/-- Open a logical path for `scope` with `cred`. Authorization is evaluated through
`Fuse.Mem.openPath` under the shared mutex before any fetch, cache write, or resource
acquisition, so a denied open returns its exact errno without reaching the fetcher or the cache.
The open then observes the scope's snapshot generation and resolution under the shared mutex; on
a backing cache miss it fetches through the injected fetcher and fills at the observed
generation, rejecting a stale fill with `.again` before any cache write or resource acquisition.
A granted backing open writes the cache file only on an accepted fill and acquires one external
backing resource; a granted virtual open pins its content and acquires no external resource. -/
def Projector.openFile (p : Projector) (scope : UserScope) (cred : Credential)
    (path : Provider.Path) : IO (Except Fuse.Errno OpenRecord) := do
  p.ensureOpen
  let authorized ← p.mutex.atomically do
    let state ← get
    let result := Fuse.Mem.openPath state scope cred path
    pure result.outcome
  match authorized with
  | .denied errno => pure (.error errno)
  | .writable _ _ => pure (.error .rofs)
  | .passthrough _ | .virtual _ =>
    let (generation, resolution, storagePath, observedVersion?) ← observe p scope path
    match resolution with
    | .notFound => pure (.error .noent)
    | .pending _ => pure (.error .noent)
    | .found target miss =>
      match miss with
      | .fetchBacking _ _ size =>
        p.modifyStats (fun s => { s with fetches := s.fetches + 1 })
        let fetched ← p.fetcher.fetch scope storagePath size
        match fetched with
        | .error errno => pure (.error errno)
        | .ok bytes =>
          let version := observedVersion?.getD 0
          let fill ← p.fillCache scope generation storagePath version bytes
          if !fill.accepted then
            pure (.error .again)
          else
            openGranted p scope cred path storagePath observedVersion?
      | .generateMetadata .. =>
        openGranted p scope cred path storagePath observedVersion?
      | .none =>
        match target.kind with
        | .backing _ =>
          p.modifyStats (fun s => { s with cacheHits := s.cacheHits + 1 })
        | _ => pure ()
        openGranted p scope cred path storagePath observedVersion?

/-- Reload metadata for `scope` directory `dir` through the injected metadata source. A returned
`some metadata` replaces the scope's layout metadata spec only when absent or different; the scope's
layout is updated without affecting other scopes. -/
def Projector.reloadMetadata (p : Projector) (scope : UserScope)
    (dir : Provider.Path) : IO (Except Fuse.Errno Bool) := do
  p.ensureOpen
  p.modifyStats (fun s => { s with metadataLoads := s.metadataLoads + 1 })
  let loaded ← p.metadataSource.load scope dir
  match loaded with
  | .error errno => pure (.error errno)
  | .ok none => pure (.ok false)
  | .ok (some metadata) =>
    let changed ← p.admin.atomically do
      let m ← get
      let current :=
        match findLayout? m.layouts scope with
        | some layout => layout
        | none => m.defaultLayout
      let spec? := current.metadataSpec? dir
      let same :=
        match spec? with
        | some spec => spec.version == metadata.version && spec.fields == metadata.entries
        | none => false
      if same then
        pure false
      else
        let newSpec : MetadataSpec :=
          match spec? with
          | some spec => { spec with version := metadata.version, fields := metadata.entries }
          | none => { dir := dir, version := metadata.version, fields := metadata.entries }
        let newLayout : Layout :=
          { current with
            metadata := newSpec :: current.metadata.filter (fun existing => existing.dir != dir) }
        set { m with
          layouts := (scope, newLayout) :: m.layouts.filter (fun entry => entry.1 != scope) }
        pure true
    pure (.ok changed)

private def releaseRecord (p : Projector) (fh : UInt64) : IO Unit := do
  let ids ← p.admin.atomically do
    let m ← get
    let record? := m.openRecords.find? (fun record => record.fh == fh)
    let records := m.openRecords.filter (fun record => record.fh != fh)
    match record? with
    | some record =>
      let ids :=
        match record.resource with
        | some id => if record.resourceRetired then [] else [id]
        | none => []
      set { m with
        openRecords := records
        stats := { m.stats with
          releases := m.stats.releases + 1
          retiredBackings := m.stats.retiredBackings + ids.length } }
      pure ids
    | none =>
      set { m with stats := { m.stats with releases := m.stats.releases + 1 } }
      pure []
  for id in ids do
    p.resources.retire id

/-- Release the open handle `fh` through the shared mutex and retire its recorded backing resource
exactly once. -/
def Projector.releaseFh (p : Projector) (fh : UInt64) : IO Unit := do
  p.ensureOpen
  p.mutex.atomically do
    let state ← get
    set { state with handles := state.handles.releaseHandle fh }
  releaseRecord p fh

/-- Handle one FUSE request under the shared `Std.Mutex Fuse.Mem.State` via
`Fuse.Mem.handleRequest`, retiring the recorded backing resource when the request releases a
handle. -/
def Projector.handleRequest (p : Projector) (request : Fuse.Request) :
    IO (Except Fuse.Errno Fuse.Reply) := do
  p.ensureOpen
  let reply ← p.mutex.atomically do
    let state ← get
    let (next, reply) := Fuse.Mem.handleRequest state request
    set next
    pure reply
  match request.body with
  | .release releaseIn => releaseRecord p releaseIn.fh
  | _ => pure ()
  pure reply

end DynamicProjection
