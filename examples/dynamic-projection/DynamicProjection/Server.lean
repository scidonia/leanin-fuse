import DynamicProjection.Types
import DynamicProjection.Projector
import Fuse.Mem
import LeanInFuse.Dynamic
import LeanInFuseDevice.Pump

/-!
# `DynamicProjection.Server`

A small server-side composition over `Projector` and `LeanInFuseDevice.Pump`. `Server.new`
creates the forwarding `Dynamic.Sink` slot (empty until `Pump.Hooks.onPump` runs), passes the
forwarding sink to `Projector.new`, and exposes the composed `Pump.Hooks` whose `onPump` stores
`Pump.toSink pump` in that slot and captures the live pump. Emissions before `onPump` report an
empty summary. `Server.newPump` builds the pump over an injected fuse/stop source pair with the
server's capture-and-install hook followed by optional additional hooks, so a caller can extend
the hooks (for example recording `onNegotiated`) by passing only the fields to add without losing
the sink installation or running it twice.

The pump handler routes `.open` requests through the projector's cache- and fill-aware
`Projector.openFile` and every other request through `Projector.handleRequest`, so refresh and
request handling share one `Std.Mutex Fuse.Mem.State`. Denials and errors pass through unchanged.

Nothing here mounts a filesystem, opens `/dev/fuse`, touches the network, reads a clock, sleeps,
or waits on a timeout; sources are supplied by the caller.
-/

namespace DynamicProjection

open Fuse
open Fuse.Provider
open Fuse.Projection

/-- A server composition over one `Projector` and a `LeanInFuseDevice.Pump` over injected
sources. `forwarding` is the sink handed to the projector; `sinkSlot` holds `Pump.toSink pump`
once `onPump` runs and is empty before then. -/
structure Server where
  /-- The per-scope projector shared with the pump handler. -/
  projector : Projector
  /-- The slot holding the pump notification sink installed by `onPump`. -/
  sinkSlot : IO.Ref (Option LeanInFuse.Dynamic.Sink)
  /-- The forwarding sink passed to `Projector.new`; it delegates to `sinkSlot` or returns an
  empty summary before `onPump` runs. -/
  forwarding : LeanInFuse.Dynamic.Sink
  /-- The slot capturing the live pump once `newPump` constructs it. -/
  pumpCell : IO.Ref (Option LeanInFuseDevice.Pump)
  /-- The base pump hooks whose `onPump` installs `Pump.toSink pump` and captures the pump. -/
  hooks : LeanInFuseDevice.Pump.Hooks
  /-- The pump request handler over the projector. -/
  handler : LeanInFuseDevice.Pump.Handler

/-- The handler over `projector`: `.open` resolves the request node to its logical path and
calls `Projector.openFile` (cache/fill-aware), returning a `Reply.open` with the granted handle
and backing id; other requests go through `Projector.handleRequest`. Authorization, not-found,
and other errors pass through as the corresponding `Fuse.Errno`. -/
def Server.handlerOf (projector : Projector) : LeanInFuseDevice.Pump.Handler :=
  { handle := fun request _context => do
      match request.body with
      | .open _ =>
        let path? ← LeanIn.Task.Async.ofIO <| projector.mutex.atomically do
          pure (Fuse.Mem.nodePath? (← get) request.header.nodeid)
        match path? with
        | none => pure (.error .noent)
        | some path =>
          let scope := Provider.UserScope.ofHeader request.header
          let cred := Credential.ofHeader request.header
          match ← LeanIn.Task.Async.ofIO (projector.openFile scope cred path) with
          | .error errno => pure (.error errno)
          | .ok record =>
            pure (.ok (.open
              { fh := record.fh
                openFlags := 0
                backingId := record.backingId.getD 0 }))
      | _ => LeanIn.Task.Async.ofIO (projector.handleRequest request) }

/-- Create a server over `config`, a default `layout`, the injected fetcher, metadata source,
and backing-resource pool. The forwarding sink returns an empty summary until a pump is created
and its `onPump` hook runs. -/
def Server.new (config : Config) (layout : Layout) (fetcher : Fetcher)
    (metadataSource : MetadataSource) (resources : BackingResources) : IO Server := do
  let sinkSlot ← IO.mkRef (none : Option LeanInFuse.Dynamic.Sink)
  let pumpCell ← IO.mkRef (none : Option LeanInFuseDevice.Pump)
  let forwarding : LeanInFuse.Dynamic.Sink :=
    { emit := fun invalidations => do
        match ← LeanIn.Task.Async.ofIO sinkSlot.get with
        | some sink => sink.emit invalidations
        | none => pure ({} : LeanInFuse.Dynamic.EmissionSummary) }
  let projector ← Projector.new config layout fetcher metadataSource resources forwarding
  let hooks : LeanInFuseDevice.Pump.Hooks :=
    { onPump := fun pump => do
        sinkSlot.set (some (LeanInFuseDevice.Pump.toSink pump))
        pumpCell.set (some pump) }
  pure
    { projector
      sinkSlot
      forwarding
      pumpCell
      hooks
      handler := Server.handlerOf projector }

/-- Construct the pump over `fuse` and `stop` with `server.handler` and hooks. The server's
capture-and-install `onPump` always runs exactly once, followed by the supplied `hooks.onPump`
exactly once; other hook fields come from `hooks`, so a caller passes only the additional hooks
(for example `{ onNegotiated := ... }`) without copying `server.hooks.onPump`. The default `{}`
supplies only no-op hooks, so the server hook runs once. The pump is stored so
`Server.runAsync` and `Server.pump?` can reach it. -/
def Server.newPump (server : Server) (fuse stop : LeanInFuseDevice.Source)
    (hooks : LeanInFuseDevice.Pump.Hooks := {})
    (pumpConfig : LeanInFuseDevice.Pump.Config := {}) : IO LeanInFuseDevice.Pump := do
  let composed : LeanInFuseDevice.Pump.Hooks :=
    { hooks with
      onPump := fun pump => do
        server.hooks.onPump pump
        hooks.onPump pump }
  let pump ← LeanInFuseDevice.Pump.new pumpConfig fuse stop server.handler composed
  server.pumpCell.set (some pump)
  pure pump

/-- The forwarding sink handed to the projector. Before `onPump` it reports an empty summary. -/
def Server.sink (server : Server) : LeanInFuse.Dynamic.Sink :=
  server.forwarding

/-- The captured pump sink, `none` until `onPump` runs. -/
def Server.sink? (server : Server) : IO (Option LeanInFuse.Dynamic.Sink) :=
  server.sinkSlot.get

/-- Whether `onPump` has installed the pump sink. -/
def Server.sinkReady (server : Server) : IO Bool := do
  pure (← server.sinkSlot.get).isSome

/-- The captured live pump, `none` until `Server.newPump` runs. -/
def Server.pump? (server : Server) : IO (Option LeanInFuseDevice.Pump) :=
  server.pumpCell.get

/-- Run the constructed pump on the current LeanIn runtime. Returns a typed pump failure when no
pump has been constructed yet. -/
def Server.runAsync (server : Server) :
    LeanIn.Task.Async (Except LeanInFuseDevice.Pump.Error Unit) := do
  match ← LeanIn.Task.Async.ofIO server.pumpCell.get with
  | some pump => pump.runAsync
  | none =>
    pure (.error (.invalidDescriptor "Server.runAsync called before Server.newPump"))

/-- Install `scope`'s initial snapshot at generation zero. -/
def Server.installScope (server : Server) (scope : Provider.UserScope) :
    IO LeanInFuse.Dynamic.RefreshOutcome :=
  server.projector.installScope scope

/-- Refresh `scope`'s snapshot through the projector's shared refresher. -/
def Server.refreshScope (server : Server) (scope : Provider.UserScope) :
    LeanIn.Task.Async (Except LeanInFuse.Dynamic.RefreshError RefreshResult) :=
  server.projector.refreshScope scope

/-- Close the projector, shutting down its owned blocking pool. Idempotent. -/
def Server.close (server : Server) : IO Unit :=
  server.projector.close

end DynamicProjection
