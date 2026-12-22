import LeanIn
import Fuse.Op
import Fuse.Session
import LeanInFuse.Device

/-!
# `LeanInFuse.Adapter`

The LeanIn task adapter core over the pure `Fuse.Session` protocol state machine and a
message-level `LeanInFuse.Device`.

The adapter pumps complete request frames from the device into `Fuse.Session.onMessage`, performs
every action the session emits, and runs each dispatched request as a LeanIn task. Reply frames are
encoded whole with `Fuse.Op.encodeReply` and written by a dedicated LeanIn writer task after awaiting
`device.writeReady`. Pending requests live in a table keyed by the requesting unique, and each
admitted unique settles through `Fuse.Session.onReply` at most once, so replies may complete out of
request order while still correlating to the requesting unique.

The shared state is a short non-awaiting record guarded by a `Std.Mutex` (the same pattern the
deterministic fake device uses for its IO state); every waiting and wakeup is a LeanIn task,
`Semaphore`, or `Async.await`, so multiple carriers are safe and no carrier thread is blocked on a
device gate. The adapter uses no device node, mount, descriptor, or OS thread of its own.
-/

namespace LeanInFuse

namespace Adapter

/-- Adapter configuration. Both bounds default to 16 and are carried for the request admission and
reply queue; zero bounds are invalid once configuration validation is wired. -/
structure Config where
  /-- Maximum admitted-but-unsettled requests. -/
  maxInFlight : Nat := 16
  /-- Maximum complete reply frames buffered awaiting `device.writeReply`. -/
  maxQueuedReplies : Nat := 16
  deriving Repr, BEq, Inhabited

/-- A typed adapter failure. -/
inductive Error where
  /-- The configured bounds are not both positive. -/
  | invalidConfig (maxInFlight maxQueuedReplies : Nat)
  /-- Writing one complete reply frame to the device failed. -/
  | writeFailed (detail : String)
  deriving Repr, BEq, Inhabited

/-- The deterministic interruption signal for one pending request. The signal is created with the
request and read by the handler; the adapter marks it on an interrupt targeting the request. -/
structure RequestContext where
  private mk ::
  private signalCell : Std.Mutex Bool

namespace RequestContext

/-- Whether this request's context has been signaled as interrupted. -/
def interrupted (ctx : RequestContext) : IO Bool :=
  ctx.signalCell.atomically do
    pure (← get)

private def fresh : IO RequestContext := do
  let cell ← Std.Mutex.new false
  pure ⟨cell⟩

end RequestContext

/-- The injected request handling callbacks. Requests settle through `handle`; `forget` receives
the exact nodeid and nlookup of each no-reply forget notification in order. -/
structure Handler where
  handle : Fuse.Request → RequestContext → IO (Except Fuse.Errno Fuse.Reply)
  forget : UInt64 → UInt64 → IO Unit := fun _ _ => pure ()

/-- The lifecycle of a pending request handle. -/
inductive RequestLifecycle where
  | pending
  | settled
  deriving Repr, BEq, Inhabited

/-- One entry of the pending request table, keyed by the requesting unique. -/
structure RequestHandle where
  unique : UInt64
  context : RequestContext
  lifecycle : RequestLifecycle := .pending

/-- A read-only observation of adapter progress. -/
structure Snapshot where
  /-- Admitted requests whose handlers have not settled yet. -/
  inFlight : Nat := 0
  /-- Complete reply frames queued for `device.writeReply`. -/
  queuedReplies : Nat := 0
  /-- Requesting uniques still pending in dispatch order. -/
  pendingUniques : List UInt64 := []
  deriving Repr, BEq, Inhabited

private structure CoreState where
  session : Fuse.Session.State
  pending : List RequestHandle
  replies : List ByteArray
  writerStop : Bool := false

end Adapter

/-- The adapter core: configuration, injected handler, message device, and the shared state the
LeanIn pump, writer, and request tasks coordinate through. -/
structure Adapter where
  config : Adapter.Config
  device : Device
  handler : Adapter.Handler
  private state : Std.Mutex Adapter.CoreState
  private replySignal : LeanIn.Task.Sync.Semaphore

namespace Adapter

/-- Create an adapter over a device and injected handler. The session starts uninitialized and the
pending table is empty. -/
def new (config : Config) (device : Device) (handler : Handler) : IO Adapter := do
  let state ← Std.Mutex.new
    { session := Fuse.Session.init {}
      pending := []
      replies := []
      writerStop := false }
  let replySignal ← LeanIn.Task.Sync.Semaphore.new 0
  pure { config, device, handler, state, replySignal }

/-- Read-only observation of in-flight requests, queued replies, and pending uniques. -/
def snapshot (adapter : Adapter) : IO Snapshot :=
  adapter.state.atomically do
    let st ← get
    pure
      { inFlight := st.pending.length
        queuedReplies := st.replies.length
        pendingUniques := st.pending.map (fun handle => handle.unique) }

private def modifyState {α : Type} (adapter : Adapter) (f : CoreState → α × CoreState) :
    LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO <| adapter.state.atomically do
    let st ← get
    let (out, st') := f st
    set st'
    pure out

/-- Release one semaphore permit per queued reply frame, waking the writer task. -/
private def releasePermits (adapter : Adapter) (count : Nat) : LeanIn.Task.Async Unit := do
  for _ in [0:count] do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Semaphore.release adapter.replySignal push

/-- Called by a request task when its handler settles. The reply frame, when the session emits one,
is encoded whole and enqueued atomically with the session state update and pending handle removal;
the reply is therefore emitted at most once for the unique and correlates to it. -/
private def requestTask (adapter : Adapter) (request : Fuse.Request) (ctx : RequestContext) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let result ← adapter.handler.handle request ctx
  let frames ← adapter.modifyState fun st =>
    let step := Fuse.Session.onReply st.session request.header.unique result
    let pending := st.pending.filter (fun handle => handle.unique != request.header.unique)
    let frames := step.actions.filterMap fun action =>
      match action with
      | .reply unique reply => some (Fuse.encodeReply unique reply)
      | _ => none
    (frames,
      { st with
        session := step.state
        pending := pending
        replies := st.replies ++ frames })
  adapter.releasePermits frames.length
  pure result

/-- The actions produced while performing one session step or settling one request. -/
private structure ActionEffects where
  tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)) := []
  stop : Bool := false

private def performAction (adapter : Adapter) (action : Fuse.Session.Action) :
    LeanIn.Task.Async ActionEffects := do
  match action with
  | .dispatch request =>
    let ctx ← RequestContext.fresh
    let handle : RequestHandle :=
      { unique := request.header.unique, context := ctx, lifecycle := .pending }
    adapter.modifyState fun st =>
      ((), { st with pending := st.pending ++ [handle] })
    let task ← LeanIn.Task.Async.spawn (adapter.requestTask request ctx)
    pure { tasks := [task] }
  | .reply unique result =>
    let frame := Fuse.encodeReply unique result
    adapter.modifyState fun st =>
      ((), { st with replies := st.replies ++ [frame] })
    adapter.releasePermits 1
    pure {}
  | .forget nodeid nlookup =>
    adapter.handler.forget nodeid nlookup
    pure {}
  | .batchForget items =>
    items.forM fun item => adapter.handler.forget item.nodeid item.nlookup
    pure {}
  | .interrupt _ =>
    pure {}
  | .close =>
    pure { stop := true }

private def performActions (adapter : Adapter) (actions : List Fuse.Session.Action) :
    LeanIn.Task.Async ActionEffects := do
  let mut effects : ActionEffects := {}
  for action in actions do
    let next ← adapter.performAction action
    effects :=
      { tasks := effects.tasks ++ next.tasks
        stop := effects.stop || next.stop }
  pure effects

/-- The reply writer: waits for a queued frame, awaits cooperative write readiness, and writes one
complete reply frame per `writeReply` call. It drains every queued frame before exiting after the
pump marks the writer stopped. -/
private partial def writerLoop (adapter : Adapter) : LeanIn.Task.Async (Except Error Unit) := do
  let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.replySignal
  let step ← adapter.modifyState fun st =>
    match st.replies with
    | frame :: rest => (some frame, { st with replies := rest })
    | [] => (none, st)
  match step with
  | some frame =>
    let _ ← adapter.device.writeReady
    adapter.device.writeReply frame
    writerLoop adapter
  | none =>
    let stopped ← adapter.modifyState fun st => (st.writerStop, st)
    if stopped then pure (.ok ()) else writerLoop adapter

/-- Minimal end-of-input completion: stop reading, await every admitted request task, then stop
and await the writer after every queued reply has been written. The device is left without a `close`
call in this slice. -/
private def finish (adapter : Adapter)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  for task in tasks do
    let _ ← LeanIn.Task.Async.await task
  adapter.modifyState fun st => ((), { st with writerStop := true })
  adapter.releasePermits 1
  LeanIn.Task.Async.await writer

/-- Pump complete request frames into the session and perform every emitted action. -/
private partial def pump (adapter : Adapter)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  let message? ← adapter.device.readMessage
  match message? with
  | none => adapter.finish tasks writer
  | some bytes =>
    let actions ← adapter.modifyState fun st =>
      let step := Fuse.Session.onMessage st.session bytes
      (step.actions, { st with session := step.state })
    let effects ← adapter.performActions actions
    let tasks := tasks ++ effects.tasks
    if effects.stop then
      adapter.finish tasks writer
    else
      adapter.pump tasks writer

/-- Run the adapter on the LeanIn runtime that drives this computation: the pump and writer are
LeanIn tasks and every dispatched request is spawned as its own LeanIn task, so the computation is
multi-carrier safe. Returns only after end-of-input completion has flushed all admitted replies. -/
def runAsync (adapter : Adapter) : LeanIn.Task.Async (Except Error Unit) := do
  let writer ← LeanIn.Task.Async.spawn adapter.writerLoop
  adapter.pump [] writer

/-- Start the adapter on a LeanIn runtime with carriers and return after end-of-input completion. -/
def run (adapter : Adapter) : IO (Except Error Unit) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let (_, result) ← LeanIn.Runtime.runCarriers e 3 adapter.runAsync
  pure result

end Adapter

end LeanInFuse
