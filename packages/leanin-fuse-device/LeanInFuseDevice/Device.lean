import LeanIn
import LeanInFuseDevice.Shim
import LeanInFuseDevice.Source
import LeanInFuseDevice.Pump

/-!
# `LeanInFuseDevice.Device`

The mount/session entry points over the native shim and the pump, all returning
`LeanIn.Task.Async (Except Pump.Error Unit)` on the caller's LeanIn runtime. No entry creates an
executor, carrier, or carrier loop, installs a signal handler, or stops the runtime; the caller
creates the executor and drives the task, and descriptors are adopted or registered on the calling
carrier.

`runMountedAsync` mounts inside the task with plain IO, selecting `Shim.mount` or
`Shim.mountWritable` from `MountOptions.writable` and passing `MountOptions.fsname`. It then
registers the mount's fuse descriptor as a borrowed `Source` — readiness/reads use the borrowed
primary registration and ordered writes use an owned close-on-exec duplicate registration — and
the separate stop descriptor as a borrowed `Source`, runs the pump with the given config and
handler, and on shutdown closes the stop descriptor and unmounts through `fusermount3` exactly once
after the pump has closed its sources. A mount failure returns `Error.mountFailed` with the shim
detail, closes the borrowed stop descriptor once, and performs no unmount or pump hooks.
`runDescriptorsAsync` adopts raw fuse and stop descriptors as owned runtime descriptors, and
`runSourcesAsync` runs the pump directly over a caller-supplied source pair. Every entry validates
the configuration before touching any descriptor, mount, source, or hook.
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

/-- Options for one `runMountedAsync` mount and pump run. -/
structure MountOptions where
  /-- Directory the mount is attached to. -/
  mountpoint : String
  /-- Filesystem name passed to the mount helper. -/
  fsname : String := "leanin-fuse"
  /-- Whether the mount is read-write instead of read-only. -/
  writable : Bool := false
  deriving Repr, BEq, Inhabited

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

/-- Run the pump with the given config and handler over the supplied fuse and stop sources on the
caller's LeanIn runtime. Configuration validation happens before any source or hook contact. -/
def runSourcesAsync (config : Pump.Config) (fuse stop : Source) (handler : Pump.Handler)
    (hooks : Pump.Hooks := {}) : LeanIn.Task.Async (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuse stop handler hooks)
      pump.runAsync

/-- Run the pump over raw fuse and stop descriptors adopted as owned runtime descriptors on the
calling carrier. The pump closes both descriptors once on drain; `hooks` runs once after the
drain (for example to unmount). An invalid configuration is refused before any descriptor is
touched. -/
def runDescriptorsAsync (fuseFd stopFd : Nat) (config : Pump.Config) (handler : Pump.Handler)
    (hooks : Pump.Hooks := {}) : LeanIn.Task.Async (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      match ← adoptPair fuseFd stopFd with
      | .error err => pure (.error err)
      | .ok (fuse, stop) =>
          let pump ← LeanIn.Task.Async.ofIO (Pump.new config fuse stop handler hooks)
          pump.runAsync

/-- Mount with `options` and run the pump over the mounted fuse descriptor and the borrowed `stop`
descriptor on the caller's LeanIn runtime. An invalid configuration is refused before any mount,
descriptor, source, or hook contact. A mount failure returns `Error.mountFailed` with the shim
detail after closing the borrowed stop descriptor once, with no unmount and no hooks. After the
mount, a closed mount or stop descriptor or a failed source registration runs `cleanupMounted`
once and returns the typed `invalidDescriptor` error with no pump and no hooks. During a pump run
the pump closes its sources once; the shutdown hook then runs `cleanupMounted` once (stop close
then `Shim.unmount`) followed by the caller's `hooks.onShutdown`, with a cleanup failure preventing
the additional hook. The optional remaining `hooks` are forwarded to the pump; `hooks.onBeforeClose`
runs inside the pump after drain and reply flush while the fuse source is still live. -/
def runMountedAsync (options : MountOptions) (stop : Shim.StopDescriptor)
    (config : Pump.Config) (handler : Pump.Handler) (hooks : Pump.Hooks := {}) :
    LeanIn.Task.Async (Except Pump.Error Unit) := do
  match invalidConfig? config with
  | some err => pure (.error err)
  | none =>
      let mountResult : Except String Shim.Mounted ← LeanIn.Task.Async.ofIO do
        try
          match ←
              (if options.writable then
                Shim.mountWritable options.mountpoint options.fsname
              else
                Shim.mount options.mountpoint options.fsname) with
          | .ok mounted => pure (.ok mounted)
          | .error err => pure (.error (describeShimError err))
        catch err =>
          pure (.error s!"mounting {options.mountpoint}: {err}")
      match mountResult with
      | .error detail =>
          let _ ← LeanIn.Task.Async.ofIO stop.close
          pure (.error (.mountFailed detail))
      | .ok mounted =>
          let fuseFd? ← LeanIn.Task.Async.ofIO mounted.rawFd?
          let stopFd? ← LeanIn.Task.Async.ofIO stop.rawFd?
          match fuseFd?, stopFd? with
          | some fuseFd, some stopFd =>
              match ← registerPair fuseFd.toNat stopFd.toNat with
              | .error err =>
                  let _ ← LeanIn.Task.Async.ofIO (cleanupMounted mounted stop)
                  pure (.error err)
              | .ok (fuse, stopSrc) =>
                  let cleanup := cleanupMounted mounted stop
                  let onShutdown : IO (Except String Unit) := do
                    match ← cleanup with
                    | .error detail => pure (.error detail)
                    | .ok () =>
                        match ← hooks.onShutdown with
                        | .ok () => pure (.ok ())
                        | .error detail => pure (.error detail)
                  let pumpHooks : Pump.Hooks := { hooks with onShutdown := onShutdown }
                  let pump ← LeanIn.Task.Async.ofIO
                    (Pump.new config fuse stopSrc handler pumpHooks)
                  pump.runAsync
          | _, _ =>
              let _ ← LeanIn.Task.Async.ofIO (cleanupMounted mounted stop)
              pure (.error (.invalidDescriptor "mount or stop descriptor is already closed"))

end Device

end LeanInFuseDevice
