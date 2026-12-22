import LeanIn
import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import LeanInFuseDevice.Pump

/-!
# `LeanInFuseDevice.Device`

The mount/session entry points over the native shim and the pump: construct the fuse and stop
sources on the carrier loop that drives the pump, run the pump to its shutdown drain, close both
sources once, and unmount/close once through the one-shot shutdown hook.

`runMounted` takes a live `Shim.Mounted` mount and its separate `Shim.StopDescriptor`, registers
both descriptors as borrowed `IoSource`s on the driving carrier loop, runs the pump with the given
config and handler, then closes the stop descriptor and unmounts through `fusermount3` exactly once
after the pump has closed its sources. `runDescriptors` takes raw fuse and stop descriptors and
adopts both as owned runtime descriptors; the caller supplies any shutdown hook.

Both entry points validate the configuration before touching any descriptor and run their sources
on the carrier loop that owns them (`Runtime.withCarrierLoop`/`runOn`), so no descriptor is bound
to a different loop than the one driving the pump.
-/

namespace LeanInFuseDevice

namespace Device

/-- A live fuse/stop source pair with its raw-fd and ioctl hooks. -/
structure LiveDevice where
  fuse : Source
  stop : Source

namespace LiveDevice

/-- The live fuse descriptor, or `none` once the pump closed the source. -/
def rawFd? (device : LiveDevice) : IO (Option Nat) := device.fuse.rawFd?

/-- The ioctl hook on the device's live fuse descriptor; a typed `errno` or `EBADF` when closed. -/
def ioctl (device : LiveDevice) (request : UInt64) (arg : UInt64 := 0) :
    IO (Except Int32 Int32) := device.fuse.ioctl request arg

end LiveDevice

private def describeShimError : Shim.Error → String
  | .invalidArgument message => s!"invalid argument: {message}"
  | .system errno message => s!"system error (errno {errno}): {message}"
  | .helperUnavailable errno message => s!"helper unavailable (errno {errno}): {message}"
  | .helperFailed exitCode signal message =>
    s!"helper failed (exit {repr exitCode}, signal {repr signal}): {message}"
  | .protocol message => s!"protocol error: {message}"

private def invalidConfig? (config : Pump.Config) : Option Pump.Error :=
  if Pump.Config.valid config then
    none
  else
    some (.invalidConfig config.maxInFlight config.maxQueuedReplies)

private def adoptPair (fuseFd stopFd : Nat) :
    LeanIn.Task.Async (Except Pump.Error (Source × Source)) := do
  match ← adoptFuseSource fuseFd with
  | .error failure =>
      pure (.error (.invalidDescriptor
        s!"adopting fuse descriptor {fuseFd}: {SourceFailure.describe failure}"))
  | .ok fuse =>
      match ← adoptIoSource stopFd with
      | .error failure =>
          let _ ← fuse.close
          pure (.error (.invalidDescriptor
            s!"adopting stop descriptor {stopFd}: {SourceFailure.describe failure}"))
      | .ok stop => pure (.ok (fuse, stop))

private def registerPair (fuseFd stopFd : Nat) :
    LeanIn.Task.Async (Except Pump.Error (Source × Source)) := do
  match ← registerFuseSource fuseFd with
  | .error failure =>
      pure (.error (.invalidDescriptor
        s!"registering fuse descriptor {fuseFd}: {SourceFailure.describe failure}"))
  | .ok fuse =>
      match ← registerIoSource stopFd with
      | .error failure =>
          let _ ← fuse.close
          pure (.error (.invalidDescriptor
            s!"registering stop descriptor {stopFd}: {SourceFailure.describe failure}"))
      | .ok stop => pure (.ok (fuse, stop))

private def cleanupMounted (mounted : Shim.Mounted) (stopDesc : Shim.StopDescriptor) :
    IO (Except String Unit) := do
  let mut errors : List String := []
  match ← stopDesc.close with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"closing stop descriptor: errno {errno}"]
  match ← Shim.unmount mounted.mountpoint (some mounted.fd) with
  | .ok () => pure ()
  | .error err => errors := errors ++ [s!"unmounting: {describeShimError err}"]
  if errors.isEmpty then
    pure (.ok ())
  else
    pure (.error (String.intercalate "; " errors))

/-- Run the pump with the given config and handler over the supplied fused and stop sources on a
dedicated carrier loop. Configuration validation happens before any source operation. -/
def runSources (config : Pump.Config) (fuse stop : Source) (handler : Pump.Handler)
    (hooks : Pump.Hooks := {}) : IO (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
      let compute : LeanIn.Task.Async (Except Pump.Error Unit) := do
        let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuse stop handler hooks)
        pump.runAsync
      let result ←
        try
          LeanIn.Runtime.run e compute
        catch err =>
          pure (.error (.cleanupFailed s!"carrier runtime failed: {err}"))
      LeanIn.Runtime.Io.stop
      pure result

/-- Run the pump over raw fuse and stop descriptors adopted as owned runtime descriptors on a
dedicated carrier loop. The pump closes both descriptors once on drain; `hooks` runs once after
the drain (for example to unmount). An invalid configuration is refused before any descriptor is
touched. -/
def runDescriptors (fuseFd stopFd : Nat) (config : Pump.Config) (handler : Pump.Handler)
    (hooks : Pump.Hooks := {}) : IO (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
      let compute : LeanIn.Task.Async (Except Pump.Error Unit) := do
        match ← adoptPair fuseFd stopFd with
        | .error err => pure (.error err)
        | .ok (fuse, stop) =>
            let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuse stop handler hooks)
            pump.runAsync
      let result ←
        try
          LeanIn.Runtime.withCarrierLoop fun lp => LeanIn.Runtime.runOn lp e compute
        catch err =>
          pure (.error (.cleanupFailed s!"carrier loop failed: {err}"))
      LeanIn.Runtime.Io.stop
      pure result

/-- Run the pump over a live mount. The mount's fuse descriptor is registered as a borrowed
read/write source on the driving carrier loop — its readiness/reads use the borrowed primary
registration and its ordered writes use an owned close-on-exec duplicate registration — and the
separate stop descriptor is registered as a borrowed source. After the pump drains and closes
both sources once, the stop descriptor is closed and the mount is unmounted through the shim
exactly once. An invalid configuration is refused before any descriptor is registered. The
optional `hooks` extend the shutdown hook; `hooks.onBeforeClose` runs inside the pump after drain
and reply flush while the fuse source is still live, and the unmount/close cleanup always runs
afterwards in the shutdown hook. -/
def runMounted (mounted : Shim.Mounted) (stopDesc : Shim.StopDescriptor)
    (config : Pump.Config) (handler : Pump.Handler) (hooks : Pump.Hooks := {}) :
    IO (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      match ← mounted.rawFd?, ← stopDesc.rawFd? with
      | some fuseFd, some stopFd =>
          let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
          let cleanup := cleanupMounted mounted stopDesc
          let onShutdown : IO (Except String Unit) := do
            match ← cleanup with
            | .error detail => pure (.error detail)
            | .ok () =>
                match ← hooks.onShutdown with
                | .ok () => pure (.ok ())
                | .error detail => pure (.error detail)
          let pumpHooks : Pump.Hooks := { hooks with onShutdown := onShutdown }
          let compute : LeanIn.Task.Async (Except Pump.Error Unit) := do
            match ← registerPair fuseFd.toNat stopFd.toNat with
            | .error err =>
                let _ ← LeanIn.Task.Async.ofIO cleanup
                pure (.error err)
            | .ok (fuse, stop) =>
                let pump ← LeanIn.Task.Async.ofIO
                  (Pump.new config fuse stop handler pumpHooks)
                pump.runAsync
          let result ←
            try
              LeanIn.Runtime.withCarrierLoop fun lp => LeanIn.Runtime.runOn lp e compute
            catch err =>
              pure (.error (.cleanupFailed s!"carrier loop failed: {err}"))
          LeanIn.Runtime.Io.stop
          pure result
      | _, _ =>
          pure (.error (.invalidDescriptor "mount or stop descriptor is already closed"))

end Device

end LeanInFuseDevice
