import LeanIn
import Fuse.Op
import Fuse.Projection
import Fuse.Mem
import LeanInFuseDevice.Shim
import LeanInFuseDevice.Backing
import LeanInFuseDevice.Pump

/-!
# `LeanInFuseDevice.Passthrough`

The async mixed-tree request handler over `Fuse.Mem` and `Backing.Adapter`. The returned
`Pump.Handler` runs every request through `Fuse.Mem.handleRequest` under the shared
`Fuse.Mem.State` mutex on the pump's runtime; an optional `Pump.BlockingRunner` routes adapter
registration and release (platform file open/ioctl/close) onto its blocking pool, while an
absent runner runs them inline. Only a successful `OPEN` whose
newly allocated Mem handle carries a `HandlePayload.passthrough` logical id is registered with the
backing adapter and rewritten to reply `FOPEN_PASSTHROUGH` with the kernel backing id; a virtual
open, a denied open, and every metadata request leave the Mem reply unchanged. A `RELEASE` lets
Mem remove its handle and then releases the adapter mapping, closing the kernel backing id when
the node's last handle releases. A backing `READ` remains the Mem `ENOSYS` refusal and is counted;
no backing bytes are served in userspace.
-/

namespace LeanInFuseDevice.Passthrough

/-- Map a Linux errno to the read-only protocol's typed `Fuse.Errno`: `EPERM` to `perm`, `ENOENT`
to `noent`, `EISDIR` to `isdir`, `EINVAL` to `inval`, `EOPNOTSUPP` to `notsupp`, and `EMFILE` or
any other errno to `io`. -/
def errnoToFuse (errno : Int32) : Fuse.Errno :=
  match errno with
  | 1 => .perm
  | 2 => .noent
  | 21 => .isdir
  | 22 => .inval
  | 95 => .notsupp
  | _ => .io

/-- Whether a negotiated protocol version enables kernel passthrough for `abi`: `FUSE_INIT_EXT`
present, the `FUSE_PASSTHROUGH` flags2 bit present, `maxStackDepth` in 1..2, and no negotiated
writeback cache. -/
def protocolPassthroughEnabled (abi : Shim.Abi) (protocol : Pump.ProtocolVersion) : Bool :=
  Backing.passthroughEnabled abi protocol.flags protocol.flags2 protocol.maxStackDepth

/-- Counters recorded by the mixed passthrough handler for checks and the mounted server. -/
structure Stats where
  /-- Backing opens that replied `FOPEN_PASSTHROUGH` with a kernel backing id. -/
  opensBacking : Nat := 0
  /-- Virtual opens that replied with `openFlags = 0` and `backingId = 0`. -/
  opensVirtual : Nat := 0
  /-- Read requests whose Mem handle carries a passthrough payload (answered `ENOSYS`). -/
  readsBacking : Nat := 0
  /-- Read requests whose Mem handle carries a virtual snapshot payload. -/
  readsVirtual : Nat := 0
  /-- Requests other than `OPEN`, `READ`, and `RELEASE`, including directory operations and
  no-reply forget notifications. -/
  metadataRequests : Nat := 0
  /-- `RELEASE` requests handled. -/
  releases : Nat := 0
  /-- `OPEN` requests refused by the Mem authorization/provider outcome. -/
  deniedOpens : Nat := 0
  /-- Backing `OPEN` requests whose adapter registration failed. -/
  registerFailures : Nat := 0
  /-- `RELEASE` requests whose adapter close failed. -/
  releaseFailures : Nat := 0
  /-- A one-line description of the most recent handler error, if any. -/
  lastError : Option String := none
  deriving Repr, BEq, Inhabited

/-- A readable cell of handler statistics. -/
structure StatsCell where
  private mk ::
  private cell : Std.Mutex Stats

namespace StatsCell

/-- Read a consistent snapshot of the handler statistics. -/
def snapshot (stats : StatsCell) : IO Stats :=
  stats.cell.atomically do
    pure (← get)

private def modify (stats : StatsCell) (f : Stats → Stats) : IO Unit :=
  stats.cell.atomically do
    let current ← get
    set (f current)

end StatsCell

private structure MemObservation where
  result : Except Fuse.Errno Fuse.Reply
  openHandle : Option Fuse.Projection.Handle := none
  readHandle : Option Fuse.Projection.Handle := none

private def runMem (state : Std.Mutex Fuse.Mem.State) (request : Fuse.Request) :
    IO MemObservation :=
  state.atomically do
    let current ← get
    let (next, result) := Fuse.Mem.handleRequest current request
    set next
    let openHandle :=
      match result, request.body with
      | .ok (.open out), .open _ =>
        Fuse.Projection.HandleTable.findHandle? next.handles out.fh
      | _, _ => none
    let readHandle :=
      match request.body with
      | .read readIn =>
        Fuse.Projection.HandleTable.findHandle? next.handles readIn.fh
      | _ => none
    pure { result := result, openHandle := openHandle, readHandle := readHandle }

private def rollbackHandle (state : Std.Mutex Fuse.Mem.State) (fh : UInt64) : IO Unit :=
  state.atomically do
    let current ← get
    set { current with
      handles := Fuse.Projection.HandleTable.releaseHandle current.handles fh }

/-- Create a mixed backing/virtual request handler and its statistics cell. Every request runs
`Fuse.Mem.handleRequest` under the Mem state mutex on the pump's LeanIn runtime. A successful
`OPEN` for a handle whose payload is `passthrough logicalId` registers `(fh, nodeId, logicalId)`
with `adapter` (which refuses registration before any file open or ioctl unless passthrough was
negotiated) and rewrites the reply to `openFlags = abi.fopenPassthrough` with the returned kernel
backing id as `Int32`. When `blocking` is supplied, adapter registration and release run on that
`BlockingRunner`'s pool; when absent, they run inline. A registration failure removes the
allocated Mem handle (the monotonic `nextFh` is not rolled back), leaves no adapter entry or
descriptor, records the failure, and replies with the mapped errno. Virtual and denied opens keep
the Mem reply unchanged. A `RELEASE` removes the Mem handle and then releases the adapter mapping
for `releaseIn.fh`, replying with a mapped error if the last backing close fails while the
mapping and entry remain removed. All other requests pass through unchanged; a backing `READ`
keeps the Mem `ENOSYS` refusal and is counted. A failed blocking job maps to `Fuse.Errno.io`. -/
def handlerWithStats (state : Std.Mutex Fuse.Mem.State) (adapter : Backing.Adapter)
    (abi : Shim.Abi := adapter.abi)
    (blocking : Option Pump.BlockingRunner := none) : IO (Pump.Handler × StatsCell) := do
  let cell ← Std.Mutex.new ({} : Stats)
  let stats : StatsCell := { cell := cell }
  let modifyStats (f : Stats → Stats) : LeanIn.Task.Async Unit :=
    LeanIn.Task.Async.ofIO (StatsCell.modify stats f)
  let runAdapter {α : Type} (act : IO α) : LeanIn.Task.Async (Except IO.Error α) :=
    match blocking with
    | some runner => Pump.runBlocking runner.pool runner.hooks act
    | none =>
        LeanIn.Task.Async.ofIO <| do
          try
            pure (.ok (← act))
          catch err =>
            pure (.error err)
  let handleRequest : Fuse.Request → Pump.InterruptContext →
      LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := fun request _context => do
    let observed ← LeanIn.Task.Async.ofIO (runMem state request)
    match request.body with
    | .open _ =>
      match observed.result with
      | .error _ =>
        modifyStats fun current =>
          { current with deniedOpens := current.deniedOpens + 1 }
        pure observed.result
      | .ok (.open out) =>
        match observed.openHandle with
        | some handle =>
          match handle.payload with
          | .passthrough logicalId =>
            match ← runAdapter (adapter.register handle.fh handle.nodeId logicalId) with
            | .ok (.ok kernelId) =>
              modifyStats fun current =>
                { current with opensBacking := current.opensBacking + 1 }
              pure (.ok (.open
                { out with
                  openFlags := abi.fopenPassthrough
                  backingId := Int32.ofUInt32 kernelId }))
            | .ok (.error err) =>
              LeanIn.Task.Async.ofIO (rollbackHandle state out.fh)
              let rawErrno := Backing.Error.toErrno err
              modifyStats fun current =>
                { current with
                  registerFailures := current.registerFailures + 1
                  lastError := some
                    s!"open backing fh={out.fh} node={handle.nodeId}: {Backing.Error.describe err} (errno {rawErrno})" }
              pure (.error (errnoToFuse rawErrno))
            | .error ioErr =>
              LeanIn.Task.Async.ofIO (rollbackHandle state out.fh)
              modifyStats fun current =>
                { current with
                  registerFailures := current.registerFailures + 1
                  lastError := some
                    s!"open backing fh={out.fh} node={handle.nodeId}: blocking job failed: {toString ioErr}" }
              pure (.error .io)
          | .virtual _ =>
            modifyStats fun current =>
              { current with opensVirtual := current.opensVirtual + 1 }
            pure observed.result
          | .writableVirtual _ =>
            modifyStats fun current =>
              { current with opensVirtual := current.opensVirtual + 1 }
            pure observed.result
        | none => pure observed.result
      | _ => pure observed.result
    | .read _ =>
      match observed.readHandle with
      | some handle =>
        match handle.payload with
        | .passthrough _ =>
          modifyStats fun current =>
            { current with readsBacking := current.readsBacking + 1 }
        | .virtual _ =>
          modifyStats fun current =>
            { current with readsVirtual := current.readsVirtual + 1 }
        | .writableVirtual _ =>
          modifyStats fun current =>
            { current with readsVirtual := current.readsVirtual + 1 }
      | none => pure ()
      pure observed.result
    | .release releaseIn =>
      modifyStats fun current =>
        { current with releases := current.releases + 1 }
      match ← runAdapter (adapter.release releaseIn.fh) with
      | .ok (.ok ()) => pure observed.result
      | .ok (.error err) =>
        let rawErrno := Backing.Error.toErrno err
        modifyStats fun current =>
          { current with
            releaseFailures := current.releaseFailures + 1
            lastError := some
              s!"release fh={releaseIn.fh}: {Backing.Error.describe err} (errno {rawErrno})" }
        pure (.error (errnoToFuse rawErrno))
      | .error ioErr =>
        modifyStats fun current =>
          { current with
            releaseFailures := current.releaseFailures + 1
            lastError := some
              s!"release fh={releaseIn.fh}: blocking job failed: {toString ioErr}" }
        pure (.error .io)
    | _ =>
      modifyStats fun current =>
        { current with metadataRequests := current.metadataRequests + 1 }
      pure observed.result
  let handler : Pump.Handler :=
    { handle := handleRequest
      forget := fun _ _ =>
        modifyStats fun current =>
          { current with metadataRequests := current.metadataRequests + 1 } }
  pure (handler, stats)

/-- Create a mixed backing/virtual request handler over `Fuse.Mem` and `adapter` without exposing
its statistics cell. -/
def handler (state : Std.Mutex Fuse.Mem.State) (adapter : Backing.Adapter)
    (abi : Shim.Abi := adapter.abi)
    (blocking : Option Pump.BlockingRunner := none) : IO Pump.Handler := do
  let (handler, _stats) ← handlerWithStats state adapter abi blocking
  pure handler

end LeanInFuseDevice.Passthrough
