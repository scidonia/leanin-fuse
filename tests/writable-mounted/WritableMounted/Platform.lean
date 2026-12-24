import WritableProjection
import Fuse.Provider
import LeanInFuseDevice.Backing
import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import WritableMounted.Fixture

/-!
# `WritableMounted.Platform`

Per-user-scope `Backing.Adapter` registry for the mounted writable-projection server.
`Backing.Adapter` keys registrations per FUSE node and hands `Platform.openBacking` only the model
logical-id key, so one adapter cannot distinguish two users' cached backing files for the same
node. The harness therefore keeps one adapter per `(uid, gid)` user scope, created lazily on the
first backing open for that scope, with a platform whose:

* `ioctl` issues `FUSE_DEV_IOC_BACKING_OPEN` / `CLOSE` through the live fuse `Source` captured in
  `Pump.Hooks.onFuseSource` (and reports `EBADF` before it is captured);
* `openBacking` resolves the fixture's logical-id key to its storage path and opens that scope's
  persistent cached file through `WritableProjection.cachePath?` and `Shim.openReadOnly` (a
  missing/unknown cache path is `ENOENT`);
* `closeBacking` closes the opened userspace descriptor through `Shim.closeFd`.

Negotiation is recorded from `Pump.Hooks.onNegotiated` and propagated with
`Backing.Adapter.setProtocol` to every existing adapter and as the initial negotiated flag to any
adapter created later. `Pump.Hooks.onBeforeClose` calls `closeAll` on every adapter while the fuse
source is still live. The registry exposes aggregated per-scope adapter snapshots for `STATS`.
-/

namespace WritableMounted

open Fuse
open Fuse.Provider
open LeanInFuseDevice

namespace Platform

private structure AdapterEntry where
  scope : UserScope
  adapter : Backing.Adapter

private structure RegistryState where
  source : Option Source := none
  adapters : List AdapterEntry := []
  negotiated : Bool := false
  flags : UInt32 := 0
  flags2 : UInt32 := 0
  maxStackDepth : UInt32 := 0

/-- Per-scope backing-adapter registry over one writable-projection configuration and kernel
ABI. -/
structure Registry where
  config : WritableProjection.Config
  abi : Shim.Abi
  private state : Std.Mutex RegistryState

/-- Aggregated per-scope adapter snapshot counters reported in `STATS`. -/
structure Aggregate where
  scopes : Nat := 0
  negotiatedScopes : Nat := 0
  kernelOpens : Nat := 0
  reuses : Nat := 0
  kernelCloses : Nat := 0
  closeFailures : Nat := 0
  adapterRegisterFailures : Nat := 0
  adapterReleases : Nat := 0
  activeEntries : Nat := 0
  activeHandles : Nat := 0
  deriving Repr, BEq, Inhabited

namespace Registry

/-- Create an empty registry; no adapter is created until a backing open arrives for a scope. -/
def new (config : WritableProjection.Config) (abi : Shim.Abi) : IO Registry := do
  let state ← Std.Mutex.new ({} : RegistryState)
  pure { config, abi, state }

/-- Capture the live fuse source for backing ioctls (`Pump.Hooks.onFuseSource`). -/
def setSource (registry : Registry) (source : Source) : IO Unit :=
  registry.state.atomically do
    let st ← get
    set { st with source := some source }

/-- The platform for one user scope. The `ioctl` closure reads the live fuse source lazily so it
stays valid across `onFuseSource` ordering. -/
private def platformFor (registry : Registry) (scope : UserScope) : Backing.Platform :=
  { abi := registry.abi
    ioctl := fun request arg => do
      let source? ← registry.state.atomically do pure (← get).source
      match source? with
      | none => pure (.error 9) -- EBADF until the live fuse source is captured
      | some source => source.ioctl request arg
    openBacking := fun key => do
      match Fixture.storagePathForKey? key with
      | none => pure (.error 2) -- ENOENT for an unknown model logical backing id
      | some storagePath =>
        match WritableProjection.cachePath? registry.config scope storagePath with
        | none => pure (.error 2)
        | some file => Shim.openReadOnly file.toString
    closeBacking := fun fd => Shim.closeFd fd }

/-- Return the adapter for `scope`, creating it lazily with the current negotiation state. -/
def adapterFor (registry : Registry) (scope : UserScope) : IO Backing.Adapter :=
  registry.state.atomically do
    let st ← get
    match st.adapters.find? (fun entry => entry.scope == scope) with
    | some entry => pure entry.adapter
    | none =>
      let adapter ← Backing.Adapter.new (platformFor registry scope) st.negotiated
      let entry : AdapterEntry := { scope := scope, adapter := adapter }
      set { st with adapters := st.adapters ++ [entry] }
      pure adapter

/-- Record the negotiated protocol and propagate the header-derived passthrough predicate to every
existing adapter; adapters created later start from the recorded negotiation state. -/
def onNegotiated (registry : Registry) (flags flags2 maxStackDepth : UInt32) : IO Unit := do
  let negotiated :=
    Backing.passthroughEnabled registry.abi flags flags2 maxStackDepth
  let adapters ← registry.state.atomically do
    let st ← get
    set { st with
          negotiated := negotiated
          flags := flags
          flags2 := flags2
          maxStackDepth := maxStackDepth }
    pure st.adapters
  for entry in adapters do
    Backing.Adapter.setProtocol entry.adapter flags flags2 maxStackDepth

/-- Close every live kernel backing id on every scope adapter (`Pump.Hooks.onBeforeClose`). All
entries and handles are removed even when a close fails; errors are aggregated per scope. -/
def closeAll (registry : Registry) : IO (Except String Unit) := do
  let adapters ← registry.state.atomically do
    pure (← get).adapters
  let mut errors : List String := []
  for entry in adapters do
    match ← Backing.Adapter.closeAll entry.adapter with
    | .ok () => pure ()
    | .error err =>
      errors := errors ++
        [s!"scope uid={entry.scope.uid} gid={entry.scope.gid}: {Backing.Error.describe err}"]
  if errors.isEmpty then
    pure (.ok ())
  else
    pure (.error (String.intercalate "; " errors))

/-- Read a snapshot of every scope adapter in creation order. -/
def snapshots (registry : Registry) : IO (List (UserScope × Backing.Snapshot)) := do
  let adapters ← registry.state.atomically do
    pure (← get).adapters
  let mut out : List (UserScope × Backing.Snapshot) := []
  for entry in adapters do
    let snapshot ← Backing.Adapter.snapshot entry.adapter
    out := out ++ [(entry.scope, snapshot)]
  pure out

/-- Aggregate the per-scope adapter snapshots reported in `STATS`. -/
def aggregate (registry : Registry) : IO Aggregate := do
  let snaps ← registry.snapshots
  pure <| snaps.foldl (fun acc (_, snap) =>
    { acc with
      scopes := acc.scopes + 1
      negotiatedScopes := acc.negotiatedScopes + (if snap.negotiated then 1 else 0)
      kernelOpens := acc.kernelOpens + snap.kernelOpens
      reuses := acc.reuses + snap.reuses
      kernelCloses := acc.kernelCloses + snap.kernelCloses
      closeFailures := acc.closeFailures + snap.closeFailures
      adapterRegisterFailures := acc.adapterRegisterFailures + snap.registerFailures
      adapterReleases := acc.adapterReleases + snap.releases
      activeEntries := acc.activeEntries + snap.activeEntries
      activeHandles := acc.activeHandles + snap.activeHandles }) {}

end Registry

end Platform

end WritableMounted
