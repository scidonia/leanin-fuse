import Fuse
import LeanInFuseDevice
import WritableProjection
import ExtendedMounted.Fixture
import ExtendedMounted.Platform
import ExtendedMounted.ProjectionHandler
import ExtendedMounted.Report

/-!
# `ExtendedMounted.ProjectionServer`

The mounted extended-operation projection server. It creates `WritableProjection.Service` over
the deterministic file-backed fixture rooted at the supplied state root (cache root
`<state-root>/cache`), drives `LeanInFuseDevice.Device.runMountedAsync` with `MountOptions`
(`fsname := "leanin-fuse-extended-mounted"`, `writable := true`) on one explicit caller-owned
entry `LeanIn.Sched.Executor` and carrier loop, serves the requests through the single LeanIn
`IoSource` pump, and reports the machine-readable mounted protocol on stdout and the report file.

Usage:

```
leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>
```

Startup and request flow:

1. create the cache root, the single caller-owned entry `LeanIn.Sched.Executor` and the stop
   descriptor, and install SIGINT/SIGTERM handlers on the stop descriptor;
2. create the fixture store, the writable-projection service over the file-backed fixture and
   state-root cache, the blocking runner used for fixture metadata record writes and backing
   adapter registration/release, the per-scope backing adapter registry, and the thin async
   `Pump.Handler` before mounting; a pre-mount startup or handler-creation failure closes the
   stop descriptor once, uninstalls the signal handlers, shuts down the server resources, reports
   `ERROR phase=startup|handler-create ...` with any `ERROR-DETAIL` diagnostics, and exits
   nonzero without unmounting;
3. drive `Device.runMountedAsync` with `MountOptions` inside
   `LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` on that executor, so the device
   mounts the mountpoint writable through `fusermount3` and every pump source binds to the
   calling carrier; register the fixture entries through public `Service.putBaseEntry`
   operations in `Pump.Hooks.onStart` on the pump runtime, so no second executor or carrier set
   exists;
4. serve with the passthrough session configuration (`Backing.passthroughSessionConfig`,
   extended with `FUSE_ATOMIC_O_TRUNC`, `FUSE_DO_READDIRPLUS`, and `Fuse.setxattrExt`),
   capturing the live fuse source in `onFuseSource`, propagating the negotiated protocol to the
   backing registry in `onNegotiated`, and closing every live kernel backing id in
   `onBeforeClose` while the fuse source is still live;
5. after negotiation of `Backing.passthroughEnabled`, emit one `READY` line
   `READY pid=... mountTool=fusermount3 mountToolVersion=... protocol=7.x flags=... flags2=...
   maxStackDepth=... passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=...`;
   if passthrough was not negotiated, emit `BLOCKED phase=negotiate ...` and signal stop;
6. stop the carrier runtime with `LeanIn.Runtime.Io.stop` and uninstall the signal handlers
   immediately after the carrier block; the device owns closing the stop descriptor and
   unmounting once. On a mount failure, shut down the server-owned blocking runner, close the
   service, close the backing adapters, emit `BLOCKED phase=mount ...` once (no `DONE`) with the
   device detail verbatim, and exit nonzero. On every other outcome, shut down the blocking
   runner, close the service idempotently, close any remaining backing adapters, and report
   `STATS` (extended-opcode counts, handler counters, aggregated adapter snapshot, and service
   counters) plus `DONE pid=... status=ok|error cleanUnmount=ok|failed mountTool=...
   mountToolVersion=... protocol=... mountpoint=...`; exit nonzero unless status is `ok`. A
   recorded expected `BLOCKED phase=backing-open errno=1 ...` refusal on an unprivileged host is
   nonfatal once unmount is clean: the `BLOCKED` line and the `STATS` counters preserve the
   refusal honestly.
-/

namespace ExtendedMounted

open Fuse
open LeanInFuseDevice

namespace ProjectionServer

private def fuseAtomicOTrunc : UInt32 := 8
private def fuseDoReaddirplus : UInt32 := 8192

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
    (service? : Option WritableProjection.Service) : IO (List String) := do
  let mut errors : List String := []
  match blocking? with
  | some blocking =>
    try
      Pump.BlockingRunner.shutdown blocking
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

private def startServices (stateRoot : String) (config : WritableProjection.Config) :
    IO (Except String
      (Fixture.Store × WritableProjection.Service × Pump.BlockingRunner)) := do
  let storeResult : Except String Fixture.Store ←
    try
      pure (.ok (← Fixture.Store.new (System.FilePath.mk stateRoot)))
    catch err =>
      pure (.error s!"startup: {err}")
  match storeResult with
  | .error detail => pure (.error detail)
  | .ok store =>
    let serviceResult : Except String WritableProjection.Service ←
      try
        pure (.ok (← WritableProjection.Service.new config
          (Fixture.remote store) (Fixture.metadataSource store)))
      catch err =>
        pure (.error s!"startup: {err}")
    match serviceResult with
    | .error detail => pure (.error detail)
    | .ok service =>
      let blockingResult : Except String Pump.BlockingRunner ←
        try
          pure (.ok (← Pump.BlockingRunner.new 2))
        catch err =>
          pure (.error s!"startup: {err}")
      match blockingResult with
      | .ok blocking => pure (.ok (store, service, blocking))
      | .error detail =>
        let _ ← service.close
        pure (.error detail)

def run (mountpoint stateRoot reportPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let cacheRoot : System.FilePath := System.FilePath.mk stateRoot / "cache"
  let cacheReady : Except String Unit ←
    try
      IO.FS.createDirAll cacheRoot
      pure (.ok ())
    catch err =>
      pure (.error s!"creating cache root {cacheRoot}: {err}")
  match cacheReady with
  | .error detail =>
    reportSafe report
      s!"ERROR phase=state-root mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
    return 1
  | .ok () => pure ()
  let abi ← Shim.abi
  let stop ←
    match ← Shim.StopDescriptor.create with
    | .ok stop => pure stop
    | .error errno =>
      reportSafe report
        s!"ERROR phase=stop-create mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
      return 1
  match ← stop.installSignalHandlers with
  | .error errno =>
    let _ ← stop.close
    reportSafe report
      s!"ERROR phase=signal-install mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
    return 1
  | .ok () => pure ()
  let toolVersion ←
    try Shim.mountToolVersion
    catch err => pure s!"unavailable({err})"
  let config : WritableProjection.Config :=
    { cacheRoot := cacheRoot, blockingWorkers := 2 }
  let setupResult ← startServices stateRoot config
  match setupResult with
  | .error detail =>
    let errors ← shutdownBeforeRun stop none none
    reportSafe report
      s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
    for entry in errors do
      reportSafe report s!"ERROR-DETAIL {entry}"
    pure 1
  | .ok (_store, service, blocking) =>
    let registry ← Platform.Registry.new config abi
    let protocolRef ← IO.mkRef "unknown"
    let blockedRef ← IO.mkRef (none : Option String)
    let blockedEmitted ← IO.mkRef false
    let backingBlockedEmitted ← IO.mkRef false
    let readyEmitted ← IO.mkRef false
    let errorsRef ← IO.mkRef ([] : List String)
    let ctx : Context :=
      { abi := abi
        service := service
        registry := registry
        blocking := blocking
        report := report
        stop := stop
        mountpoint := mountpoint
        protocolRef := protocolRef
        backingBlockedEmitted := backingBlockedEmitted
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
                pure (.error s!"fixture-setup errno={repr errno}")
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
                    s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} passthrough=negotiated mode=writable pump=leanin-iosource mountpoint={mountpoint}"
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
      let baseSessionConfig := Backing.passthroughSessionConfig abi
      let sessionConfig : Fuse.Session.Config :=
        { baseSessionConfig with
            supportedFlags :=
              baseSessionConfig.supportedFlags ||| fuseAtomicOTrunc ||| fuseDoReaddirplus |||
                Fuse.setxattrExt }
      let pumpConfig : Pump.Config :=
        { maxInFlight := 16
          maxQueuedReplies := 16
          sessionConfig := sessionConfig }
      let options : Device.MountOptions :=
        { mountpoint := mountpoint
          fsname := "leanin-fuse-extended-mounted"
          writable := true }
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
        match ← Platform.Registry.closeAll registry with
        | .ok () => pure ()
        | .error detail =>
          errorsRef.modify fun entries => entries ++ [s!"closing adapters: {detail}"]
        reportSafe report
          s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={detail}"
        return 1
      | _ => pure ()
      try
        Pump.BlockingRunner.shutdown blocking
      catch err =>
        errorsRef.modify fun entries => entries ++ [s!"shutting down blocking runner: {err}"]
      try
        service.close
      catch err =>
        errorsRef.modify fun entries => entries ++ [s!"closing service: {err}"]
      match ← Platform.Registry.closeAll registry with
      | .ok () => pure ()
      | .error detail =>
        errorsRef.modify fun entries => entries ++ [s!"closing adapters: {detail}"]
      let listedResult ← mountpointListed mountpoint
      let handled ← StatsCell.snapshot stats
      let serviceSnap ← WritableProjection.Service.stats service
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

end ProjectionServer

end ExtendedMounted
