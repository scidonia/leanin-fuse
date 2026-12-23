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
`CachedProjection.Service` / `CachedProjection.Bridge` over the deterministic fixture with
`LeanInFuseDevice.Device.runMounted` / `Pump` / `Backing.Adapter` / `Shim` and reports the
machine-readable mounted protocol on stdout and the report file.

Usage:

```
leanin-fuse-mounted-projection <mountpoint> <cache-root> <control-path> <report-path>
```

`cache-root` is the per-user persistent cache root passed to `CachedProjection.Config`;
`control-path` is the host file read by the synchronous control lookup channel (see
`MountedProjection.Control` for the command grammar); `report-path` receives every report line
appended after it is printed to stdout.

Startup and request flow:

1. create the stop descriptor and install SIGINT/SIGTERM handlers, then mount the mountpoint
   read-only through `Shim.mount` (`fusermount3`); a mount failure reports
   `BLOCKED phase=mount ...` and exits nonzero;
2. create the dedicated control executor and the cached-projection service, register the fixture
   tree through public `Service` setup operations, create the `Bridge` over the service, and
   create the per-scope backing platform registry and thin `Pump.Handler`;
3. serve with `Device.runMounted` and the passthrough session configuration
   (`Backing.passthroughSessionConfig`), capturing the live fuse source in `onFuseSource` and
   propagating the negotiated protocol to the platform registry in `onNegotiated`;
4. after negotiation of `Backing.passthroughEnabled`, emit one `READY` line
   `READY pid=... mountTool=fusermount3 mountToolVersion=... protocol=7.x flags=... flags2=...
   maxStackDepth=1 passthrough=negotiated mountpoint=... pump=leanin-iosource`; if passthrough
   was not negotiated, emit `BLOCKED phase=negotiate ...` and signal stop;
5. in `onBeforeClose`, close every live kernel backing id on every scope adapter while the fuse
   source is still live;
6. on every exit path, close the control executor, bridge, and service, uninstall the signal
   handlers, and report `STATS` (handler counters, aggregated per-scope adapter snapshots, and
   service stats) plus `DONE pid=... status=ok|error cleanUnmount=ok|failed mountTool=...
   mountToolVersion=... protocol=... mountpoint=...`; exit nonzero unless status is `ok`.
-/

namespace MountedProjection

open Fuse
open LeanInFuseDevice

namespace Server

private def describeShimError : Shim.Error → String
  | .invalidArgument message => s!"invalid argument: {message}"
  | .system errno message => s!"system error (errno {errno}): {message}"
  | .helperUnavailable errno message => s!"helper unavailable (errno {errno}): {message}"
  | .helperFailed exitCode signal message =>
    s!"helper failed (exit {repr exitCode}, signal {repr signal}): {message}"
  | .protocol message => s!"protocol error: {message}"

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

private def teardownMounted (mounted : Shim.Mounted) (stop : Shim.StopDescriptor)
    (controlExec? : Option Control.Executor) (bridge? : Option CachedProjection.Bridge)
    (service? : Option CachedProjection.Service) : IO (List String) := do
  let mut errors : List String := []
  match controlExec? with
  | some exec =>
    try
      exec.close
    catch err =>
      errors := errors ++ [s!"closing control executor: {err}"]
  | none => pure ()
  match bridge? with
  | some bridge =>
    try
      bridge.close
    catch err =>
      errors := errors ++ [s!"closing bridge: {err}"]
  | none => pure ()
  match service? with
  | some service =>
    try
      service.close
    catch err =>
      errors := errors ++ [s!"closing service: {err}"]
  | none => pure ()
  match ← Shim.uninstallStopSignalHandlers with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"uninstalling signal handlers: errno {errno}"]
  match ← stop.close with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"closing stop descriptor: errno {errno}"]
  match ← Shim.unmount mounted.mountpoint (some mounted.fd) with
  | .ok () => pure ()
  | .error err => errors := errors ++ [s!"unmounting: {describeShimError err}"]
  pure errors

private def startServices (config : CachedProjection.Config) :
    IO (Except String (Control.Executor × Fixture.MetadataStore × CachedProjection.Service)) := do
  let controlResult : Except String Control.Executor ←
    try
      pure (.ok (← Control.Executor.new 2))
    catch err =>
      pure (.error s!"startup: {err}")
  match controlResult with
  | .error detail => pure (.error detail)
  | .ok controlExec =>
    let serviceResult : Except String (Fixture.MetadataStore × CachedProjection.Service) ←
      try
        let metadataStore ← Fixture.MetadataStore.new
        let service ←
          CachedProjection.Service.new config Fixture.fetcher
            (Fixture.metadataSource metadataStore)
        pure (.ok (metadataStore, service))
      catch err =>
        pure (.error s!"startup: {err}")
    match serviceResult with
    | .error detail =>
      let _ ← controlExec.close
      pure (.error detail)
    | .ok (metadataStore, service) =>
      let setupResult : Except String Unit ←
        try
          match ← controlExec.submit (Fixture.setup service) with
          | .ok () => pure (.ok ())
          | .error errno =>
            pure (.error s!"fixture-setup errno={Control.errnoToken errno}")
        catch err =>
          pure (.error s!"startup: {err}")
      match setupResult with
      | .ok () => pure (.ok (controlExec, metadataStore, service))
      | .error detail =>
        let _ ← controlExec.close
        let _ ← service.close
        pure (.error detail)

private def run (mountpoint cacheRoot controlPath reportPath : String) : IO UInt32 := do
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let abi ← Shim.abi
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
  match ← Shim.mount mountpoint "leanin-fuse-mounted-projection" with
  | .error err =>
    let _ ← stop.close
    let _ ← Shim.uninstallStopSignalHandlers
    report.emit
      s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={describeShimError err}"
    return 1
  | .ok mounted =>
    let config : CachedProjection.Config :=
      { cacheRoot := System.FilePath.mk cacheRoot, blockingWorkers := 2 }
    let startup ← startServices config
    match startup with
    | .error detail =>
      let errors ← teardownMounted mounted stop none none none
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      pure 1
    | .ok (controlExec, metadataStore, service) =>
      let bridgeResult : Except String CachedProjection.Bridge ←
        try
          pure (.ok (← CachedProjection.Bridge.new service 2))
        catch err =>
          pure (.error s!"bridge-create: {err}")
      match bridgeResult with
      | .error detail =>
        let errors ←
          teardownMounted mounted stop (some controlExec) none (some service)
        reportSafe report
          s!"ERROR phase=bridge-create mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
        for entry in errors do
          reportSafe report s!"ERROR-DETAIL {entry}"
        pure 1
      | .ok bridge =>
        let registry ← Platform.Registry.new config abi
        let protocolRef ← IO.mkRef "unknown"
        let blockedRef ← IO.mkRef (none : Option String)
        let blockedEmitted ← IO.mkRef false
        let readyEmitted ← IO.mkRef false
        let errorsRef ← IO.mkRef ([] : List String)
        let ctx : Context :=
          { abi := abi
            bridge := bridge
            service := service
            metadataStore := metadataStore
            registry := registry
            controlExec := controlExec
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
          let errors ←
            teardownMounted mounted stop (some controlExec) (some bridge) (some service)
          reportSafe report
            s!"ERROR phase=handler-create mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
          for entry in errors do
            reportSafe report s!"ERROR-DETAIL {entry}"
          pure 1
        | .ok (handler, stats) =>
          let hooks : Pump.Hooks :=
            { onFuseSource := fun source =>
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
          let pumpResult ←
            try
              Device.runMounted mounted stop pumpConfig handler hooks
            catch err =>
              pure (.error (.cleanupFailed s!"exception: {err}"))
          match ← Shim.uninstallStopSignalHandlers with
          | .ok () => pure ()
          | .error errno =>
            errorsRef.modify fun entries => entries ++ [s!"uninstall signals: errno {errno}"]
          try
            controlExec.close
          catch err =>
            errorsRef.modify fun entries => entries ++ [s!"closing control executor: {err}"]
          try
            bridge.close
          catch err =>
            errorsRef.modify fun entries => entries ++ [s!"closing bridge: {err}"]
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
            s!"STATS pid={pid} opensBacking={handled.opensBacking} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} controlApplied={handled.controlApplied} scopes={aggregate.scopes} scopesNegotiated={aggregate.negotiatedScopes} kernelOpens={aggregate.kernelOpens} reuses={aggregate.reuses} kernelCloses={aggregate.kernelCloses} closeFailures={aggregate.closeFailures} adapterRegisterFailures={aggregate.adapterRegisterFailures} adapterReleases={aggregate.adapterReleases} activeEntries={aggregate.activeEntries} activeHandles={aggregate.activeHandles} fetches={serviceSnap.fetches} cacheHits={serviceSnap.cacheHits} fetchFailures={serviceSnap.fetchFailures} metadataLoads={serviceSnap.metadataLoads} metadataPersists={serviceSnap.metadataPersists} readOnlyRefusals={serviceSnap.readOnlyRefusals}"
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
