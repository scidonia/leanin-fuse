import LeanIn
import Fuse.Op
import Fuse.Session
import LeanInFuse.Device
import LeanInFuse.Dynamic

/-!
# `LeanInFuse.Adapter`

The LeanIn task adapter core over the pure `Fuse.Session` protocol state machine and a
message-level `LeanInFuse.Device`.

The adapter pumps complete request frames from the device into `Fuse.Session.onMessage`, performs
every action the session emits, and runs each dispatched request as a LeanIn task. Reply frames are
encoded whole with `Fuse.Op.encodeReply` and written by a dedicated LeanIn writer task after awaiting
`device.writeReady`; entry, create, attribute, readdirplus, and statx replies are encoded with
`Fuse.Session.zeroValidityPolicy` applied to their entry and attribute validity fields. Pending
requests live in a table keyed by the requesting unique, and each
admitted unique settles through `Fuse.Session.onReply` at most once, so replies may complete out of
request order while still correlating to the requesting unique.

On input stop/EOF or a protocol `DESTROY` close, the adapter stops admitting and reading, awaits
admitted request tasks (signaling pending request contexts on `DESTROY` so handlers finish
cooperatively), flushes queued replies, clears the pending table, closes the device exactly once,
and returns a typed result. A `writeReply` failure aborts the connection the same way without
writing any remaining queued frames and returns `Error.writeFailed`, except that writing a valid
kernel notification frame that fails with libuv `ENOENT` drops just that head frame and continues
with later queued frames.

The shared state is a short non-awaiting record guarded by a `Std.Mutex` (the same pattern the
deterministic fake device uses for its IO state); every waiting and wakeup is a LeanIn task,
`Semaphore`, or `Async.await`, so multiple carriers are safe and no carrier thread is blocked on a
device gate. The adapter uses no device node, mount, descriptor, or OS thread of its own.
-/

namespace LeanInFuse

namespace Adapter

/-- Adapter configuration. Both bounds default to 16; an invalid configuration (either bound zero)
is refused with a typed `Error.invalidConfig` before any device contact. `sessionConfig` is the
pure `Fuse.Session.Config` handed to `Fuse.Session.init`; its defaults negotiate no optional init
flags. -/
structure Config where
  /-- Maximum admitted-but-unsettled requests. Must be positive. -/
  maxInFlight : Nat := 16
  /-- Maximum complete reply frames buffered awaiting `device.writeReply`. Must be positive. -/
  maxQueuedReplies : Nat := 16
  /-- The session negotiation and limit configuration. -/
  sessionConfig : Fuse.Session.Config := {}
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

/-- Mark this request's context as interrupted. Called by the adapter when a matched interrupt
targets this pending request. -/
private def signal (ctx : RequestContext) : IO Unit :=
  ctx.signalCell.atomically do
    set true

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
  closed : Bool := false
  emissionsClosed : Bool := false
  abort : Option Error := none

end Adapter

/-- The adapter core: configuration, injected handler, message device, and the shared state the
LeanIn pump, writer, and request tasks coordinate through. -/
structure Adapter where
  config : Adapter.Config
  device : Device
  handler : Adapter.Handler
  private state : Std.Mutex Adapter.CoreState
  private replySignal : LeanIn.Task.Sync.Semaphore
  private replyCapacity : LeanIn.Task.Sync.Semaphore
  private inFlightCapacity : LeanIn.Task.Sync.Semaphore
  private emitMutex : LeanIn.Task.Sync.Mutex
  private emitterGroup : LeanIn.Task.Sync.WaitGroup

namespace Adapter

/-- Create an adapter over a device and injected handler. The session starts uninitialized with
`config.sessionConfig` and the pending table is empty. -/
def new (config : Config) (device : Device) (handler : Handler) : IO Adapter := do
  let state ← Std.Mutex.new
    { session := Fuse.Session.init config.sessionConfig
      pending := []
      replies := []
      writerStop := false
      closed := false
      emissionsClosed := false
      abort := none }
  let replySignal ← LeanIn.Task.Sync.Semaphore.new 0
  let replyCapacity ← LeanIn.Task.Sync.Semaphore.new config.maxQueuedReplies
  let inFlightCapacity ← LeanIn.Task.Sync.Semaphore.new config.maxInFlight
  let emitMutex ← LeanIn.Task.Sync.Mutex.new
  let emitterGroup ← LeanIn.Task.Sync.WaitGroup.new
  pure
    { config, device, handler, state, replySignal, replyCapacity, inFlightCapacity,
      emitMutex, emitterGroup }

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

/-- Release one semaphore permit per queued reply frame, waking the writer task. -/
private def releasePermits (adapter : Adapter) (count : Nat) : LeanIn.Task.Async Unit := do
  for _ in [0:count] do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Semaphore.release adapter.replySignal push

/-- Return one permit to a capacity semaphore, waking any parked producer or pump. -/
private def releaseCapacity (sem : LeanIn.Task.Sync.Semaphore) : LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Sync.Semaphore.release sem push

/-- Read the recorded connection failure, if any. -/
private def abortError (adapter : Adapter) : LeanIn.Task.Async (Option Error) :=
  adapter.modifyState fun st => (st.abort, st)

/-- Signal every pending request handle so its handler can finish cooperatively. -/
private def signalPending (adapter : Adapter) : LeanIn.Task.Async Unit := do
  let contexts ← adapter.modifyState fun st =>
    (st.pending.map (fun handle => handle.context), st)
  for ctx in contexts do
    RequestContext.signal ctx

/-- Abort the connection after a reply write failure: record the failure, clear the remaining queued
frames (they are never written), release the capacity they held, and signal every pending handle so
its request task can finish cooperatively. -/
private def abortOnWriteFailure (adapter : Adapter) (detail : String) :
    LeanIn.Task.Async Error := do
  let (contexts, dropped) ← adapter.modifyState fun st =>
    let contexts := st.pending.map (fun handle => handle.context)
    let dropped := st.replies.length
    let abort :=
      match st.abort with
      | some existing => some existing
      | none => some (.writeFailed detail)
    ((contexts, dropped), { st with abort := abort, replies := [] })
  for _ in [0:dropped] do
    releaseCapacity adapter.replyCapacity
  for ctx in contexts do
    RequestContext.signal ctx
  let recorded ← adapter.abortError
  match recorded with
  | some err => pure err
  | none => pure (.writeFailed detail)

/-- Called by a request task when its handler settles. The reply frame, when the session emits one,
is encoded whole and enqueued atomically with the session state update and pending handle removal;
the reply is therefore emitted at most once for the unique and correlates to it. -/
private def requestTask (adapter : Adapter) (request : Fuse.Request) (ctx : RequestContext) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) := do
  let result ← adapter.handler.handle request ctx
  let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.replyCapacity
  let frames ← adapter.modifyState fun st =>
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
  adapter.releasePermits frames.length
  if frames.isEmpty then
    releaseCapacity adapter.replyCapacity
  releaseCapacity adapter.inFlightCapacity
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
    let frame := encodeReplyFrame unique result
    let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.replyCapacity
    let enqueued ← adapter.modifyState fun st =>
      if st.abort.isSome then
        (false, st)
      else
        (true, { st with replies := st.replies ++ [frame] })
    if enqueued then
      adapter.releasePermits 1
    else
      releaseCapacity adapter.replyCapacity
    pure {}
  | .forget nodeid nlookup =>
    adapter.handler.forget nodeid nlookup
    pure {}
  | .batchForget items =>
    items.forM fun item => adapter.handler.forget item.nodeid item.nlookup
    pure {}
  | .interrupt target =>
    let handle? ← adapter.modifyState fun st =>
      (st.pending.find? (fun handle => handle.unique == target), st)
    match handle? with
    | some handle => LeanIn.Task.Async.ofIO (RequestContext.signal handle.context)
    | none => pure ()
    pure {}
  | .close =>
    adapter.signalPending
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

/-- Parse the terminal libuv status report present in an OS-failure `IO.Error.userError` message:
a terminal `<NAME> (<negative status>)` such as `ENOENT (-2)`, optionally preceded by a prefix
ending in a space, converted to the positive errno. Returns `none` for any message without that
exact terminal shape. -/
private def parseLibuvErrno (message : String) : Option Int32 :=
  let chars := message.toList.reverse
  let rec dropSpaces : List Char → List Char
    | c :: cs => if c == ' ' then dropSpaces cs else c :: cs
    | [] => []
  let rec takeDigits (cs : List Char) (acc : Nat) : Nat × List Char :=
    match cs with
    | c :: cs' =>
        if c >= '0' && c <= '9' then
          takeDigits cs' (acc * 10 + (c.toNat - '0'.toNat))
        else (acc, cs)
    | [] => (acc, [])
  let rec takeName (cs : List Char) (acc : List Char) : List Char × List Char :=
    match cs with
    | c :: cs' =>
        if (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' then
          takeName cs' (c :: acc)
        else (acc, cs)
    | [] => (acc, [])
  match chars with
  | ')' :: rest =>
    let rest := dropSpaces rest
    let (status, rest) := takeDigits rest 0
    match rest with
    | '-' :: rest =>
      let rest := dropSpaces rest
      match rest with
      | '(' :: rest =>
        match rest with
        | ' ' :: rest =>
          let rest := dropSpaces rest
          let (name, rest) := takeName rest []
          let atBoundary :=
            rest.isEmpty || (match rest with | ' ' :: _ => true | _ => false)
          match name with
          | 'E' :: _ =>
            if atBoundary && status > 0 && status <= 2147483647 then
              some (Int32.ofNat status)
            else none
          | _ => none
        | _ => none
      | _ => none
    | _ => none
  | _ => none

/-- Whether `error` is a libuv `ENOENT` classified from the terminal status report of a
`userError` message, never from arbitrary message text. -/
private def isEnoentError (error : IO.Error) : Bool :=
  match error with
  | .userError message => parseLibuvErrno message == some 2
  | _ => false

/-- Whether `frame` is a complete, valid, known kernel notification frame accepted by
`Fuse.decodeNotification`. Malformed and non-notification frames remain fatal on write failure. -/
private def isNotificationFrame (frame : ByteArray) : Bool :=
  match Fuse.decodeNotification frame with
  | .ok _ => true
  | .error _ => false

/-- The reply writer: waits for a queued frame, awaits cooperative write readiness, and writes one
complete reply frame per `writeReply` call. The head frame stays queued (and its reserved capacity
stays held) until the whole frame has been written, then it is removed and the capacity permit is
returned. A `writeReply` exception for a valid notification frame classified as libuv `ENOENT`
suppresses just that head frame and continues with later queued frames; any other exception
aborts the connection with the existing error detail. It drains every queued frame before exiting
after the pump marks the writer stopped. -/
private partial def writerLoop (adapter : Adapter) : LeanIn.Task.Async (Except Error Unit) := do
  let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.replySignal
  let step ← adapter.modifyState fun st =>
    match st.replies with
    | frame :: _ => (some frame, st)
    | [] => (none, st)
  match step with
  | some frame =>
    let _ ← adapter.device.writeReady
    let caught? ← LeanIn.Task.Async.ofIO
      (try
        adapter.device.writeReply frame
        pure (none : Option IO.Error)
      catch e =>
        pure (some e))
    match caught? with
    | none =>
      adapter.modifyState fun st =>
        let replies :=
          match st.replies with
          | _ :: rest => rest
          | [] => []
        ((), { st with replies := replies })
      releaseCapacity adapter.replyCapacity
      writerLoop adapter
    | some error =>
      if isNotificationFrame frame && isEnoentError error then
        adapter.modifyState fun st =>
          let replies :=
            match st.replies with
            | _ :: rest => rest
            | [] => []
          ((), { st with replies := replies })
        releaseCapacity adapter.replyCapacity
        writerLoop adapter
      else
        let err ← adapter.abortOnWriteFailure (toString error)
        pure (.error err)
  | none =>
    let stopped ← adapter.modifyState fun st => (st.writerStop, st)
    if stopped then pure (.ok ()) else writerLoop adapter

/-- Close the device at most once for this adapter run. -/
private def closeDeviceOnce (adapter : Adapter) : LeanIn.Task.Async Unit := do
  let shouldClose ← adapter.modifyState fun st =>
    if st.closed then
      (false, st)
    else
      (true, { st with closed := true })
  if shouldClose then
    adapter.device.close

/-- Shutdown completion: await every admitted request task (signaling pending handles first when the
run was aborted), stop and await the writer so every queued reply is flushed (none are written after
an abort), clear the pending table, close the device exactly once, and return the typed result. -/
private def finish (adapter : Adapter)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  adapter.modifyState fun st => ((), { st with emissionsClosed := true })
  let abortBefore ← adapter.abortError
  match abortBefore with
  | some _ => adapter.signalPending
  | none => pure ()
  for task in tasks do
    let _ ← LeanIn.Task.Async.await task
  let _ ← adapter.emitterGroup.wait
  adapter.modifyState fun st => ((), { st with pending := [], writerStop := true })
  adapter.releasePermits 1
  let writerResult ← LeanIn.Task.Async.await writer
  adapter.modifyState fun st => ((), { st with replies := [], pending := [] })
  adapter.closeDeviceOnce
  let abort? ← adapter.abortError
  match abort? with
  | some err => pure (.error err)
  | none =>
    match writerResult with
    | .ok () => pure (.ok ())
    | .error err => pure (.error err)

/-- Pump complete request frames into the session and perform every emitted action. -/
private partial def pump (adapter : Adapter)
    (tasks : List (LeanIn.Task.Task (Except Fuse.Errno Fuse.Reply)))
    (writer : LeanIn.Task.Task (Except Error Unit)) :
    LeanIn.Task.Async (Except Error Unit) := do
  -- Admission back-pressure: do not call `readMessage` while the admitted count is at the cap.
  -- A dispatched request keeps this permit until its reply frame is enqueued and it settles.
  let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.inFlightCapacity
  match ← adapter.abortError with
  | some _ =>
    releaseCapacity adapter.inFlightCapacity
    adapter.finish tasks writer
  | none =>
    let message? ← adapter.device.readMessage
    match ← adapter.abortError with
    | some _ =>
      releaseCapacity adapter.inFlightCapacity
      adapter.finish tasks writer
    | none =>
      match message? with
      | none =>
        releaseCapacity adapter.inFlightCapacity
        adapter.finish tasks writer
      | some bytes =>
        let actions ← adapter.modifyState fun st =>
          let step := Fuse.Session.onMessage st.session bytes
          (step.actions, { st with session := step.state })
        let dispatched := actions.any fun action =>
          match action with
          | .dispatch _ => true
          | _ => false
        let effects ← adapter.performActions actions
        unless dispatched do
          releaseCapacity adapter.inFlightCapacity
        let tasks := tasks ++ effects.tasks
        let abortedNow ← adapter.abortError
        if effects.stop || abortedNow.isSome then
          adapter.finish tasks writer
        else
          adapter.pump tasks writer

private structure EmitItem where
  invalidation : Fuse.Invalidation
  frame? : Option ByteArray
  reason? : Option Dynamic.SuppressionReason

private def unlockEmit (adapter : Adapter) : LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  LeanIn.Task.Sync.Mutex.unlock adapter.emitMutex push

/-- Validate invalidations through the session, enqueue accepted complete unique-0 frames into the
bounded ordered reply queue in input order, and report emitted and suppressed counts with typed
reasons. Emissions are serialized so one list's frames stay contiguous. Admission is closed by
`finish`; each admitted emission is counted in the active-emitter group so shutdown waits for it
before stopping the writer. -/
def emitInvalidations (adapter : Adapter) (invalidations : List Fuse.Invalidation) :
    LeanIn.Task.Async Dynamic.EmissionSummary := do
  if invalidations.isEmpty then
    pure {}
  else
    let _ ← LeanIn.Task.Sync.Mutex.lock adapter.emitMutex
    let admitted ← LeanIn.Task.Async.ofIO <| adapter.state.atomically do
      let st ← get
      if st.emissionsClosed then
        pure false
      else
        adapter.emitterGroup.add 1
        pure true
    if !admitted then
      unlockEmit adapter
      pure
        { emitted := 0
          suppressed := invalidations.map fun invalidation =>
            { invalidation := invalidation, reason := .unavailable } }
    else
      let items ← adapter.modifyState fun st =>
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
                  reason? := some (Dynamic.SuppressionReason.ofNotificationError err) }
        (items, st)
      let mut emitted := 0
      let mut suppressed : List Dynamic.Suppression := []
      for item in items do
        match item.frame? with
        | none =>
          match item.reason? with
          | some reason =>
            suppressed := suppressed ++
              [{ invalidation := item.invalidation, reason := reason }]
          | none => pure ()
        | some frame =>
          let _ ← LeanIn.Task.Sync.Semaphore.acquire adapter.replyCapacity
          let enqueued ← adapter.modifyState fun st =>
            if st.abort.isSome then
              (false, st)
            else
              (true, { st with replies := st.replies ++ [frame] })
          if enqueued then
            adapter.releasePermits 1
            emitted := emitted + 1
          else
            releaseCapacity adapter.replyCapacity
            suppressed := suppressed ++
              [{ invalidation := item.invalidation, reason := .unavailable }]
      LeanIn.Task.Async.ofIO (adapter.emitterGroup.done)
      unlockEmit adapter
      pure { emitted := emitted, suppressed := suppressed }

/-- View the adapter as a dynamic notification sink. -/
def toSink (adapter : Adapter) : Dynamic.Sink :=
  { emit := fun invalidations => adapter.emitInvalidations invalidations }

/-- Run the adapter on the LeanIn runtime that drives this computation: the pump and writer are
LeanIn tasks and every dispatched request is spawned as its own LeanIn task, so the computation is
multi-carrier safe. Returns only after end-of-input completion has flushed all admitted replies. -/
def runAsync (adapter : Adapter) : LeanIn.Task.Async (Except Error Unit) := do
  if adapter.config.maxInFlight == 0 || adapter.config.maxQueuedReplies == 0 then
    pure (.error (.invalidConfig adapter.config.maxInFlight adapter.config.maxQueuedReplies))
  else
    let writer ← LeanIn.Task.Async.spawn adapter.writerLoop
    adapter.pump [] writer

/-- Start the adapter on a LeanIn runtime with carriers and return after end-of-input completion. -/
def run (adapter : Adapter) : IO (Except Error Unit) := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let (_, result) ← LeanIn.Runtime.runCarriers e 3 adapter.runAsync
  pure result

end Adapter

end LeanInFuse
