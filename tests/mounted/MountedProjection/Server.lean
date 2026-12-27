import CachedProjection
import Fuse.Op
import Fuse.Provider
import LeanInFuseDevice
import MountedProjection.Control
import MountedProjection.Fixture
import MountedProjection.Handler
import MountedProjection.Platform

/-!
# `MountedProjection.Server`

The mounted cached-projection server executable. It composes the public
`CachedProjection.Service` over the deterministic fixture with the
`LeanInFuseDevice.Device.runMountedAsync` mounted entry (its `MountOptions`), `Pump`,
`Backing.Adapter`, and `Shim`, and reports the machine-readable mounted protocol on stdout and
the report file.

Usage:

```
leanin-fuse-mounted-projection <mountpoint> <cache-root> <control-path> <report-path>
```

`cache-root` is the per-user persistent cache root passed to `CachedProjection.Config`;
`control-path` is the host file read by the asynchronous control lookup channel (see
`MountedProjection.Control` for the command grammar); `report-path` receives every report line
appended after it is printed to stdout.

Startup and request flow:

1. create the single caller-owned entry `LeanIn.Sched.Executor` and the stop descriptor, and
   install SIGINT/SIGTERM handlers on the stop descriptor;
2. create the cached-projection service, its fixture metadata store, the handler-owned
   `Pump.BlockingRunner`, the per-scope backing platform registry, and the thin async
   `Pump.Handler` before mounting; a pre-mount failure closes the stop descriptor once,
   uninstalls the signal handlers, reports `ERROR phase=startup|handler-create ...` with any
   `ERROR-DETAIL` diagnostics, and exits nonzero without unmounting;
3. drive `Device.runMountedAsync` with `MountOptions` (`fsname :=
   "leanin-fuse-mounted-projection"`, `writable := false`) inside
   `LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` on that executor, so the device
   mounts read-only through `fusermount3` and every pump source binds to the calling carrier;
   register the fixture tree through public `Service` setup operations on the pump runtime in
   `Pump.Hooks.onStart`, so no second executor or carrier set exists;
4. serve with the passthrough session configuration (`Backing.passthroughSessionConfig`),
   capturing the live fuse source in `onFuseSource` and propagating the negotiated protocol to
   the platform registry in `onNegotiated`;
5. after negotiation of `Backing.passthroughEnabled`, emit one `READY` line
   `READY pid=... mountTool=fusermount3 mountToolVersion=... protocol=7.x flags=... flags2=...
   maxStackDepth=1 passthrough=negotiated mountpoint=... pump=leanin-iosource`; if passthrough
   was not negotiated, emit `BLOCKED phase=negotiate ...` and signal stop;
6. in `onBeforeClose`, close every live kernel backing id on every scope adapter while the fuse
   source is still live;
7. stop the carrier runtime with `LeanIn.Runtime.Io.stop` and uninstall the signal handlers
   immediately after the carrier block; the device owns closing the stop descriptor and
   unmounting once. On a mount failure, after shutting down the server-owned blocking runner and
   service, emit `BLOCKED phase=mount ...` once (no `DONE`) and exit nonzero. On every other
   outcome, shut down the blocking runner and close the service idempotently, and report `STATS`
   (handler counters, aggregated per-scope adapter snapshots, and service stats) plus `DONE
   pid=... status=ok|error cleanUnmount=ok|failed mountTool=... mountToolVersion=...
   protocol=... mountpoint=...`; exit nonzero unless status is `ok`.
-/

namespace MountedProjection

open Fuse
open LeanInFuseDevice

namespace Server

private def mountpointListed (path : String) : IO (Except String Bool) := do
  try
    let text ← IO.FS.readFile "/proc/self/mountinfo"
    let listed := (text.splitOn "\n").any fun line =>
      match line.splitOn " " with
      | _ :: _ :: _ :: _ :: mountPoint :: _ => mountPoint == path
      | _ => false
    pure (.ok listed)
  catch err =>
    pure (.error s!"reading /proc/self/mountinfo: {err}")

private def reportSafe (report : Reporter) (line : String) : IO Unit := do
  try
    report.emit line
  catch err =>
    IO.eprintln s!"report error: {err}"

/-- Clean up server-owned resources and the stop descriptor after a pre-mount failure. No mount
occurred, so the device is never entered and no unmount is needed; the stop descriptor is closed
once and the signal handlers are uninstalled. -/
private def shutdownBeforeRun (stop : Shim.StopDescriptor)
    (blocking? : Option Pump.BlockingRunner)
    (service? : Option CachedProjection.Service) : IO (List String) := do
  let mut errors : List String := []
  match blocking? with
  | some runner =>
    try
      Pump.BlockingRunner.shutdown runner
    catch err =>
      errors := errors ++ [s!"shutting down blocking runner: {err}"]
  | none => pure ()
  match service? with
  | some service =>
    try
      service.close
    catch err =>
      errors := errors ++ [s!"closing service: {err}"]
  | none => pure ()
  match ← stop.close with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"closing stop descriptor: errno {errno}"]
  match ← Shim.uninstallStopSignalHandlers with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"uninstalling signal handlers: errno {errno}"]
  pure errors

private def startServices (config : CachedProjection.Config) :
    IO (Except String
      (Fixture.MetadataStore × CachedProjection.Service × Pump.BlockingRunner)) := do
  let storeResult : Except String Fixture.MetadataStore ←
    try
      pure (.ok (← Fixture.MetadataStore.new))
    catch err =>
      pure (.error s!"startup: {err}")
  match storeResult with
  | .error detail => pure (.error detail)
  | .ok metadataStore =>
    let serviceResult : Except String CachedProjection.Service ←
      try
        pure (.ok (← CachedProjection.Service.new config Fixture.fetcher
          (Fixture.metadataSource metadataStore)))
      catch err =>
        pure (.error s!"startup: {err}")
    match serviceResult with
    | .error detail => pure (.error detail)
    | .ok service =>
      let blockingResult : Except String Pump.BlockingRunner ←
        try
          pure (.ok (← Pump.BlockingRunner.new 2))
        catch err =>
          pure (.error s!"blocking-runner-create: {err}")
      match blockingResult with
      | .ok blocking => pure (.ok (metadataStore, service, blocking))
      | .error detail =>
        let _ ← service.close
        pure (.error detail)

private def run (mountpoint cacheRoot controlPath reportPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let abi ← Shim.abi
  let directIoFlag ← fopenDirectIo
  let stop ←
    match ← Shim.StopDescriptor.create with
    | .ok stop => pure stop
    | .error errno =>
      report.emit
        s!"ERROR phase=stop-create mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
      return 1
  match ← stop.installSignalHandlers with
  | .error errno =>
    let _ ← stop.close
    report.emit
      s!"ERROR phase=signal-install mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
    return 1
  | .ok () => pure ()
  let toolVersion ←
    try Shim.mountToolVersion
    catch err => pure s!"unavailable({err})"
  let config : CachedProjection.Config :=
    { cacheRoot := System.FilePath.mk cacheRoot, blockingWorkers := 2 }
  let startup ← startServices config
  match startup with
  | .error detail =>
    let errors ← shutdownBeforeRun stop none none
    reportSafe report
      s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
    for entry in errors do
      reportSafe report s!"ERROR-DETAIL {entry}"
    pure 1
  | .ok (metadataStore, service, blocking) =>
    let registry ← Platform.Registry.new config abi
    let protocolRef ← IO.mkRef "unknown"
    let blockedRef ← IO.mkRef (none : Option String)
    let blockedEmitted ← IO.mkRef false
    let readyEmitted ← IO.mkRef false
    let errorsRef ← IO.mkRef ([] : List String)
    let ctx : Context :=
      { abi := abi
        fopenDirectIo := directIoFlag
        service := service
        metadataStore := metadataStore
        registry := registry
        blocking := blocking
        controlFile := controlPath
        report := report
        stop := stop
        mountpoint := mountpoint
        protocolRef := protocolRef
        blockedRef := blockedRef
        blockedEmitted := blockedEmitted
        errorsRef := errorsRef }
    let handlerResult : Except String (Pump.Handler × StatsCell) ←
      try
        let (handler, stats) ← newHandler ctx
        pure (.ok (handler, stats))
      catch err =>
        pure (.error s!"handler-create: {err}")
    match handlerResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop (some blocking) (some service)
      reportSafe report
        s!"ERROR phase=handler-create mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      pure 1
    | .ok (handler, stats) =>
      let hooks : Pump.Hooks :=
        { onStart := do
            match ← Fixture.setup service with
            | .ok () => pure (.ok ())
            | .error errno =>
                pure (.error s!"fixture-setup errno={Control.errnoToken errno}")
          onFuseSource := fun source =>
            Platform.Registry.setSource registry source
          onNegotiated := fun protocol => do
            let text := s!"{protocol.major}.{protocol.minor}"
            protocolRef.set text
            Platform.Registry.onNegotiated registry protocol.flags protocol.flags2
              protocol.maxStackDepth
            let negotiated :=
              Backing.passthroughEnabled abi protocol.flags protocol.flags2
                protocol.maxStackDepth
            if negotiated then
              let first ← readyEmitted.modifyGet fun emitted => (emitted, true)
              if !first then
                try
                  report.emit
                    s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} passthrough=negotiated mountpoint={mountpoint} pump=leanin-iosource"
                catch err =>
                  errorsRef.modify fun entries => entries ++ [s!"report: {err}"]
                  let _ ← stop.signal
              else pure ()
            else
              let first ← blockedEmitted.modifyGet fun emitted => (emitted, true)
              if !first then
                let detail := "passthrough-not-negotiated"
                let textBlocked :=
                  s!"phase=negotiate errno=95 detail={detail} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} mountTool={Shim.mountTool} protocol={text} mountpoint={mountpoint}"
                blockedRef.set (some textBlocked)
                try
                  report.emit s!"BLOCKED {textBlocked}"
                catch err =>
                  errorsRef.modify fun entries => entries ++ [s!"report: {err}"]
                let _ ← stop.signal
              else pure ()
          onBeforeClose := do
            match ← Platform.Registry.closeAll registry with
            | .ok () => pure (.ok ())
            | .error detail => pure (.error detail) }
      let pumpConfig : Pump.Config :=
        { maxInFlight := 16
          maxQueuedReplies := 16
          sessionConfig := Backing.passthroughSessionConfig abi }
      let options : Device.MountOptions :=
        { mountpoint := mountpoint
          fsname := "leanin-fuse-mounted-projection"
          writable := false }
      -- Sources bind to the calling carrier's loop, so drive the task on one caller-owned
      -- carrier loop: every pump step then submits on, and is polled by, that loop's owner.
      let pumpResult : Except Pump.Error Unit ←
        try
          let result ← LeanIn.Runtime.withCarrierLoop fun lp =>
            LeanIn.Runtime.runOn lp e
              (Device.runMountedAsync options stop pumpConfig handler hooks)
          pure result
        catch err =>
          pure (.error (.cleanupFailed s!"exception: {err}"))
      LeanIn.Runtime.Io.stop
      match ← Shim.uninstallStopSignalHandlers with
      | .ok () => pure ()
      | .error errno =>
        errorsRef.modify fun entries => entries ++ [s!"uninstall signals: errno {errno}"]
      match pumpResult with
      | .error (.mountFailed detail) =>
        try
          Pump.BlockingRunner.shutdown blocking
        catch err =>
          errorsRef.modify fun entries =>
            entries ++ [s!"shutting down blocking runner: {err}"]
        try
          service.close
        catch err =>
          errorsRef.modify fun entries => entries ++ [s!"closing service: {err}"]
        reportSafe report
          s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={detail}"
        return 1
      | _ => pure ()
      try
        Pump.BlockingRunner.shutdown blocking
      catch err =>
        errorsRef.modify fun entries =>
          entries ++ [s!"shutting down blocking runner: {err}"]
      try
        service.close
      catch err =>
        errorsRef.modify fun entries => entries ++ [s!"closing service: {err}"]
      let listedResult ← mountpointListed mountpoint
      let handled ← StatsCell.snapshot stats
      let serviceSnap ← CachedProjection.Service.stats service
      let aggregate ← Platform.Registry.aggregate registry
      let mut details := ← errorsRef.get
      match ← blockedRef.get with
      | some blocked => details := details ++ [s!"blocked: {blocked}"]
      | none => pure ()
      match handled.lastError with
      | some detail => details := details ++ [s!"handler: {detail}"]
      | none => pure ()
      let mut pumpOk := true
      match pumpResult with
      | .ok () => pure ()
      | .error err =>
        pumpOk := false
        details := details ++ [s!"pump: {Pump.Error.describe err}"]
      let mut mountpointGone := true
      match listedResult with
      | .ok listed =>
        if listed then
          mountpointGone := false
          details := details ++ ["mountpoint still listed in /proc/self/mountinfo"]
      | .error detail =>
        mountpointGone := false
        details := details ++ [detail]
      let unmountClean := pumpOk && mountpointGone
      let blocked ← blockedRef.get
      let status :=
        if unmountClean && blocked.isNone && details.isEmpty then "ok" else "error"
      let cleanText := if unmountClean then "ok" else "failed"
      let protocol ← protocolRef.get
      report.emit
        s!"STATS pid={pid} {counterFields handled serviceSnap aggregate}"
      report.emit
        s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
      for detail in details do
        report.emit s!"ERROR-DETAIL {detail}"
      pure (if status == "ok" then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | [mountpoint, cacheRoot, controlPath, reportPath] =>
    run mountpoint cacheRoot controlPath reportPath
  | _ =>
    IO.eprintln
      "usage: leanin-fuse-mounted-projection <mountpoint> <cache-root> <control-path> <report-path>"
    pure 2

end Server

end MountedProjection
