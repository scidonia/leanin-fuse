import LeanIn
import LeanInFuseDevice.Shim

/-!
# `LeanInFuseDevice.Source`

The generic pollable-descriptor boundary the device pump is written against, and its production
adapter over LeanIn's `IoSource` from the pinned LeanIn `v0.32.1`.

A `Source` exposes exactly the `IoSource` capabilities the pump uses: one-shot withdrawable
readiness waits in continuation-passing form, one read, one write, an idempotent close, a closed
predicate, and the live raw descriptor. The production constructor adopts or registers a real
descriptor on the carrier loop that is running the calling computation, trimming the bridge to a
LeanIn task without blocking a carrier or touching a foreign thread:

- `Source.adoptIoSource` transfers descriptor ownership to the runtime (`IoSource.adopt`);
- `Source.registerIoSource` borrows it (`IoSource.register`).

The withdrawable readiness wait is bridged through a `Task.Join` cell with a first-wins settle:
the source's completion callback and the withdrawal action race to settle one cell, so a
withdrawal never invokes `resume` afterwards and a completion that already won still delivers once.
`Source.startWait` packages one wait as a `PendingWait` carrying that cell and the idempotent
withdrawal action; the pump races waits as LeanIn tasks and withdraws the loser.

The module contains no native code and no threads.
-/

namespace LeanInFuseDevice

/-- One observed readiness snapshot, mirroring the poll flags `IoSource.waitReady` reports. -/
structure Ready where
  readable : Bool := false
  writable : Bool := false
  disconnect : Bool := false
  prioritized : Bool := false
  deriving Repr, BEq, Inhabited

/-- A typed source failure. The production adapter maps `IO.Error` into these cases; the
deterministic scripted source reports them directly. -/
inductive SourceFailure where
  /-- The source is closed. -/
  | closed
  /-- Another operation is already outstanding on the source. -/
  | busy
  /-- A caller argument was refused locally before any I/O. -/
  | invalidArgument (message : String)
  /-- A system or I/O operation failed. -/
  | io (message : String)
  deriving Repr, BEq, Inhabited

namespace SourceFailure

/-- A human-readable one-line description used in typed pump errors. -/
def describe : SourceFailure → String
  | .closed => "source is closed"
  | .busy => "source is busy with another operation"
  | .invalidArgument message => s!"invalid argument: {message}"
  | .io message => message

/-- Map a LeanIn `IO.Error` to the typed source failure, preserving the stable closed/busy
classifications `IoSource` reports. -/
def ofIOError (error : IO.Error) : SourceFailure :=
  if LeanIn.Runtime.Io.isIoSourceClosed error then
    .closed
  else if LeanIn.Runtime.Io.isIoSourceBusy error then
    .busy
  else if LeanIn.Runtime.Io.isIoSourceClosedBeforeCompletion error then
    .closed
  else
    .io (toString error)

end SourceFailure

/-- The generic source boundary: the `IoSource` capabilities the pump uses, over any descriptor
backend (LeanIn `IoSource` in production, the scripted source in deterministic checks). -/
structure Source where
  /-- Register a one-shot readiness wait for `readable` and/or `writable` interest. `resume` is
  invoked at most once with the observed readiness or a failure unless the returned withdrawal
  action wins first; the action is idempotent and never invokes `resume` after withdrawal. -/
  waitReadyWithdrawable :
    (readable writable : Bool) → (resume : Except SourceFailure Ready → IO Unit) → IO (IO Unit)
  /-- Read once up to `size` bytes: `some` bytes, `none` at end of stream, or a typed failure. -/
  read : Nat → LeanIn.Task.Async (Except SourceFailure (Option ByteArray))
  /-- Write once from a copy of `bytes`; returns the accepted byte count or a typed failure. -/
  write : ByteArray → LeanIn.Task.Async (Except SourceFailure Nat)
  /-- Close the source. Idempotent. -/
  close : LeanIn.Task.Async (Except SourceFailure Unit)
  /-- Whether the source is closed or closing. -/
  isClosed : IO Bool
  /-- The live descriptor while the source is open, or `none` otherwise. -/
  rawFd? : IO (Option Nat)

namespace Source

/-- Issue `ioctl` on the source's live descriptor. Returns the nonnegative ioctl result, a typed
`errno`, or `EBADF` when the source has no live descriptor. -/
def ioctl (source : Source) (request : UInt64) (arg : UInt64 := 0) :
    IO (Except Int32 Int32) := do
  match ← source.rawFd? with
  | none => pure (.error 9)
  | some fd => Shim.ioctlFd fd.toUInt32 request arg

end Source

/-- The outcome of one withdrawable readiness wait: either a source completion or the withdrawal
winning the first-wins settle. -/
inductive ReadyOutcome where
  | ready (ready : Ready)
  | failed (failure : SourceFailure)
  | withdrawn
  deriving Repr, BEq, Inhabited

/-- One in-progress withdrawable readiness wait: the join cell its result lands in and the
idempotent action that withdraws the underlying wait and settles this cell as `withdrawn` if the
source has not already completed it. -/
structure PendingWait where
  gate : LeanIn.Task.Join ReadyOutcome
  withdraw : IO Unit

namespace PendingWait

/-- Await the wait's outcome as a LeanIn task. -/
def await (wait : PendingWait) : LeanIn.Task.Async ReadyOutcome :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady wait.gate ctx k⟩

end PendingWait

namespace Source

/-- Start one withdrawable readiness wait and package it as a `PendingWait`. The completion
callback and the withdrawal action race on the wait's first-wins join cell: a completion that
already won delivers once, while a withdrawal that wins guarantees the callback is never invoked
afterwards. -/
def startWait (source : Source) (readable writable : Bool) : LeanIn.Task.Async PendingWait := do
  let push ← LeanIn.Task.Async.resumeShared
  let gate ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.new : IO (LeanIn.Task.Join ReadyOutcome))
  let resume : Except SourceFailure Ready → IO Unit := fun result => do
    let outcome : ReadyOutcome :=
      match result with
      | .ok ready => .ready ready
      | .error failure => .failed failure
    let _ ← LeanIn.Task.Join.resolveFirst? gate push outcome
    pure ()
  let withdrawAction ← LeanIn.Task.Async.ofIO
    (source.waitReadyWithdrawable readable writable resume)
  pure
    { gate := gate
      withdraw := do
        withdrawAction
        let _ ← LeanIn.Task.Join.resolveFirst? gate push ReadyOutcome.withdrawn
        pure () }

/-- Await a join cell as a LeanIn task. -/
def awaitJoin {α : Type} (cell : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady cell ctx k⟩

end Source

/-! ## Production adapter over LeanIn `IoSource` -/

private def liftEAsync {ε α : Type} (a : LeanIn.Task.EAsync ε α) :
    LeanIn.Task.Async (Except SourceFailure (Except ε α)) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def ofIoReady (ready : LeanIn.Runtime.Io.IoReady) : Ready :=
  { readable := ready.readable
    writable := ready.writable
    disconnect := ready.disconnect
    prioritized := ready.prioritized }

private def closeIoSource (io : LeanIn.Runtime.Io.IoSource) :
    LeanIn.Task.Async (Except SourceFailure Unit) := do
  let result ← liftEAsync (LeanIn.Runtime.Io.IoSource.close io)
  match result with
  | .ok (.ok ()) => pure (.ok ())
  | .ok (.error error) => pure (.error (SourceFailure.ofIOError error))
  | .error impossible =>
    pure (.error (SourceFailure.io
      s!"IoSource.close: unreachable lifted failure: {SourceFailure.describe impossible}"))

private def writeIoSource (io : LeanIn.Runtime.Io.IoSource) (bytes : ByteArray) :
    LeanIn.Task.Async (Except SourceFailure Nat) := do
  let result ← liftEAsync (LeanIn.Runtime.Io.IoSource.write io bytes)
  match result with
  | .ok (.ok accepted) => pure (.ok accepted)
  | .ok (.error error) => pure (.error (SourceFailure.ofIOError error))
  | .error impossible =>
    pure (.error (SourceFailure.io
      s!"IoSource.write: unreachable lifted failure: {SourceFailure.describe impossible}"))

/-- View a LeanIn `IoSource` through the generic `Source` boundary. When a separate write source
is supplied it must name the same open file description (for example a close-on-exec duplicate):
the FUSE device source carries at most one outstanding wait, read or write per `IoSource`
registration, so readiness/reads use the primary registration while ordered reply writes use the
write registration. Both registrations are closed once and the primary registration provides
`isClosed` and `rawFd?`. -/
def sourceOfIoSource (io : LeanIn.Runtime.Io.IoSource)
    (writeIo : Option LeanIn.Runtime.Io.IoSource := none) : Source :=
  let writeTarget := writeIo.getD io
  { waitReadyWithdrawable := fun readable writable resume =>
      LeanIn.Runtime.Io.IoSource.waitReadyWithdrawable io readable writable fun result =>
        resume
          (match result with
            | .ok ready => .ok (ofIoReady ready)
            | .error error => .error (SourceFailure.ofIOError error))
    read := fun size => do
      let result ← liftEAsync (LeanIn.Runtime.Io.IoSource.read io size)
      match result with
      | .ok (.ok data) => pure (.ok data)
      | .ok (.error error) => pure (.error (SourceFailure.ofIOError error))
      | .error impossible =>
        pure (.error (SourceFailure.io
          s!"IoSource.read: unreachable lifted failure: {SourceFailure.describe impossible}"))
    write := fun bytes => writeIoSource writeTarget bytes
    close := do
      let primary ← closeIoSource io
      match writeIo with
      | none => pure primary
      | some other =>
          let duplicate ← closeIoSource other
          match primary with
          | .error failure => pure (.error failure)
          | .ok () => pure duplicate
    isClosed := LeanIn.Runtime.Io.IoSource.isClosed io
    rawFd? := LeanIn.Runtime.Io.IoSource.rawFd? io }

private def adoptIoSourceCore (fd : Nat) :
    LeanIn.Task.Async (Except SourceFailure LeanIn.Runtime.Io.IoSource) := do
  let result ← liftEAsync (LeanIn.Runtime.Io.IoSource.adopt fd)
  match result with
  | .ok (.ok io) => pure (.ok io)
  | .ok (.error error) => pure (.error (SourceFailure.ofIOError error))
  | .error impossible =>
    pure (.error (SourceFailure.io
      s!"IoSource.adopt: unreachable lifted failure: {SourceFailure.describe impossible}"))

private def registerIoSourceCore (fd : Nat) :
    LeanIn.Task.Async (Except SourceFailure LeanIn.Runtime.Io.IoSource) := do
  let result ← liftEAsync (LeanIn.Runtime.Io.IoSource.register fd)
  match result with
  | .ok (.ok io) => pure (.ok io)
  | .ok (.error error) => pure (.error (SourceFailure.ofIOError error))
  | .error impossible =>
    pure (.error (SourceFailure.io
      s!"IoSource.register: unreachable lifted failure: {SourceFailure.describe impossible}"))

/-- Adopt a real descriptor (transfer ownership to the runtime) on the calling computation's
carrier loop and expose it as a `Source`. Must run on the carrier loop that will drive it. -/
def adoptIoSource (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := do
  match ← adoptIoSourceCore fd with
  | .error failure => pure (.error failure)
  | .ok io => pure (.ok (sourceOfIoSource io))

/-- Register a real descriptor without taking ownership on the calling computation's carrier
loop and expose it as a `Source`. Must run on the carrier loop that will drive it. -/
def registerIoSource (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := do
  match ← registerIoSourceCore fd with
  | .error failure => pure (.error failure)
  | .ok io => pure (.ok (sourceOfIoSource io))

private def pairWithFuseWriteDuplicate (primary : LeanIn.Runtime.Io.IoSource) (fd : Nat) :
    LeanIn.Task.Async (Except SourceFailure Source) := do
  let dupResult ← LeanIn.Task.Async.ofIO (Shim.dupFd fd.toUInt32)
  match dupResult with
  | .error errno =>
    let _ ← closeIoSource primary
    pure (.error (.io s!"duplicating fuse descriptor {fd} for writes: errno {errno}"))
  | .ok dupFd =>
    match ← adoptIoSourceCore dupFd.toNat with
    | .error failure =>
      let _ ← LeanIn.Task.Async.ofIO (Shim.closeFd dupFd)
      let _ ← closeIoSource primary
      pure (.error (.io
        s!"adopting duplicate fuse write descriptor {dupFd.toNat}: {SourceFailure.describe failure}"))
    | .ok writeIo => pure (.ok (sourceOfIoSource primary (some writeIo)))

/-- Adopt a real FUSE device descriptor as an owned `Source` whose readiness/read operations use
the primary registration and whose ordered writes use an owned close-on-exec duplicate
registration, because one `IoSource` carries at most one outstanding wait, read or write. Both
registrations are closed once by `Source.close`. -/
def adoptFuseSource (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := do
  match ← adoptIoSourceCore fd with
  | .error failure => pure (.error failure)
  | .ok primary => pairWithFuseWriteDuplicate primary fd

/-- Register a real FUSE device descriptor as a borrowed `Source` whose readiness/read operations
use the borrowed primary registration and whose ordered writes use an owned close-on-exec
duplicate registration. The original descriptor stays with the caller; `Source.close` releases
both registrations and closes the owned duplicate. -/
def registerFuseSource (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := do
  match ← registerIoSourceCore fd with
  | .error failure => pure (.error failure)
  | .ok primary => pairWithFuseWriteDuplicate primary fd

namespace Source

/-- Convenience alias for `adoptIoSource`: adopt a real descriptor as an owned `Source` on the
driving carrier loop. -/
def adoptFd (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := adoptIoSource fd

/-- Convenience alias for `registerIoSource`: borrow a real descriptor as a `Source` on the
driving carrier loop. -/
def registerFd (fd : Nat) : LeanIn.Task.Async (Except SourceFailure Source) := registerIoSource fd

end Source

end LeanInFuseDevice
