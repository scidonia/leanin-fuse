import LeanIn
import LeanInFuseDevice.Source

/-!
# `LeanInFuseDevice.ScriptedSource`

A deterministic in-memory `Source` for checks: readiness is a level the test sets, reads are
supplied in order or park on a LeanIn `Join` cell, writes are captured in call order with optional
scripted accepted counts or failures, and close/withdrawal/resume counters are exposed in a
snapshot.

Nothing here observes a clock, sleeps, waits on a timeout, opens a descriptor, or creates a
thread. The state is a short record under a `Std.Mutex`; every rendezvous is a LeanIn `Join` cell
resolved with an explicit push route. The source's withdrawable readiness wait enforces the same
first-wins rule `IoSource` does: a completion that already won delivers once, and a withdrawal that
wins never invokes `resume` afterwards.
-/

namespace LeanInFuseDevice

/-- The per-waiter first-wins status shared by completion and withdrawal. -/
private inductive WaiterStatus where
  | active
  | resumed
  | withdrawn

private structure ScriptedWaiter where
  id : Nat
  readable : Bool
  writable : Bool
  resume : Except SourceFailure Ready → IO Unit
  status : Std.Mutex WaiterStatus

private structure PendingRead where
  id : Nat
  size : Nat
  gate : LeanIn.Task.Join (Except SourceFailure (Option ByteArray))
  push : LeanIn.Task.Item → BaseIO Unit

private structure Watcher where
  threshold : Nat
  gate : LeanIn.Task.Join Unit
  push : LeanIn.Task.Item → BaseIO Unit

private inductive WaitDecision where
  | immediate (result : Except SourceFailure Ready)
  | registered (waiter : ScriptedWaiter)

private inductive ReadDecision where
  | immediate (result : Except SourceFailure (Option ByteArray))
  | pending

private structure ScriptedState where
  closed : Bool := false
  closeCalls : Nat := 0
  rawFd : Option Nat := some 1
  ready : Ready := {}
  waiters : List ScriptedWaiter := []
  nextWaiterId : Nat := 1
  waitCalls : Nat := 0
  resumedWaitCount : Nat := 0
  failedWaitCount : Nat := 0
  withdrawnWaitCount : Nat := 0
  waitWatchers : List Watcher := []
  readCalls : List Nat := []
  readOutcomes : List (Except SourceFailure (Option ByteArray)) := []
  pendingReads : List PendingRead := []
  nextReadId : Nat := 1
  readWatchers : List Watcher := []
  writes : List ByteArray := []
  writeOutcomes : List (Except SourceFailure Nat) := []

/-- A deterministic in-memory source with an injectable descriptor and scripted outcomes. -/
structure ScriptedSource where
  private state : Std.Mutex ScriptedState

/-- A read-only observation of a `ScriptedSource` at one instant. -/
structure ScriptedSnapshot where
  /-- Whether the source has been closed. -/
  closed : Bool := false
  /-- Number of `close` calls (a run that closes once reports 1). -/
  closeCalls : Nat := 0
  /-- The live descriptor while open, `none` after close. -/
  rawFd : Option Nat := none
  /-- The current readiness level. -/
  ready : Ready := {}
  /-- Number of `waitReadyWithdrawable` calls. -/
  waitCalls : Nat := 0
  /-- Waits currently registered and not yet completed or withdrawn. -/
  activeWaits : Nat := 0
  /-- Readiness waits that received a ready completion. -/
  resumedWaits : Nat := 0
  /-- Readiness waits that received a failure completion (including close). -/
  failedWaits : Nat := 0
  /-- Readiness waits whose withdrawal action won. -/
  withdrawnWaits : Nat := 0
  /-- Read sizes in call order. -/
  readCalls : List Nat := []
  /-- Reads parked awaiting a supplied result. -/
  pendingReads : Nat := 0
  /-- Supplies queued for the next read. -/
  queuedReadOutcomes : Nat := 0
  /-- Write attempts captured in call order. -/
  writes : List ByteArray := []
  /-- Scripted write outcomes still queued. -/
  queuedWriteOutcomes : Nat := 0
  deriving BEq, Inhabited

namespace ScriptedSource

private def readyMatches (ready : Ready) (readable writable : Bool) : Bool :=
  (readable && (ready.readable || ready.disconnect)) || (writable && ready.writable)

private def waiterClaim (waiter : ScriptedWaiter) (status : WaiterStatus) : IO Bool :=
  waiter.status.atomically do
    let current ← get
    match current with
    | .active =>
      set status
      pure true
    | _ => pure false

private def splitSatisfied (count : Nat) : List Watcher → List Watcher × List Watcher
  | [] => ([], [])
  | watcher :: rest =>
    let (satisfied, pending) := splitSatisfied count rest
    if watcher.threshold <= count then
      (watcher :: satisfied, pending)
    else
      (satisfied, watcher :: pending)

/-- Create a scripted source whose live descriptor reports `rawFd`. -/
def new (rawFd : Option Nat := some 1) : IO ScriptedSource := do
  let state ← Std.Mutex.new ({ rawFd := rawFd } : ScriptedState)
  pure { state := state }

private def takeSatisfiedWaitWatchers (s : ScriptedSource) : IO (List Watcher) :=
  s.state.atomically do
    let st ← get
    let (satisfied, pending) := splitSatisfied st.waiters.length st.waitWatchers
    if satisfied.isEmpty then
      pure []
    else
      set { st with waitWatchers := pending }
      pure satisfied

/-- Set the source readiness level. Every matching active wait completes once with this snapshot;
non-matching waits stay registered. The level remains observable to later waits until changed. -/
def setReady (s : ScriptedSource) (ready : Ready) : IO Unit := do
  let waiters ← s.state.atomically do
    let st ← get
    if st.closed then
      pure []
    else
      set { st with ready := ready }
      pure st.waiters
  for waiter in waiters do
    if readyMatches ready waiter.readable waiter.writable then
      if ← waiterClaim waiter .resumed then
        s.state.atomically do
          let st ← get
          set
            { st with
              waiters := st.waiters.filter (fun w => w.id != waiter.id)
              resumedWaitCount := st.resumedWaitCount + 1 }
        waiter.resume (.ok ready)

/-- Convenience: mark the source readable. -/
def signalReadable (s : ScriptedSource) : IO Unit := setReady s { readable := true }

/-- Convenience: clear the readiness level. -/
def clearReady (s : ScriptedSource) : IO Unit := setReady s {}

private def waitReadyWithdrawable (s : ScriptedSource) (readable writable : Bool)
    (resume : Except SourceFailure Ready → IO Unit) : IO (IO Unit) := do
  let status ← Std.Mutex.new WaiterStatus.active
  let decision : WaitDecision ← s.state.atomically do
    let st ← get
    let st := { st with waitCalls := st.waitCalls + 1 }
    if st.closed then
      set { st with failedWaitCount := st.failedWaitCount + 1 }
      pure (WaitDecision.immediate (.error SourceFailure.closed))
    else if readyMatches st.ready readable writable then
      let ready := st.ready
      set { st with resumedWaitCount := st.resumedWaitCount + 1 }
      pure (WaitDecision.immediate (.ok ready))
    else
      let id := st.nextWaiterId
      let waiter : ScriptedWaiter :=
        { id := id, readable := readable, writable := writable, resume := resume,
          status := status }
      set { st with waiters := st.waiters ++ [waiter], nextWaiterId := id + 1 }
      pure (WaitDecision.registered waiter)
  match decision with
  | .immediate result =>
      resume result
      pure (pure ())
  | .registered waiter =>
      let satisfied ← takeSatisfiedWaitWatchers s
      for watcher in satisfied do
        let _ ← LeanIn.Task.Join.resolveFirst? watcher.gate watcher.push ()
        pure ()
      pure do
        if ← waiterClaim waiter .withdrawn then
          s.state.atomically do
            let st ← get
            set
              { st with
                waiters := st.waiters.filter (fun w => w.id != waiter.id)
                withdrawnWaitCount := st.withdrawnWaitCount + 1 }

private def readSource (s : ScriptedSource) (size : Nat) :
    LeanIn.Task.Async (Except SourceFailure (Option ByteArray)) := do
  let push ← LeanIn.Task.Async.resumeShared
  let gate ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.new : IO (LeanIn.Task.Join (Except SourceFailure (Option ByteArray))))
  let decision : ReadDecision ← LeanIn.Task.Async.ofIO
    (s.state.atomically do
      let st ← get
      let st := { st with readCalls := st.readCalls ++ [size] }
      if st.closed then
        set st
        pure (ReadDecision.immediate (.error SourceFailure.closed))
      else
        match st.readOutcomes with
        | result :: rest =>
            set { st with readOutcomes := rest }
            pure (ReadDecision.immediate result)
        | [] =>
            let id := st.nextReadId
            let pending : PendingRead := { id := id, size := size, gate := gate, push := push }
            set { st with pendingReads := st.pendingReads ++ [pending], nextReadId := id + 1 }
            pure ReadDecision.pending)
  match decision with
  | .immediate result => pure result
  | .pending =>
      let watchers ← LeanIn.Task.Async.ofIO
        (s.state.atomically do
          let st ← get
          if st.pendingReads.isEmpty then
            pure []
          else
            set { st with readWatchers := [] }
            pure st.readWatchers)
      for watcher in watchers do
        let _ ← LeanIn.Task.Async.ofIO
          (LeanIn.Task.Join.resolveFirst? watcher.gate watcher.push ())
        pure ()
      Source.awaitJoin gate

private def writeSource (s : ScriptedSource) (bytes : ByteArray) :
    LeanIn.Task.Async (Except SourceFailure Nat) := do
  let outcome ← LeanIn.Task.Async.ofIO
    (s.state.atomically do
      let st ← get
      let st := { st with writes := st.writes ++ [bytes] }
      if st.closed then
        set st
        pure (.error SourceFailure.closed)
      else
        match st.writeOutcomes with
        | result :: rest =>
            set { st with writeOutcomes := rest }
            pure result
        | [] =>
            set st
            pure (.ok bytes.size))
  pure outcome

private def closeSource (s : ScriptedSource) :
    LeanIn.Task.Async (Except SourceFailure Unit) := do
  let (waiters, reads) ← LeanIn.Task.Async.ofIO
    (s.state.atomically do
      let st ← get
      let st := { st with closeCalls := st.closeCalls + 1 }
      if st.closed then
        set st
        pure ([], [])
      else
        let waiters := st.waiters
        let reads := st.pendingReads
        set { st with closed := true, rawFd := none, waiters := [], pendingReads := [] }
        pure (waiters, reads))
  for waiter in waiters do
    if ← LeanIn.Task.Async.ofIO (waiterClaim waiter .resumed) then
      LeanIn.Task.Async.ofIO do
        s.state.atomically do
          let st ← get
          set { st with failedWaitCount := st.failedWaitCount + 1 }
        waiter.resume (.error SourceFailure.closed)
  for pending in reads do
    let _ ← LeanIn.Task.Async.ofIO
      (LeanIn.Task.Join.resolveFirst? pending.gate pending.push (.error SourceFailure.closed))
    pure ()
  pure (.ok ())

private def isClosed (s : ScriptedSource) : IO Bool :=
  s.state.atomically do
    let st ← get
    pure st.closed

private def rawFd? (s : ScriptedSource) : IO (Option Nat) :=
  s.state.atomically do
    let st ← get
    pure st.rawFd

/-- View the scripted source through the generic `Source` boundary. -/
def source (s : ScriptedSource) : Source :=
  { waitReadyWithdrawable := waitReadyWithdrawable s
    read := readSource s
    write := writeSource s
    close := closeSource s
    isClosed := isClosed s
    rawFd? := rawFd? s }

/-- Supply the next read result: delivered to a parked read when one exists, otherwise queued for
the next read. Returns `true` when delivered to a parked read. -/
def provideRead (s : ScriptedSource)
    (result : Except SourceFailure (Option ByteArray)) : IO Bool := do
  let pending? ← s.state.atomically do
    let st ← get
    match st.pendingReads with
    | pending :: rest =>
        set { st with pendingReads := rest }
        pure (some pending)
    | [] =>
        set { st with readOutcomes := st.readOutcomes ++ [result] }
        pure none
  match pending? with
  | some pending => LeanIn.Task.Join.resolveFirst? pending.gate pending.push result
  | none => pure false

/-- Supply one read result as data bytes. -/
def pushRead (s : ScriptedSource) (bytes : ByteArray) : IO Bool :=
  provideRead s (.ok (some bytes))

/-- Supply end-of-stream as the next read result. -/
def pushEof (s : ScriptedSource) : IO Bool :=
  provideRead s (.ok none)

/-- Supply a read failure as the next read result. -/
def pushReadFailure (s : ScriptedSource) (failure : SourceFailure) : IO Bool :=
  provideRead s (.error failure)

/-- Script the next write result (`ok accepted` or a failure). With no scripted outcome a write
accepts its whole frame. -/
def pushWriteOutcome (s : ScriptedSource) (outcome : Except SourceFailure Nat) : IO Unit :=
  s.state.atomically do
    let st ← get
    set { st with writeOutcomes := st.writeOutcomes ++ [outcome] }

/-- Script the next write to accept only `accepted` bytes (a short write when below the frame
length). -/
def pushShortWrite (s : ScriptedSource) (accepted : Nat) : IO Unit :=
  pushWriteOutcome s (.ok accepted)

/-- Script the next write to fail with a source failure. -/
def pushWriteFailure (s : ScriptedSource) (failure : SourceFailure) : IO Unit :=
  pushWriteOutcome s (.error failure)

/-- Wait until at least one read is parked awaiting a supplied result. -/
def awaitReadPending (s : ScriptedSource) : LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.resumeShared
  let gate ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let already ← LeanIn.Task.Async.ofIO
    (s.state.atomically do
      let st ← get
      if !st.pendingReads.isEmpty then
        pure true
      else
        let watcher : Watcher := { threshold := 0, gate := gate, push := push }
        set { st with readWatchers := st.readWatchers ++ [watcher] }
        pure false)
  if already then
    pure ()
  else
    Source.awaitJoin gate

/-- Wait until at least `threshold` readiness waits are currently registered. -/
def awaitWaitersAtLeast (s : ScriptedSource) (threshold : Nat) : LeanIn.Task.Async Unit := do
  if threshold == 0 then
    pure ()
  else
    let push ← LeanIn.Task.Async.resumeShared
    let gate ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let already ← LeanIn.Task.Async.ofIO
      (s.state.atomically do
        let st ← get
        if st.waiters.length >= threshold then
          pure true
        else
          let watcher : Watcher := { threshold := threshold, gate := gate, push := push }
          set { st with waitWatchers := st.waitWatchers ++ [watcher] }
          pure false)
    if already then
      pure ()
    else
      Source.awaitJoin gate

/-- Read-only observation of the scripted source. -/
def snapshot (s : ScriptedSource) : IO ScriptedSnapshot :=
  s.state.atomically do
    let st ← get
    pure
      { closed := st.closed
        closeCalls := st.closeCalls
        rawFd := st.rawFd
        ready := st.ready
        waitCalls := st.waitCalls
        activeWaits := st.waiters.length
        resumedWaits := st.resumedWaitCount
        failedWaits := st.failedWaitCount
        withdrawnWaits := st.withdrawnWaitCount
        readCalls := st.readCalls
        pendingReads := st.pendingReads.length
        queuedReadOutcomes := st.readOutcomes.length
        writes := st.writes
        queuedWriteOutcomes := st.writeOutcomes.length }

end ScriptedSource

end LeanInFuseDevice
