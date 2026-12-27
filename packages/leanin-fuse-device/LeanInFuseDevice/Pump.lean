import LeanIn
import Fuse.Wire
import Fuse.Op
import Fuse.Session
import Fuse.Mem
import LeanInFuse.Dynamic
import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source

/-!
# `LeanInFuseDevice.Pump`

The FUSE device pump over a pair of `Source`s: the fuse descriptor source and the separate stop
descriptor source. It owns its own `Fuse.Session.State`, async handler, interrupt context, pending
table, and bounded reply queue, and runs every concurrency step as a LeanIn task on the carrier
loop — no dedicated reader or writer thread and no foreign-thread push. `Handler.handle` and
`Handler.forget` run over `LeanIn.Task.Async` and are awaited directly by the pump; `Handler.ofIO`
adapts fast synchronous IO handlers, `Handler.ofBlockingIO` and `runBlocking` offload genuinely
blocking work to a LeanIn blocking pool held by a `BlockingRunner`, and
`InterruptContext.awaitSignal` lets a pending handler observe interruption or stop cooperatively.

Per cycle, one in-flight slot is admitted (bounded by `maxInFlight`; when the bound is reached the
pump parks on the slot or the stop readiness, whichever comes first), then fuse readiness and stop
readiness are raced as two withdrawable waits on two separate sources. The losing wait is withdrawn
idempotently before anything else; stop is checked first, and a stop that wins or observed a
completion before the read is issued means no read. Only then does the pump issue one read for
exactly one complete FUSE request frame into a buffer at least `FUSE_MIN_READ_BUFFER` (8192) and at
least the negotiated max request after `INIT`, capped at `IoSource.maxReadSize` (4 MiB). A frame
whose header length does not match the bytes returned is a typed protocol error.

Each dispatched request runs as its own LeanIn task, settled through `Fuse.Session.onReply` and
`Fuse.Op.encodeReply`, correlated by the requesting unique. Entry, create, attribute, readdirplus,
and statx replies are encoded with `Fuse.Session.zeroValidityPolicy` applied to their entry and
attribute validity fields. Complete reply frames are queued in a
single FIFO bounded by `maxQueuedReplies` and written by one ordered writer task as one complete
concatenated frame per `write` call. A short accepted count aborts the connection with a typed
error and no retry or remainder. Interrupts signal the matching pending context with no extra
reply; the session answers a missing/settled target with `EAGAIN`.

Startup validates the configuration, runs `Hooks.onFuseSource`, registers `Hooks.onPump` before
the pump handle is exposed, then awaits the `Hooks.onStart` startup hook before the pump loop and
reply writer start; a startup failure is recorded as `Error.startupFailed` and follows the normal
cleanup path. On stop, EOF, `DESTROY`/close, read/protocol error, or a write failure, the pump
stops admission and reading, signals every pending context, awaits all request tasks, flushes the
complete reply queue (`DESTROY`'s reply included once), closes both sources once, runs the
one-shot shutdown hook (unmount) once, and returns a typed result. A write of a valid kernel
notification frame that fails with libuv `ENOENT` is suppressed by dropping just that frame;
every other write failure still aborts the connection.
-/

namespace LeanInFuseDevice

namespace Pump

/-- Pump configuration. Both bounds default to 16; either being zero is refused with
`Error.invalidConfig` before any source or device contact. `sessionConfig` is the pure
`Fuse.Session.Config` handed to `Fuse.Session.init`; its defaults preserve the conservative
non-passthrough behavior. -/
structure Config where
  /-- Maximum admitted-but-unsettled requests. Must be positive. -/
  maxInFlight : Nat := 16
  /-- Maximum complete reply frames buffered awaiting the ordered writer. Must be positive. -/
  maxQueuedReplies : Nat := 16
  /-- The session negotiation and limit configuration. -/
  sessionConfig : Fuse.Session.Config := {}
  deriving Repr, BEq, Inhabited

namespace Config

/-- Whether both configured bounds are positive. -/
def valid (config : Config) : Bool :=
  config.maxInFlight > 0 && config.maxQueuedReplies > 0

end Config

/-- A typed pump failure. -/
inductive Error where
  /-- The configured bounds are not both positive; refused before source or device contact. -/
  | invalidConfig (maxInFlight maxQueuedReplies : Nat)
  /-- A source descriptor could not be resolved to a live descriptor. -/
  | invalidDescriptor (detail : String)
  /-- Reading or waiting for fuse readiness failed. -/
  | readFailed (detail : String)
  /-- Writing a complete reply frame failed. -/
  | writeFailed (detail : String)
  /-- The write accepted fewer bytes than the complete frame; the connection aborted without a
  retry or remainder. -/
  | shortWrite (expected accepted : Nat)
  /-- A read result was not one complete, self-consistent FUSE request frame. -/
  | protocolError (detail : String)
  /-- The startup hook failed after configuration validation and before the pump loop started. -/
  | startupFailed (detail : String)
  /-- Mounting the filesystem failed before the pump loop started. -/
  | mountFailed (detail : String)
  /-- Closing a source or running the shutdown hook failed. -/
  | cleanupFailed (detail : String)
  deriving Repr, BEq, Inhabited

namespace Error

/-- A one-line description of a pump error. -/
def describe : Error → String
  | .invalidConfig maxInFlight maxQueuedReplies =>
    s!"invalid config: maxInFlight={maxInFlight}, maxQueuedReplies={maxQueuedReplies} (both must be positive)"
  | .invalidDescriptor detail => s!"invalid descriptor: {detail}"
  | .readFailed detail => s!"read failed: {detail}"
  | .writeFailed detail => s!"write failed: {detail}"
  | .shortWrite expected accepted =>
    s!"short write: wrote {accepted} of {expected} bytes"
  | .protocolError detail => s!"protocol error: {detail}"
  | .startupFailed detail => s!"startup failed: {detail}"
  | .mountFailed detail => s!"mount failed: {detail}"
  | .cleanupFailed detail => s!"cleanup failed: {detail}"

end Error

/-- The FUSE protocol version and flags negotiated by the kernel `INIT` exchange. -/
structure ProtocolVersion where
  /-- The negotiated protocol major version. -/
  major : UInt32
  /-- The negotiated protocol minor version, bounded by the session and kernel minor versions. -/
  minor : UInt32
  /-- The negotiated `fuse_init_out.flags`. -/
  flags : UInt32 := 0
  /-- The negotiated `fuse_init_out.flags2`. -/
  flags2 : UInt32 := 0
  /-- The negotiated `fuse_init_out.maxStackDepth`. -/
  maxStackDepth : UInt32 := 0
  deriving Repr, BEq, Inhabited

/-- The cooperative interruption signal for one pending request. The pump marks it when an
`INTERRUPT` targets this request or when the connection stops; the handler observes it through
`interrupted` or awaits it through `awaitSignal`. -/
structure InterruptContext where
  private mk ::
  private signalCell : Std.Mutex Bool
  private signalJoin : LeanIn.Task.Join Unit
  private signalPush : LeanIn.Task.Item → BaseIO Unit

namespace InterruptContext

/-- Whether this request's context has been marked interrupted. -/
def interrupted (ctx : InterruptContext) : IO Bool :=
  ctx.signalCell.atomically do
    pure (← get)

/-- Mark this request's context interrupted. Idempotent; settles the awaitable signal and wakes
every `awaitSignal` waiter. -/
def signal (ctx : InterruptContext) : IO Unit := do
  ctx.signalCell.atomically do
    set true
  LeanIn.Task.Join.resolveFirst ctx.signalJoin ctx.signalPush ()

/-- Wait until this request's context is signaled. Returns immediately when the signal has
already been settled. -/
def awaitSignal (ctx : InterruptContext) : LeanIn.Task.Async Unit :=
  ⟨fun k context => LeanIn.Task.Join.onReady ctx.signalJoin context k⟩

private def fresh (push : LeanIn.Task.Item → BaseIO Unit) : IO InterruptContext := do
  let cell ← Std.Mutex.new false
  let join ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  pure ⟨cell, join, push⟩

end InterruptContext

/-- A blocking pool together with the liveness hooks `LeanIn.Runtime.spawnBlockingE` requires. -/
structure BlockingRunner where
  pool : LeanIn.Runtime.BlockingPool
  hooks : LeanIn.Runtime.Hooks

namespace BlockingRunner

/-- Start a blocking pool of `workers` threads and its hooks. -/
def new (workers : Nat) : IO BlockingRunner := do
  let pool ← LeanIn.Runtime.BlockingPool.new workers
  let hooks ← LeanIn.Runtime.Hooks.new
  pure { pool, hooks }

/-- Shut the blocking pool down and wait until every worker drained its queue and exited. -/
def shutdown (runner : BlockingRunner) : IO Unit := do
  LeanIn.Runtime.BlockingPool.shutdownAndWait runner.pool

end BlockingRunner

/-- Run one blocking `IO` action on `pool` through `LeanIn.Runtime.spawnBlockingE`, returning
its outcome as a value. The continuation resumes on a carrier, not on the pool thread; a thrown
`IO.Error` is carried as `.error`. -/
def runBlocking {α : Type} (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks) (act : IO α) :
    LeanIn.Task.Async (Except IO.Error α) :=
  LeanIn.Runtime.spawnBlockingE pool hooks act

/-- The injected request handler: `handle` produces one request's result, `forget` receives each
no-reply forget notification in order. Both run on the pump's LeanIn runtime. -/
structure Handler where
  handle : Fuse.Request → InterruptContext →
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply)
  forget : UInt64 → UInt64 → LeanIn.Task.Async Unit := fun _ _ => pure ()

namespace Handler

/-- Adapt a fast synchronous `IO` handler into a `Task.Async` handler. A typed reply or errno is
passed unchanged; a thrown `IO.Error` maps to `Fuse.Errno.io`. -/
def ofIO
    (handle : Fuse.Request → InterruptContext → IO (Except Fuse.Errno Fuse.Reply))
    (forget : UInt64 → UInt64 → IO Unit := fun _ _ => pure ()) : Handler :=
  { handle := fun request context => LeanIn.Task.Async.ofIO <| do
      try
        handle request context
      catch _ =>
        pure (.error .io)
    forget := fun nodeid nlookup => LeanIn.Task.Async.ofIO (forget nodeid nlookup) }

/-- Adapt a genuinely blocking synchronous `IO` handler into a `Task.Async` handler whose
callbacks run on `pool` through `LeanIn.Runtime.spawnBlockingE` with `hooks`. A typed reply or
errno is passed unchanged; a failed blocking job maps to `Fuse.Errno.io`; a failed forget job is
rethrown. -/
def ofBlockingIO (pool : LeanIn.Runtime.BlockingPool)
    (hooks : LeanIn.Runtime.Hooks)
    (handle : Fuse.Request → InterruptContext → IO (Except Fuse.Errno Fuse.Reply))
    (forget : UInt64 → UInt64 → IO Unit := fun _ _ => pure ()) : Handler :=
  { handle := fun request context => do
      match ← runBlocking pool hooks (handle request context) with
      | .ok result => pure result
      | .error _ => pure (.error .io)
    forget := fun nodeid nlookup => do
      match ← runBlocking pool hooks (forget nodeid nlookup) with
      | .ok () => pure ()
      | .error err => LeanIn.Task.Async.ofIO (throw err) }

end Handler

/-- A read-only observation of pump progress. -/
structure Snapshot where
  /-- Admitted requests whose handlers have not settled yet. -/
  inFlight : Nat := 0
  /-- Complete reply frames buffered awaiting or in the writer. -/
  queuedReplies : Nat := 0
  /-- Requesting uniques still pending in dispatch order. -/
  pendingUniques : List UInt64 := []
  /-- The current single-read buffer size. -/
  readBufferSize : Nat := Fuse.minReadBuffer
  /-- Whether the fuse source has been closed by the pump. -/
  fuseClosed : Bool := false
  /-- Whether the stop source has been closed by the pump. -/
  stopClosed : Bool := false
  /-- Whether the writer has been asked to stop. -/
  writerStopped : Bool := false
  /-- The kernel `INIT` request's minor protocol version, once an `INIT` request arrived. -/
  kernelInitMinor : Option UInt32 := none
  /-- The negotiated FUSE protocol version after the `INIT` exchange, exposed once negotiated. -/
  negotiatedProtocol : Option ProtocolVersion := none
  /-- The recorded connection failure, if any. -/
  abort : Option Error := none
  deriving Repr, BEq, Inhabited

/-- The size of the header/page allowance added to the negotiated INIT `maxWrite` when sizing one
read buffer. Request frames carry the in-header and opcode body around the write payload. -/
def readBufferHeaderAllowance : Nat := Fuse.inHeaderSize + 4096

/-- The single-read buffer size: at least the advertised minimum read buffer (`max 8192
minReadBuffer`), at least `maxWrite + readBufferHeaderAllowance` once INIT negotiations are known,
capped at `IoSource.maxReadSize` (4194304). -/
def readBufferSizeFor (minReadBuffer : Nat) (negotiatedMaxWrite : Option UInt32) : Nat :=
  let base := max Fuse.minReadBuffer minReadBuffer
  let wanted :=
    match negotiatedMaxWrite with
    | none => base
    | some maxWrite => max base (maxWrite.toNat + readBufferHeaderAllowance)
  min wanted LeanIn.Runtime.Io.IoSource.maxReadSize

private structure PendingRequest where
  unique : UInt64
  context : InterruptContext

private structure CoreState where
  session : Fuse.Session.State
  pending : List PendingRequest := []
  replies : List ByteArray := []
  writerStop : Bool := false
  fuseClosed : Bool := false
  stopClosed : Bool := false
  emissionsClosed : Bool := false
  abort : Option Error := none
  kernelInitMinor : Option UInt32 := none
  negotiatedProtocol : Option ProtocolVersion := none
  minReadBuffer : Nat := Fuse.minReadBuffer
  readBufferSize : Nat := Fuse.minReadBuffer

end Pump

/-- The callback subset stored on a pump; the public `Hooks` record also carries `onPump`, whose
argument is the constructed pump handle. -/
private structure HookCallbacks where
  onShutdown : IO (Except String Unit) := pure (.ok ())
  onNegotiated : Pump.ProtocolVersion → IO Unit := fun _ => pure ()
  onFuseSource : Source → IO Unit := fun _ => pure ()
  onStart : LeanIn.Task.Async (Except String Unit) := pure (.ok ())
  onBeforeClose : IO (Except String Unit) := pure (.ok ())

/-- The pump state: configuration, fuse and stop sources, handler, hooks, and the shared bookkeeping
that the pump loop, reply writer, and per-request tasks coordinate through. -/
structure Pump where
  config : Pump.Config
  fuse : Source
  stop : Source
  handler : Pump.Handler
  private hooks : HookCallbacks
  private onPumpCell : Std.Mutex (Option (Unit → IO Unit))
  private state : Std.Mutex Pump.CoreState
  private replySignal : LeanIn.Task.Sync.Semaphore
  private replyCapacity : LeanIn.Task.Sync.Semaphore
  private inFlightCapacity : LeanIn.Task.Sync.Semaphore
  private abortSignal : LeanIn.Task.Join Unit
  private emitMutex : LeanIn.Task.Sync.Mutex
  private emitterGroup : LeanIn.Task.Sync.WaitGroup

namespace Pump

/-- Lifecycle hooks for one pump run. -/
structure Hooks where
  /-- Run once after the pump has drained and closed both sources (for example, unmounting the
  fuse mount). A returned failure is recorded as `Error.cleanupFailed` when the run has no
  earlier failure. -/
   onShutdown : IO (Except String Unit) := pure (.ok ())
  /-- Run once when the session has negotiated a FUSE protocol version from the `INIT` exchange.
  The pump has recorded the version before the hook runs. -/
  onNegotiated : ProtocolVersion → IO Unit := fun _ => pure ()
  /-- Run once after configuration validation and before the pump loop starts, receiving the
  live fuse source (for example, to capture it for backing-id ioctls). Runs before `onPump` and
  `onStart`. -/
  onFuseSource : Source → IO Unit := fun _ => pure ()
  /-- Run once after configuration validation and `onFuseSource`, and before the pump loop and
  reply writer start (for example, to register a fixture tree on the pump runtime). A returned
  failure is recorded as `Error.startupFailed`; the pump then runs the normal cleanup path,
  closing both sources once and running the shutdown hook once. -/
  onStart : LeanIn.Task.Async (Except String Unit) := pure (.ok ())
  /-- Run once after the pump has drained and flushed replies, and before either source is
  closed (for example, to close kernel backing ids while the fuse descriptor is still live). A
  returned failure is recorded as `Error.cleanupFailed` when the run has no earlier failure. -/
  onBeforeClose : IO (Except String Unit) := pure (.ok ())
  /-- Run once after configuration validation and the live fuse-source hook, receiving the live
  pump handle (for example, to retain it for dynamic refresh triggers). Runs before `onStart`. -/
  onPump : Pump → IO Unit := fun _ => pure ()

instance : Inhabited Hooks := ⟨{}⟩

/-- Create a pump over separate fuse and stop sources. No source or device operation runs here;
an invalid configuration is refused by `runAsync` before any contact. -/
def new (config : Config) (fuse stop : Source) (handler : Handler)
    (hooks : Hooks := {}) : IO Pump := do
  let state ← Std.Mutex.new
    ({ session := Fuse.Session.init config.sessionConfig
       pending := []
       replies := []
       writerStop := false
       fuseClosed := false
       stopClosed := false
       emissionsClosed := false
       abort := none
       kernelInitMinor := none
       negotiatedProtocol := none
       minReadBuffer := Fuse.minReadBuffer
       readBufferSize := Fuse.minReadBuffer } : CoreState)
  let replySignal ← LeanIn.Task.Sync.Semaphore.new 0
  let replyCapacity ← LeanIn.Task.Sync.Semaphore.new config.maxQueuedReplies
  let inFlightCapacity ← LeanIn.Task.Sync.Semaphore.new config.maxInFlight
  let abortSignal ←
    (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let emitMutex ← LeanIn.Task.Sync.Mutex.new
  let emitterGroup ← LeanIn.Task.Sync.WaitGroup.new
  let onPumpCell ← Std.Mutex.new (none : Option (Unit → IO Unit))
  let callbacks : HookCallbacks :=
    { onShutdown := hooks.onShutdown
      onNegotiated := hooks.onNegotiated
      onFuseSource := hooks.onFuseSource
      onStart := hooks.onStart
      onBeforeClose := hooks.onBeforeClose }
  let pump : Pump :=
    { config, fuse, stop, handler, hooks := callbacks, onPumpCell, state, replySignal,
      replyCapacity, inFlightCapacity, abortSignal, emitMutex, emitterGroup }
  onPumpCell.atomically do
    set (some (fun () => hooks.onPump pump))
  pure pump

/-- Read-only observation of in-flight requests, queued replies, pending uniques, buffer size,
source closes, and the recorded failure. -/
def snapshot (pump : Pump) : IO Snapshot :=
  pump.state.atomically do
    let st ← get
    pure
      { inFlight := st.pending.length
        queuedReplies := st.replies.length
        pendingUniques := st.pending.map (fun handle => handle.unique)
        readBufferSize := st.readBufferSize
        fuseClosed := st.fuseClosed
        stopClosed := st.stopClosed
        writerStopped := st.writerStop
        kernelInitMinor := st.kernelInitMinor
        negotiatedProtocol := st.negotiatedProtocol
        abort := st.abort }

private def modifyState {α : Type} (pump : Pump) (f : CoreState → α × CoreState) :
    LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO <| pump.state.atomically do
    let st ← get
    let (out, st') := f st
    set st'
    pure out

/-- Encode a reply frame with the zero-validity staleness policy applied to entry, create,
attribute, readdirplus, and statx replies, preserving every other field. -/
private def encodeReplyFrame (unique : UInt64) (result : Except Fuse.Errno Fuse.Reply) :
    ByteArray :=
  let policy := Fuse.Session.zeroValidityPolicy
  let bounded :=
    match result with
    | .ok (.entry entry) =>
      .ok (.entry (Fuse.Session.applyEntryValidity policy entry))
    | .ok (.create entry openOut) =>
      .ok (.create (Fuse.Session.applyEntryValidity policy entry) openOut)
    | .ok (.attr attr) =>
      .ok (.attr (Fuse.Session.applyAttrValidity policy attr))
    | .ok (.readdirplus entries) =>
      .ok (.readdirplus (entries.map fun dirent =>
        { dirent with entry := Fuse.Session.applyEntryValidity policy dirent.entry }))
    | .ok (.statx out) =>
      .ok (.statx { out with
        attrValid := policy.attrValid
        attrValidNsec := policy.attrValidNsec })
    | other => other
  Fuse.encodeReply unique bounded

private def abortError (pump : Pump) : LeanIn.Task.Async (Option Error) :=
  pump.modifyState fun st => (st.abort, st)

private def recordFailure (pump : Pump) (err : Error) : LeanIn.Task.Async Unit := do
  pump.modifyState fun st =>
    match st.abort with
    | some _ => ((), st)
    | none => ((), { st with abort := some err })

private def recordFailureAndWake (pump : Pump) (err : Error) : LeanIn.Task.Async Unit := do
  let newly ← pump.modifyState fun st =>
    match st.abort with
    | some _ => (false, st)
    | none => (true, { st with abort := some err })
  if newly then
    let push ← LeanIn.Task.Async.push
    let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? pump.abortSignal push ())
    pure ()

private def releaseCount (sem : LeanIn.Task.Sync.Semaphore) (count : Nat) :
    LeanIn.Task.Async Unit := do
  for _ in [0:count] do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Semaphore.release sem push

private def signalPending (pump : Pump) : LeanIn.Task.Async Unit := do
  let contexts ← pump.modifyState fun st =>
    (st.pending.map (fun handle => handle.context), st)
  for context in contexts do
    context.signal

private def cancelTask {α : Type} (task : LeanIn.Task.Task α) (value : α) :
    LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel task push value)

private inductive SlotSignal where
  | slot
  | stop (outcome : ReadyOutcome)

private inductive SlotEvent where
  | acquired
  | stopped

/-- Admit one in-flight slot, or observe the stop source if no slot is free. The fast path takes a
permit immediately without arming any wait. When full, the stop readiness wait and a parked permit
acquisition race as LeanIn tasks; stop winning cancels the acquisition (a cancelled semaphore
waiter consumes no permit) and withdraws the losing wait. A stop completion observed before the
slot is returned is checked first and releases the acquired permit, so stop wins. -/
private def admit (pump : Pump) : LeanIn.Task.Async SlotEvent := do
  let immediate ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Sync.Semaphore.tryAcquire pump.inFlightCapacity)
  if immediate then
    pure .acquired
  else
    let stopWait ← Source.startWait pump.stop true false
    let hSlot ← LeanIn.Task.Async.spawn (do
      let _ ← LeanIn.Task.Sync.Semaphore.acquire pump.inFlightCapacity
      pure SlotSignal.slot)
    let hStop ← LeanIn.Task.Async.spawn (do
      let outcome ← stopWait.await
      pure (SlotSignal.stop outcome))
    let (idx, _) ← LeanIn.Task.select hSlot [hStop]
    match idx with
    | 0 =>
        stopWait.withdraw
        let stopSig ← LeanIn.Task.Async.await hStop
        let _ ← LeanIn.Task.Async.await hSlot
        match stopSig with
        | .stop (.ready _) | .stop (.failed _) =>
            releaseCount pump.inFlightCapacity 1
            pure .stopped
        | _ => pure .acquired
    | _ =>
        cancelTask hSlot SlotSignal.slot
        let _ ← LeanIn.Task.Async.await hSlot
        let _ ← LeanIn.Task.Async.await hStop
        pure .stopped

private inductive ReadinessSignal where
  | fuse (outcome : ReadyOutcome)
  | stop (outcome : ReadyOutcome)
  | abort

private inductive ReadinessEvent where
  | stopped
  | aborted
  | fuseReady
  | fuseFailed (failure : SourceFailure)

/-- Race separate fuse-readable and stop-readable withdrawable waits as LeanIn tasks, alongside
the pump's internal abort signal. The losing readiness wait is withdrawn immediately via its
idempotent action; both wait tasks are awaited after withdrawal so a completion that already won
still delivers once and the withdrawal path observes it. Stop is checked first: a stop completion
that won or arrived before the read is issued wins over a fuse-ready result. Never withdraws an
in-flight read (no read is started here). -/
private def raceReadiness (pump : Pump) : LeanIn.Task.Async ReadinessEvent := do
  let fuseWait ← Source.startWait pump.fuse true false
  let stopWait ← Source.startWait pump.stop true false
  let hFuse ← LeanIn.Task.Async.spawn (do
    let outcome ← fuseWait.await
    pure (ReadinessSignal.fuse outcome))
  let hStop ← LeanIn.Task.Async.spawn (do
    let outcome ← stopWait.await
    pure (ReadinessSignal.stop outcome))
  let hAbort ← LeanIn.Task.Async.spawn (do
    let _ ← Source.awaitJoin pump.abortSignal
    pure ReadinessSignal.abort)
  let (idx, _) ← LeanIn.Task.select hFuse [hStop, hAbort]
  let (fuseSig, stopSig) ←
    match idx with
    | 0 =>
        stopWait.withdraw
        cancelTask hAbort ReadinessSignal.abort
        let fuseSig ← LeanIn.Task.Async.await hFuse
        let stopSig ← LeanIn.Task.Async.await hStop
        let _ ← LeanIn.Task.Async.await hAbort
        pure (fuseSig, stopSig)
    | 1 =>
        fuseWait.withdraw
        cancelTask hAbort ReadinessSignal.abort
        let fuseSig ← LeanIn.Task.Async.await hFuse
        let stopSig ← LeanIn.Task.Async.await hStop
        let _ ← LeanIn.Task.Async.await hAbort
        pure (fuseSig, stopSig)
    | _ =>
        fuseWait.withdraw
        stopWait.withdraw
        let fuseSig ← LeanIn.Task.Async.await hFuse
        let stopSig ← LeanIn.Task.Async.await hStop
        let _ ← LeanIn.Task.Async.await hAbort
        pure (fuseSig, stopSig)
  match stopSig with
  | .stop (.ready _) | .stop (.failed _) =>
      pure .stopped
  | _ =>
      let abort? ← pump.abortError
      match abort? with
      | some _ => pure .aborted
      | none =>
          match fuseSig with
          | .fuse (.ready _) => pure .fuseReady
          | .fuse (.failed failure) => pure (.fuseFailed failure)
          | _ => pure .aborted

private def closeFuseOnce (pump : Pump) : LeanIn.Task.Async Unit := do
  let closeFuse ← pump.modifyState fun st =>
    if st.fuseClosed then
      (false, st)
    else
      (true, { st with fuseClosed := true })
  if closeFuse then
    match ← pump.fuse.close with
    | .ok () => pure ()
    | .error failure =>
        pump.recordFailure
          (.cleanupFailed s!"closing fuse source: {SourceFailure.describe failure}")

private def closeStopOnce (pump : Pump) : LeanIn.Task.Async Unit := do
  let closeStop ← pump.modifyState fun st =>
    if st.stopClosed then
      (false, st)
    else
      (true, { st with stopClosed := true })
  if closeStop then
    match ← pump.stop.close with
    | .ok () => pure ()
    | .error failure =>
        pump.recordFailure
          (.cleanupFailed s!"closing stop source: {SourceFailure.describe failure}")

/-- Abort the connection after a write failure or short write: record the typed failure (keeping
an earlier failure), wake the pump's abort signal, clear every remaining queued frame (no retry or
remainder is written), release the reply capacity permits they held, signal every pending request
context so its task can finish cooperatively, and close the fuse source once so a read already
parked awaiting input is settled with the source's closed refusal rather than left hung. -/
private def abortOnWriteFailure (pump : Pump) (err : Error) :
    LeanIn.Task.Async Error := do
  let (contexts, dropped) ← pump.modifyState fun st =>
    let contexts := st.pending.map (fun handle => handle.context)
    let dropped := st.replies.length
    let abort :=
      match st.abort with
      | some existing => some existing
      | none => some err
    ((contexts, dropped), { st with abort := abort, replies := [] })
  let push ← LeanIn.Task.Async.push
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst? pump.abortSignal push ())
  for _ in [0:dropped] do
    releaseCount pump.replyCapacity 1
  for context in contexts do
    context.signal
  pump.closeFuseOnce
  let recorded ← pump.abortError
  match recorded with
  | some existing => pure existing
  | none => pure err

/-- One dispatched request's LeanIn task: run the handler, settle the unique through
`Fuse.Session.onReply`, and enqueue the single complete encoded reply frame (if the session emits
one) atomically with removing the pending handle. The reply correlates to the requesting unique and
is emitted at most once. A write-side abort filters the frame out. -/
private def requestTask (pump : Pump) (request : Fuse.Request) (context : InterruptContext) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let result ← pump.handler.handle request context
  let _ ← LeanIn.Task.Sync.Semaphore.acquire pump.replyCapacity
  let frames ← pump.modifyState fun st =>
    let step := Fuse.Session.onReply st.session request.header.unique result
    let pending := st.pending.filter (fun handle => handle.unique != request.header.unique)
    let frames := step.actions.filterMap fun action =>
      match action with
      | .reply unique reply => some (encodeReplyFrame unique reply)
      | _ => none
    let frames := if st.abort.isSome then [] else frames
    (frames,
      { st with
        session := step.state
        pending := pending
        replies := st.replies ++ frames })
  if frames.isEmpty then
    releaseCount pump.replyCapacity 1
  releaseCount pump.replySignal frames.length
  releaseCount pump.inFlightCapacity 1
  pure result

private structure ActionEffects where
  tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)) := []
  stop : Bool := false

private def performAction (pump : Pump) (action : Fuse.Session.Action) :
    LeanIn.Task.Async ActionEffects := do
  match action with
  | .dispatch request =>
      let push ← LeanIn.Task.Async.resumeShared
      let context ← LeanIn.Task.Async.ofIO (InterruptContext.fresh push)
      let handle : PendingRequest :=
        { unique := request.header.unique, context := context }
      pump.modifyState fun st =>
        ((), { st with pending := st.pending ++ [handle] })
      let task ← LeanIn.Task.Async.spawn (pump.requestTask request context)
      pure { tasks := [task] }
  | .reply unique result =>
      let frame := encodeReplyFrame unique result
      let _ ← LeanIn.Task.Sync.Semaphore.acquire pump.replyCapacity
      let enqueued ← pump.modifyState fun st =>
        if st.abort.isSome then
          (false, st)
        else
          (true, { st with replies := st.replies ++ [frame] })
      if enqueued then
        releaseCount pump.replySignal 1
      else
        releaseCount pump.replyCapacity 1
      pure {}
  | .forget nodeid nlookup =>
      pump.handler.forget nodeid nlookup
      pure {}
  | .batchForget items =>
      items.forM fun item => pump.handler.forget item.nodeid item.nlookup
      pure {}
  | .interrupt target =>
      let context? ← pump.modifyState fun st =>
        ((st.pending.find? (fun handle => handle.unique == target)).map (·.context), st)
      match context? with
      | some context => LeanIn.Task.Async.ofIO (context.signal)
      | none => pure ()
      pure {}
  | .close =>
      pump.signalPending
      pure { stop := true }

private def performActions (pump : Pump) (actions : List Fuse.Session.Action) :
    LeanIn.Task.Async ActionEffects := do
  let mut effects : ActionEffects := {}
  for action in actions do
    let next ← pump.performAction action
    effects :=
      { tasks := effects.tasks ++ next.tasks
        stop := effects.stop || next.stop }
  pure effects

private def validateRequestFrame (bytes : ByteArray) : Except String Unit :=
  match Fuse.decodeInHeader bytes with
  | .error err =>
      .error s!"read result is not a complete FUSE request header ({repr err}, {bytes.size} bytes)"
  | .ok header =>
      if header.len.toNat != bytes.size then
        .error s!"read result length {bytes.size} does not match its FUSE header length {header.len.toNat}"
      else
        .ok ()

private def kernelInitMinorOf (bytes : ByteArray) : Option UInt32 :=
  match Fuse.decodeInHeader bytes with
  | .ok header =>
    if header.opcode == Fuse.opcodeInit then
      match Fuse.decodeRequest bytes with
      | .ok request =>
        match request.body with
        | .init root => some root.minor
        | _ => none
      | .error _ => none
    else
      none
  | .error _ => none

private def negotiatedProtocolOf : List Fuse.Session.Action → Option ProtocolVersion
  | [] => none
  | .reply _ (.ok (.init out)) :: _ =>
    some
      { major := out.major
        minor := out.minor
        flags := out.flags
        flags2 := out.flags2
        maxStackDepth := out.maxStackDepth }
  | _ :: rest => negotiatedProtocolOf rest

private def advanceSession (pump : Pump) (bytes : ByteArray) :
    LeanIn.Task.Async (List Fuse.Session.Action) := do
  let initMinor? := kernelInitMinorOf bytes
  let actions ← pump.modifyState fun st =>
    let step := Fuse.Session.onMessage st.session bytes
    let bufferSize :=
      match step.state.phase with
      | .initialized => readBufferSizeFor st.minReadBuffer (some step.state.config.maxWrite)
      | _ => st.readBufferSize
    let kernelInitMinor :=
      match initMinor? with
      | some minor => some minor
      | none => st.kernelInitMinor
    let negotiatedProtocol :=
      match negotiatedProtocolOf step.actions with
      | some protocol => some protocol
      | none => st.negotiatedProtocol
    (step.actions,
      { st with
        session := step.state
        readBufferSize := bufferSize
        kernelInitMinor := kernelInitMinor
        negotiatedProtocol := negotiatedProtocol })
  match negotiatedProtocolOf actions with
  | some protocol => LeanIn.Task.Async.ofIO (pump.hooks.onNegotiated protocol)
  | none => pure ()
  pure actions

/-- Whether `frame` is a complete, valid, known kernel notification frame accepted by
`Fuse.decodeNotification`. Malformed and non-notification frames remain fatal on write failure. -/
private def isNotificationFrame (frame : ByteArray) : Bool :=
  match Fuse.decodeNotification frame with
  | .ok _ => true
  | .error _ => false

/-- The single ordered reply writer. Waits for a queued frame, writes the complete frame in one
`write` call, accepts only an exact accepted count, and removes the frame and returns its capacity
permit only after the complete write succeeded. A write failure of a valid notification frame with
libuv `ENOENT` is suppressed by dropping just that head frame and continuing with later queued
frames. A short write or any other write failure aborts the connection through
`abortOnWriteFailure`, clearing all remaining frames with no remainder or retry. After drain it
exits once the queue is empty and the pump marked writerStop. -/
private partial def writerLoop (pump : Pump) : LeanIn.Task.Async (Except Error Unit) := do
  let _ ← LeanIn.Task.Sync.Semaphore.acquire pump.replySignal
  let step ← pump.modifyState fun st =>
    match st.replies with
    | frame :: _ => (some frame, st)
    | [] => (none, st)
  match step with
  | some frame =>
      match ← pump.fuse.write frame with
      | .error failure =>
          if isNotificationFrame frame && failure.enoent? then
            pump.modifyState fun st =>
              let replies :=
                match st.replies with
                | _ :: rest => rest
                | [] => []
              ((), { st with replies := replies })
            releaseCount pump.replyCapacity 1
            writerLoop pump
          else
            let err := Error.writeFailed (SourceFailure.describe failure)
            let recorded ← pump.abortOnWriteFailure err
            pure (.error recorded)
      | .ok accepted =>
          if accepted == frame.size then
            pump.modifyState fun st =>
              let replies :=
                match st.replies with
                | _ :: rest => rest
                | [] => []
              ((), { st with replies := replies })
            releaseCount pump.replyCapacity 1
            writerLoop pump
          else if accepted < frame.size then
            let err := Error.shortWrite frame.size accepted
            let recorded ← pump.abortOnWriteFailure err
            pure (.error recorded)
          else
            let err := Error.writeFailed
              s!"write accepted {accepted} bytes for a {frame.size}-byte frame"
            let recorded ← pump.abortOnWriteFailure err
            pure (.error recorded)
  | none =>
      let stopped ← pump.modifyState fun st => (st.writerStop, st)
      if stopped then pure (.ok ()) else writerLoop pump

private def closeSources (pump : Pump) : LeanIn.Task.Async Unit := do
  pump.closeFuseOnce
  pump.closeStopOnce

private def runBeforeCloseHook (pump : Pump) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Async.ofIO pump.hooks.onBeforeClose with
  | .ok () => pure ()
  | .error detail => pump.recordFailure (.cleanupFailed detail)

private def runShutdownHook (pump : Pump) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Async.ofIO pump.hooks.onShutdown with
  | .ok () => pure ()
  | .error detail => pump.recordFailure (.cleanupFailed detail)

/-- Shutdown drain: signal pending request contexts, await every admitted request task, stop the
writer and await it so every queued complete reply is flushed (none after an abort), clear the
tables, run the before-close hook while the fuse source is still live, close the fuse and stop
sources once each, run the shutdown hook once, and return the typed result (the first recorded
connection/cleanup failure, or ok). -/
private def finish (pump : Pump)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  pump.modifyState fun st => ((), { st with emissionsClosed := true })
  pump.signalPending
  for task in tasks do
    let _ ← LeanIn.Task.Async.await task
  let _ ← pump.emitterGroup.wait
  pump.modifyState fun st => ((), { st with writerStop := true })
  releaseCount pump.replySignal 1
  let writerResult ← LeanIn.Task.Async.await writer
  pump.modifyState fun st => ((), { st with replies := [], pending := [] })
  pump.runBeforeCloseHook
  pump.closeSources
  pump.runShutdownHook
  let abort? ← pump.abortError
  match abort? with
  | some err => pure (.error err)
  | none =>
      match writerResult with
      | .ok () => pure (.ok ())
      | .error err => pure (.error err)

/-- The pump loop: admit one in-flight slot, race readiness, issue one read, validate exactly one
request frame, perform every session action, and continue until stop, EOF, close, or failure. -/
private partial def pumpLoop (pump : Pump)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  match ← pump.admit with
  | .stopped =>
      pump.finish tasks writer
  | .acquired =>
      let abort? ← pump.abortError
      match abort? with
      | some _ =>
          releaseCount pump.inFlightCapacity 1
          pump.finish tasks writer
      | none =>
          match ← pump.raceReadiness with
          | .stopped | .aborted =>
              releaseCount pump.inFlightCapacity 1
              pump.finish tasks writer
          | .fuseFailed failure =>
              releaseCount pump.inFlightCapacity 1
              pump.recordFailure
                (.readFailed s!"waiting for fuse readiness: {SourceFailure.describe failure}")
              pump.finish tasks writer
          | .fuseReady =>
              let bufferSize ← pump.modifyState fun st => (st.readBufferSize, st)
              match ← pump.fuse.read bufferSize with
              | .error failure =>
                  releaseCount pump.inFlightCapacity 1
                  pump.recordFailure
                    (.readFailed s!"reading request frame: {SourceFailure.describe failure}")
                  pump.finish tasks writer
              | .ok none =>
                  releaseCount pump.inFlightCapacity 1
                  pump.finish tasks writer
              | .ok (some bytes) =>
                  match validateRequestFrame bytes with
                  | .error detail =>
                      releaseCount pump.inFlightCapacity 1
                      pump.recordFailure (.protocolError detail)
                      pump.finish tasks writer
                  | .ok () =>
                      let actions ← pump.advanceSession bytes
                      let dispatched := actions.any fun action =>
                        match action with
                        | .dispatch _ => true
                        | _ => false
                      let effects ← pump.performActions actions
                      unless dispatched do
                        releaseCount pump.inFlightCapacity 1
                      let tasks := tasks ++ effects.tasks
                      let stalled ← pump.abortError
                      if effects.stop || stalled.isSome then
                        pump.finish tasks writer
                      else
                        pumpLoop pump tasks writer

private def runOnPumpHook (pump : Pump) : LeanIn.Task.Async Unit := do
  let runHook? ← LeanIn.Task.Async.ofIO <| pump.onPumpCell.atomically do
    pure (← get)
  match runHook? with
  | some runHook => LeanIn.Task.Async.ofIO (runHook ())
  | none => pure ()

/-- Run the pump on the caller's LeanIn runtime that drives this computation. The writer task, the
pump loop, and every dispatched request are LeanIn tasks; the fuse and stop sources are only
contacted after the configuration is validated. The caller creates the executor and drives this
task; no executor or carrier is constructed and the runtime is never stopped here. -/
def runAsync (pump : Pump) : LeanIn.Task.Async (Except Error Unit) := do
  if !Config.valid pump.config then
    pure (.error (.invalidConfig pump.config.maxInFlight pump.config.maxQueuedReplies))
  else
    let abi ← LeanIn.Task.Async.ofIO LeanInFuseDevice.Shim.abi
    let base := max Fuse.minReadBuffer abi.minReadBuffer
    pump.modifyState fun st =>
      ((), { st with minReadBuffer := base, readBufferSize := base })
    LeanIn.Task.Async.ofIO (pump.hooks.onFuseSource pump.fuse)
    pump.runOnPumpHook
    match ← pump.hooks.onStart with
    | .error detail =>
        pump.recordFailure (.startupFailed detail)
        let writer ← LeanIn.Task.Async.spawn (writerLoop pump)
        pump.finish [] writer
    | .ok () =>
        let writer ← LeanIn.Task.Async.spawn (writerLoop pump)
        pumpLoop pump [] writer

private structure EmitItem where
  invalidation : Fuse.Invalidation
  frame? : Option ByteArray
  reason? : Option LeanInFuse.Dynamic.SuppressionReason

private def unlockEmit (pump : Pump) : LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Sync.Mutex.unlock pump.emitMutex push

/-- Validate invalidations through the session, enqueue accepted complete unique-0 frames into the
bounded ordered reply queue in input order, and report emitted and suppressed counts with typed
reasons. Emissions are serialized so one list's frames stay contiguous. Admission is closed by
`finish`; each admitted emission is counted in the active-emitter group so shutdown waits for it
before stopping the writer. -/
def emitInvalidations (pump : Pump) (invalidations : List Fuse.Invalidation) :
    LeanIn.Task.Async LeanInFuse.Dynamic.EmissionSummary := do
  if invalidations.isEmpty then
    pure {}
  else
    let _ ← LeanIn.Task.Sync.Mutex.lock pump.emitMutex
    let admitted ← LeanIn.Task.Async.ofIO <| pump.state.atomically do
      let st ← get
      if st.emissionsClosed then
        pure false
      else
        pump.emitterGroup.add 1
        pure true
    if !admitted then
      unlockEmit pump
      pure
        { emitted := 0
          suppressed := invalidations.map fun invalidation =>
            { invalidation := invalidation, reason := .unavailable } }
    else
      let items ← pump.modifyState fun st =>
        let items : List EmitItem :=
          if st.abort.isSome then
            invalidations.map fun invalidation =>
              { invalidation := invalidation
                frame? := none
                reason? := some .unavailable }
          else
            invalidations.map fun invalidation =>
              match Fuse.Session.notificationFrame st.session invalidation with
              | .ok frame =>
                { invalidation := invalidation, frame? := some frame, reason? := none }
              | .error err =>
                { invalidation := invalidation
                  frame? := none
                  reason? := some (LeanInFuse.Dynamic.SuppressionReason.ofNotificationError err) }
        (items, st)
      let mut emitted := 0
      let mut suppressed : List LeanInFuse.Dynamic.Suppression := []
      for item in items do
        match item.frame? with
        | none =>
          match item.reason? with
          | some reason =>
            suppressed := suppressed ++
              [{ invalidation := item.invalidation, reason := reason }]
          | none => pure ()
        | some frame =>
          let _ ← LeanIn.Task.Sync.Semaphore.acquire pump.replyCapacity
          let enqueued ← pump.modifyState fun st =>
            if st.abort.isSome then
              (false, st)
            else
              (true, { st with replies := st.replies ++ [frame] })
          if enqueued then
            releaseCount pump.replySignal 1
            emitted := emitted + 1
          else
            releaseCount pump.replyCapacity 1
            suppressed := suppressed ++
              [{ invalidation := item.invalidation, reason := .unavailable }]
      LeanIn.Task.Async.ofIO (pump.emitterGroup.done)
      unlockEmit pump
      pure { emitted := emitted, suppressed := suppressed }

/-- View the pump as a dynamic notification sink. -/
def toSink (pump : Pump) : LeanInFuse.Dynamic.Sink :=
  { emit := fun invalidations => pump.emitInvalidations invalidations }

/-- A handler over a shared `Fuse.Mem.State`, for the in-memory reference filesystem. Each handle
runs `Fuse.Mem.handleRequest` under the state mutex. -/
def memHandler (state : Std.Mutex Fuse.Mem.State) : Handler :=
  Handler.ofIO (fun request _context => do
    state.atomically do
      let current ← get
      let (next, result) := Fuse.Mem.handleRequest current request
      set next
      pure result)

/-- Create a fresh in-memory filesystem state and its handler. -/
def newMemHandler (state : Fuse.Mem.State := Fuse.Mem.empty) :
    IO (Handler × Std.Mutex Fuse.Mem.State) := do
  let cell ← Std.Mutex.new state
  pure (memHandler cell, cell)

end Pump

end LeanInFuseDevice
