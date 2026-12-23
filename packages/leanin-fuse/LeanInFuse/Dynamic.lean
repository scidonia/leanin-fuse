import LeanIn
import LeanIn.Runtime.Blocking
import Fuse.Op
import Fuse.Session
import Fuse.Mem

/-!
# `LeanInFuse.Dynamic`

Dynamic snapshot refresh and invalidation support shared by the adapter and the device pump.

`StateCell` wraps the same `Std.Mutex Fuse.Mem.State` the request handler uses, so a refresh
reconciles the provider snapshot and installs it atomically with respect to request handling.
`StateCell.refresh` captures the previous state and the next state inside one critical section,
delegates to `Fuse.Mem.refreshSnapshot`, and derives the kernel invalidation list purely from the
old and new logical node bindings and the refresh report.

The derivation is deterministic and deduplicated. Each old logical binding whose node identifier
was retired or changed contributes an inode invalidation for the old identifier; each such
non-root path whose parent node identifier was bound contributes an entry invalidation for that
parent and name; and each affected bound parent directory contributes an inode invalidation.
Entry invalidations are sorted by `(parentId, name)` and inode invalidations by ascending
identifier; entries precede inodes. Newly added paths had no old binding, were never cached by the
kernel, and produce no invalidation. A no-op or add-only refresh therefore produces no
invalidations while a changed refresh advances the generation once.

`Refresher` owns a `LeanIn.Runtime.BlockingPool` and runs each refresh through
`LeanIn.Runtime.spawnBlockingE` off the carrier loop, serializing refreshes and emitting the
derived invalidations through a `Sink` before returning the report together with the emission
summary. `StateCell.fillCache` performs a generation-checked cache fill against the installed
snapshot for a scope; a stale observed generation is rejected without modifying the snapshot.
-/

namespace LeanInFuse

namespace Dynamic

open Fuse
open Fuse.Projection

/-- The reason a notification request was suppressed. -/
inductive SuppressionReason where
  /-- The session is uninitialized or has been destroyed. -/
  | unavailable
  /-- The negotiated protocol minor predates notification support. -/
  | protocolUnsupported
  /-- The invalidation request failed validation. -/
  | invalid (error : Fuse.InvalidationError)
  deriving Repr, BEq, Inhabited

/-- Map a typed session notification refusal to its suppression reason. -/
def SuppressionReason.ofNotificationError :
    Fuse.Session.NotificationError → SuppressionReason
  | .unavailable => .unavailable
  | .protocolUnsupported => .protocolUnsupported
  | .invalid error => .invalid error

/-- One suppressed notification request with its typed reason. -/
structure Suppression where
  invalidation : Fuse.Invalidation
  reason : SuppressionReason
  deriving Repr, BEq, Inhabited

/-- The summary of one notification emission attempt: how many complete frames were accepted for
the outbound write path and which requests were suppressed with typed reasons. -/
structure EmissionSummary where
  emitted : Nat := 0
  suppressed : List Suppression := []
  deriving Repr, BEq, Inhabited

/-- The notification sink a `Refresher` emits derived invalidations through. -/
structure Sink where
  emit : List Fuse.Invalidation → LeanIn.Task.Async EmissionSummary :=
    fun _ => pure {}

namespace Sink

/-- A sink that accepts no frames and reports an empty summary. -/
def noop : Sink := { emit := fun _ => pure {} }

end Sink

instance : Inhabited Sink := ⟨Sink.noop⟩

/-- The outcome of one refresh: the provider refresh report, the derived invalidation list, and
the emission summary produced by the sink (empty for a direct `StateCell.refresh`). -/
structure RefreshOutcome where
  report : Fuse.Provider.RefreshReport
  invalidations : List Fuse.Invalidation
  emission : EmissionSummary := {}
  deriving Repr, BEq, Inhabited

/-- A typed refresh failure: the blocking pool could not run the refresh job. -/
inductive RefreshError where
  | blockingFailed (detail : String)
  deriving Repr, BEq, Inhabited

private def insertSortedEntry (item : UInt64 × String)
    (sorted : List (UInt64 × String)) : List (UInt64 × String) :=
  match sorted with
  | [] => [item]
  | existing :: rest =>
    if item == existing then
      existing :: rest
    else
      let before :=
        if item.1 < existing.1 then true
        else if existing.1 < item.1 then false
        else match String.compare item.2 existing.2 with
          | .lt => true
          | _ => false
      if before then item :: existing :: rest
      else existing :: insertSortedEntry item rest

private def insertSortedId (id : UInt64) : List UInt64 → List UInt64
  | [] => [id]
  | existing :: rest =>
    if id == existing then existing :: rest
    else if id < existing then id :: existing :: rest
    else existing :: insertSortedId id rest

private def addSortedEntry (entries : List (UInt64 × String)) (item : UInt64 × String) :
    List (UInt64 × String) :=
  insertSortedEntry item entries

private def addSortedId (ids : List UInt64) (id : UInt64) : List UInt64 :=
  insertSortedId id ids

private def bindingAffected (newState : Fuse.Mem.State)
    (binding : Fuse.Provider.Path × NodeId) : Bool :=
  match Fuse.Mem.nodeId? newState binding.1 with
  | some newId => newId != binding.2 || Fuse.Mem.isRetiredNodeId newState binding.2
  | none => true

/-- Derive the deterministic, deduplicated kernel invalidation list from the old and new logical
node bindings of an atomic refresh and its report. Each old binding whose node identifier was
retired or changed contributes an inode invalidation for the old identifier; each such non-root
path whose parent node identifier was bound contributes an entry invalidation for the parent and
name; and each affected bound parent directory contributes an inode invalidation. Entries are
sorted by `(parentId, name)`, inodes ascending, and entries precede inodes. Added paths with no
old binding were never cached by the kernel and produce no invalidation. -/
def deriveInvalidations (oldState newState : Fuse.Mem.State)
    (report : Fuse.Provider.RefreshReport) : List Fuse.Invalidation :=
  let _ := report
  let affected := oldState.nodes.filter (bindingAffected newState)
  let (entries, inodes) :=
    affected.foldl
      (fun (acc : List (UInt64 × String) × List UInt64)
          (binding : Fuse.Provider.Path × NodeId) =>
        let path := binding.1
        let oldNodeId := binding.2
        let (entries, inodes) := acc
        let inodes := addSortedId inodes oldNodeId
        match path.reverse with
        | [] => (entries, inodes)
        | name :: revParent =>
          let parentPath := revParent.reverse
          match Fuse.Mem.nodeId? oldState parentPath with
          | none => (entries, inodes)
          | some parentId =>
            (addSortedEntry entries (parentId, name), addSortedId inodes parentId))
      ([], [])
  let entryInvalidations :=
    entries.map (fun (item : UInt64 × String) =>
      Fuse.Invalidation.entry item.1 item.2.toUTF8)
  let inodeInvalidations :=
    inodes.map (fun id => Fuse.Invalidation.inode id 0 0)
  entryInvalidations ++ inodeInvalidations

/-- The result of one generation-checked cache fill against the state cell's snapshot for a
scope. -/
structure CacheFillResult where
  accepted : Bool
  generation : UInt64
  deriving Repr, BEq, Inhabited

/-- A dynamic refresh state cell wrapping the same `Std.Mutex Fuse.Mem.State` the request
handler uses. -/
structure StateCell where
  mutex : Std.Mutex Fuse.Mem.State

namespace StateCell

/-- Wrap an existing state mutex, sharing it with a request handler. -/
def ofMutex (mutex : Std.Mutex Fuse.Mem.State) : StateCell := { mutex }

/-- Observe a copy of the current in-memory state atomically. -/
def state (cell : StateCell) : IO Fuse.Mem.State :=
  cell.mutex.atomically do
    pure (← get)

/-- Observe the installed snapshot for `scope`, if any. -/
def snapshotFor? (cell : StateCell) (scope : Fuse.Provider.UserScope) :
    IO (Option Fuse.Provider.Snapshot) :=
  cell.mutex.atomically do
    pure (Fuse.Mem.snapshotFor? (← get) scope)

/-- Observe the node identifier bound to `path`, if any. -/
def nodeId? (cell : StateCell) (path : Fuse.Provider.Path) :
    IO (Option NodeId) :=
  cell.mutex.atomically do
    pure (Fuse.Mem.nodeId? (← get) path)

/-- Atomically refresh the installed snapshot for `scope` against `desired` and install it. The
previous and next states are captured inside one critical section; the returned outcome carries
the provider refresh report and the derived invalidation list with an empty emission summary. -/
def refresh (cell : StateCell) (scope : Fuse.Provider.UserScope)
    (desired : Fuse.Provider.State) : IO RefreshOutcome :=
  cell.mutex.atomically do
    let oldState ← get
    let (newState, report) := Fuse.Mem.refreshSnapshot oldState scope desired
    set newState
    pure
      { report := report
        invalidations := deriveInvalidations oldState newState report }

/-- Perform a generation-checked cache fill for `path` at `version` against the installed snapshot
for `scope`. When no snapshot is installed, or the observed generation does not match the current
snapshot generation, the snapshot is left unchanged and the fill is rejected; otherwise the
snapshot's cache is updated in place in the installed snapshot list and the fill is accepted. -/
def fillCache (cell : StateCell) (scope : Fuse.Provider.UserScope)
    (observedGeneration : UInt64) (path : Fuse.Provider.Path) (version : UInt64) :
    IO CacheFillResult :=
  cell.mutex.atomically do
    let st ← get
    match Fuse.Mem.snapshotFor? st scope with
    | none => pure { accepted := false, generation := 0 }
    | some snapshot =>
      let (next, accepted) :=
        Fuse.Provider.Snapshot.fillCache snapshot observedGeneration path version
      if accepted then
        set
          { st with
              snapshots :=
                next :: st.snapshots.filter (fun existing => existing.scope != scope) }
      pure { accepted := accepted, generation := next.generation }

end StateCell

/-- A refresher that owns a blocking pool, serializes refreshes, runs each refresh and install off
the carrier loop, and emits the derived invalidations through a sink. -/
structure Refresher where
  cell : StateCell
  pool : LeanIn.Runtime.BlockingPool
  hooks : LeanIn.Runtime.Hooks
  sink : Sink
  private refreshMutex : LeanIn.Task.Sync.Mutex

namespace Refresher

/-- Create a refresher over a state cell, owning a new `BlockingPool` of `blockingWorkers`
workers, a fresh `Hooks` registry, and a refresh mutex. -/
def new (cell : StateCell) (sink : Sink := Sink.noop)
    (blockingWorkers : Nat := 1) : IO Refresher := do
  let hooks ← LeanIn.Runtime.Hooks.new
  let pool ← LeanIn.Runtime.BlockingPool.new blockingWorkers
  let refreshMutex ← LeanIn.Task.Sync.Mutex.new
  pure { cell, pool, hooks, sink, refreshMutex }

/-- Create a refresher over an existing blocking pool and hooks registry, with a fresh refresh
mutex. The caller owns the pool's shutdown. -/
def ofPool (cell : StateCell) (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (sink : Sink := Sink.noop) : IO Refresher := do
  let refreshMutex ← LeanIn.Task.Sync.Mutex.new
  pure { cell, pool, hooks, sink, refreshMutex }

/-- Shut down the owned blocking pool and wait for its workers to exit. -/
def close (refresher : Refresher) : IO Unit :=
  LeanIn.Runtime.BlockingPool.shutdownAndWait refresher.pool

private def unlock (refresher : Refresher) : LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Sync.Mutex.unlock refresher.refreshMutex push

/-- Serialize a refresh, run the snapshot refresh and install on the blocking pool off the
carrier loop, emit the derived invalidation list through the sink, and return the outcome with
its emission summary. A blocking-pool failure is returned as `RefreshError.blockingFailed`. -/
def refresh (refresher : Refresher) (scope : Fuse.Provider.UserScope)
    (desired : Fuse.Provider.State) :
    LeanIn.Task.Async (Except RefreshError RefreshOutcome) := do
  let _ ← LeanIn.Task.Sync.Mutex.lock refresher.refreshMutex
  let result ← LeanIn.Runtime.spawnBlockingE refresher.pool refresher.hooks
    (refresher.cell.refresh scope desired)
  match result with
  | .error err =>
      unlock refresher
      pure (.error (.blockingFailed (toString err)))
  | .ok outcome =>
      let emission ← refresher.sink.emit outcome.invalidations
      unlock refresher
      pure (.ok { outcome with emission := emission })

end Refresher

end Dynamic

end LeanInFuse
