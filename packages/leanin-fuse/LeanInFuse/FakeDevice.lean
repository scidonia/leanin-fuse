import LeanIn.Task.Basic
import LeanInFuse.Device

/-!
# `LeanInFuse.FakeDevice`

A deterministic in-memory implementation of the message-level `Device` boundary for checks.

The fake device scripts request frames in an input queue and captures reply frames in write order,
counting reads, writes, and closes. It never observes elapsed time, waits on a timer, opens a file or
descriptor, accesses the network, or creates an OS thread. Its short IO critical sections mutate a
state record under a `Std.Mutex`; the write gate parks the awaiting computation on a LeanIn `Join`
cell resolved by `openWriteGate`, so back-pressure never blocks a carrier thread. Callers coordinate
through explicit gate operations, and no scheduling order is assumed.
-/

namespace LeanInFuse

/-- An observation of the fake device state at one instant. -/
structure FakeSnapshot where
  /-- Complete reply frames captured in write order. -/
  replies : List ByteArray := []
  /-- Number of `readMessage` calls, including calls that returned `none`. -/
  reads : Nat := 0
  /-- Number of accepted `writeReply` frames. -/
  writes : Nat := 0
  /-- Number of `close` calls. -/
  closes : Nat := 0
  /-- Number of scripted request frames still unread. -/
  inputRemaining : Nat := 0
  /-- Whether the input has reached an explicit stop or observed EOF. -/
  inputStopped : Bool := false
  /-- Whether `close` has been called. -/
  closed : Bool := false
  /-- Whether the cooperative write gate is open. -/
  writeGateOpen : Bool := true
  /-- Number of computations currently parked in `writeReady`. -/
  blockedWriters : Nat := 0
  deriving BEq, Inhabited

/-- The mutable in-memory state of a fake device, guarded by its `Std.Mutex`. -/
private structure FakeState where
  input : List ByteArray
  replies : Array ByteArray
  reads : Nat
  writes : Nat
  closes : Nat
  inputStopped : Bool
  closed : Bool
  writeGateOpen : Bool
  gateWaiters : List (LeanIn.Task.Join Unit)
  parkedWatchers : List (LeanIn.Task.Join Unit)

/-- A deterministic in-memory message device. -/
structure FakeDevice where
  private state : Std.Mutex FakeState

namespace FakeDevice

/-- Create a fake device with the supplied scripted request frames. `inputStopped` starts the device
at EOF/stop; `writeGateOpen` sets the initial cooperative write-gate state. -/
def new (messages : List ByteArray := [])
    (inputStopped : Bool := false)
    (writeGateOpen : Bool := true) : IO FakeDevice := do
  let state ← Std.Mutex.new
    { input := messages
      replies := (#[] : Array ByteArray)
      reads := 0
      writes := 0
      closes := 0
      inputStopped := inputStopped
      closed := false
      writeGateOpen := writeGateOpen
      gateWaiters := []
      parkedWatchers := [] }
  pure { state := state }

/-- Append one scripted request frame to the end of the input queue. Refused loudly once the input is
stopped or the device is closed. -/
def enqueue (d : FakeDevice) (frame : ByteArray) : IO Unit := do
  let accepted ← d.state.atomically do
    let st ← get
    if st.closed || st.inputStopped then
      pure false
    else
      set { st with input := st.input ++ [frame] }
      pure true
  if !accepted then
    throw (IO.userError "FakeDevice.enqueue: the input is stopped or the device is closed")

/-- Mark the input stopped/EOF. Subsequent `readMessage` calls return `none`; remaining scripted frames
stay unread for observation. -/
def stopInput (d : FakeDevice) : IO Unit :=
  d.state.atomically do
    let st ← get
    set { st with inputStopped := true }

/-- Read one complete scripted request frame in order, or `none` at explicit stop/EOF or after the
scripted input is exhausted. -/
def readMessage (d : FakeDevice) : IO (Option ByteArray) :=
  d.state.atomically do
    let st ← get
    let st := { st with reads := st.reads + 1 }
    if st.closed || st.inputStopped then
      set st
      pure none
    else
      match st.input with
      | [] =>
        set { st with inputStopped := true }
        pure none
      | frame :: rest =>
        set { st with input := rest }
        pure (some frame)

/-- Write-readiness gate: returns immediately while the gate is open; while closed, parks the
awaiting LeanIn computation on a `Join` cell that `openWriteGate` resolves. A closed device returns
immediately because no writer should remain after close. -/
def writeReady (d : FakeDevice) : LeanIn.Task.Async Unit := do
  let cell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let (parked, watchers) ← LeanIn.Task.Async.ofIO (d.state.atomically do
    let st ← get
    if st.closed || st.writeGateOpen then
      pure (false, ([] : List (LeanIn.Task.Join Unit)))
    else
      set { st with gateWaiters := cell :: st.gateWaiters, parkedWatchers := [] }
      pure (true, st.parkedWatchers))
  unless watchers.isEmpty do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (watchers.forM fun w => LeanIn.Task.Join.resolve w push ())
  if parked then
    let token ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
    let waiter : LeanIn.Task.Task Unit := { cell := cell, token := token }
    LeanIn.Task.Async.await waiter
  else
    pure ()

/-- Wait until at least one computation is parked in `writeReady` on a closed gate. Returns
immediately when a writer is already parked; otherwise parks until a writer registers its wait. -/
def awaitWriteParked (d : FakeDevice) : LeanIn.Task.Async Unit := do
  let cell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let parked ← LeanIn.Task.Async.ofIO (d.state.atomically do
    let st ← get
    if st.closed || st.writeGateOpen || !st.gateWaiters.isEmpty then
      pure false
    else
      set { st with parkedWatchers := cell :: st.parkedWatchers }
      pure true)
  if parked then
    let token ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
    let waiter : LeanIn.Task.Task Unit := { cell := cell, token := token }
    LeanIn.Task.Async.await waiter
  else
    pure ()

/-- Accept one complete reply frame and capture it in write order. The frame bytes are stored
unchanged; one accepted write is one complete frame. Refused loudly after `close`. The cooperative
write gate is a readiness signal on `writeReady`, not a check inside `writeReply`, so a caller that
has already observed readiness can complete its write without a close/open race. -/
def writeReply (d : FakeDevice) (frame : ByteArray) : IO Unit := do
  let accepted ← d.state.atomically do
    let st ← get
    if st.closed then
      pure false
    else
      set { st with replies := st.replies.push frame, writes := st.writes + 1 }
      pure true
  if !accepted then
    throw (IO.userError "FakeDevice.writeReply: the device is closed")

/-- Close the device and record the call. The close counter counts every call so a check can verify
that a run closed the device exactly once. -/
def close (d : FakeDevice) : IO Unit :=
  d.state.atomically do
    let st ← get
    set { st with closes := st.closes + 1, closed := true }

/-- Close the cooperative write gate so awaiting writers park until `openWriteGate`. -/
def closeWriteGate (d : FakeDevice) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO (d.state.atomically do
    let st ← get
    set { st with writeGateOpen := false })

/-- Open the cooperative write gate and resolve every parked writer's `Join` cell, waking those
computations on the resolving step's own route. -/
def openWriteGate (d : FakeDevice) : LeanIn.Task.Async Unit := do
  let waiters ← LeanIn.Task.Async.ofIO (d.state.atomically do
    let st ← get
    if st.writeGateOpen then
      pure ([] : List (LeanIn.Task.Join Unit))
    else
      set { st with writeGateOpen := true, gateWaiters := [] }
      pure st.gateWaiters)
  unless waiters.isEmpty do
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (waiters.forM fun cell => LeanIn.Task.Join.resolve cell push ())

/-- Read-only observation of the fake device state. -/
def snapshot (d : FakeDevice) : IO FakeSnapshot :=
  d.state.atomically do
    let st ← get
    pure
      { replies := st.replies.toList
        reads := st.reads
        writes := st.writes
        closes := st.closes
        inputRemaining := st.input.length
        inputStopped := st.inputStopped
        closed := st.closed
        writeGateOpen := st.writeGateOpen
        blockedWriters := st.gateWaiters.length }

/-- View the fake device through the transport-neutral `Device` boundary. -/
def toDevice (d : FakeDevice) : Device :=
  { readMessage := readMessage d
    writeReady := writeReady d
    writeReply := writeReply d
    close := close d }

end FakeDevice

end LeanInFuse
