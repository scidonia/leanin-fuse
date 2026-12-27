import Fuse
import LeanInFuseDevice
import WritableMounted.Report

/-!
# `WritableMounted.PassthroughServer`

The mounted writable kernel-passthrough server. It builds a writable mixed tree over `Fuse.Mem`
(a writable root directory, a writable backing entry `backing.txt` whose logical backing id is
bound to the supplied host backing path, a writable virtual file `virtual.txt`, and a writable
directory `sub`), creates the state, blocking runner, per-session `Backing.Adapter`, and
`LeanInFuseDevice.Passthrough.handlerWithStats` handler before mounting, and drives
`LeanInFuseDevice.Device.runMountedAsync` with `MountOptions` (`fsname :=
"leanin-fuse-writable-mounted"`, `writable := true`) on one explicit caller-owned entry
`LeanIn.Sched.Executor` and carrier loop. The adapter's `openBacking` opens the host backing path
writable through `Shim.openWritable` for logical id 1, its raw-fd ioctls run through the live
fuse `Source` captured by `Pump.Hooks.onFuseSource`, and `closeBacking` closes through
`Shim.closeFd`. Negotiation is recorded from `Pump.Hooks.onNegotiated`; `onBeforeClose` closes
every live kernel backing id while the fuse source is still live.

A writable `SETATTR` request has `Fuse.fattrLockowner` cleared before delegation, and the session
negotiates `Backing.passthroughSessionConfig` plus `FUSE_ATOMIC_O_TRUNC`.

A pre-mount startup failure closes the stop descriptor once, uninstalls the signal handlers,
shuts down the server resources, reports `ERROR phase=startup ...`, and exits nonzero without
unmounting. A mount failure shuts down the blocking runner and adapter, reports
`BLOCKED phase=mount ...` once with the device detail verbatim (no `DONE`), and exits nonzero; the
device owns closing the stop descriptor and unmounting once.

A backing registration failure with `EPERM` (errno 1, the missing initial-namespace
`CAP_SYS_ADMIN` refusal) is recorded once as an exact
`BLOCKED phase=backing-open errno=1 detail=<described error> mountTool=fusermount3 protocol=<7.x>
mountpoint=<mnt>` line, the failed open returns its mapped errno, and the server keeps running
and serving userspace requests in the same mount. Every other registration or handler error is
recorded and makes `DONE status=error` with a nonzero exit. On a privileged host the same write
open registers a kernel backing descriptor and writes to `backing.txt` are kernel-mapped to the
host backing file.

Usage: `leanin-fuse-writable-mounted passthrough <mountpoint> <backing-path> <report-path>`
-/

namespace WritableMounted

open Fuse
open Fuse.Provider
open LeanInFuseDevice

namespace PassthroughServer

private def virtualBytes : ByteArray := "hello from virtual passthrough tree\n".toUTF8

private def backingLogicalId : Int32 := 1

/-- `FUSE_ATOMIC_O_TRUNC` from `<linux/fuse.h>`. -/
private def fuseAtomicOTrunc : UInt32 := 8

private def fileAttr (size : UInt64) (mode : UInt32) : Fuse.Projection.NodeAttr :=
  { ino := 0
    size := size
    mode := mode
    nlink := 1
    uid := 0
    gid := 0
    mtime := 0
    mtimeNsec := 0 }

private def dirAttr (mode : UInt32) : Fuse.Projection.NodeAttr :=
  { ino := 0
    size := 0
    mode := mode
    nlink := 2
    uid := 0
    gid := 0
    mtime := 0
    mtimeNsec := 0 }

private def backingEntry (size : UInt64) : Fuse.Provider.Entry :=
  { path := ["backing.txt"]
    kind := .backing backingLogicalId
    attr := fileAttr size 438 -- 0o666
    openPolicy := .mode
    writable := true }

private def virtualEntry : Fuse.Provider.Entry :=
  { path := ["virtual.txt"]
    kind := .virtual { version := 1, data := virtualBytes }
    attr := fileAttr (UInt64.ofNat virtualBytes.size) 438 -- 0o666
    openPolicy := .mode
    writable := true }

private def dirEntry (path : List String) (mode : UInt32) : Fuse.Provider.Entry :=
  { path := path
    kind := .directory
    attr := dirAttr mode
    openPolicy := .mode
    writable := true }

private def treeState (backingSize : UInt64) : Fuse.Mem.State :=
  let s0 := Fuse.Mem.empty
  let s1 := Fuse.Mem.putBaseEntry s0 (dirEntry [] 511) -- 0o777 writable root
  let s2 := Fuse.Mem.putBaseEntry s1 (backingEntry backingSize)
  let s3 := Fuse.Mem.putBaseEntry s2 virtualEntry
  Fuse.Mem.putBaseEntry s3 (dirEntry ["sub"] 493) -- 0o755 writable sub directory

private def reportSafe (report : Reporter) (line : String) : IO Unit := do
  try
    report.emit line
  catch err =>
    IO.eprintln s!"report error: {err}"

/-- Whether a backing adapter error is a registration failure (as opposed to a release/unmount
close failure). -/
private def isRegistrationError : Backing.Error → Bool
  | .notNegotiated => true
  | .duplicateHandle _ => true
  | .nodeConflict _ _ _ => true
  | .openBackingFailed _ _ => true
  | .registerFailed _ _ _ => true
  | .closeBackingFailed _ _ _ _ => true
  | .closeFailed _ _ => false
  | .closeAllFailed _ => false

/-- Clear only `Fuse.fattrLockowner` from a `SETATTR` valid mask before delegating; the writable
`Fuse.Mem` handler refuses that context bit on open-handle truncates. -/
private def clearLockowner (handler : Pump.Handler) : Pump.Handler :=
  { handle := fun request context =>
      let normalized :=
        match request.body with
        | .setattr setattr =>
          if (setattr.valid &&& Fuse.fattrLockowner) != 0 then
            { request with
              body := .setattr
                { setattr with valid := setattr.valid &&& ~~~Fuse.fattrLockowner } }
          else request
        | _ => request
      handler.handle normalized context
    forget := handler.forget }

private def containsSubstr (text needle : String) : Bool :=
  (text.splitOn needle).length > 1

/-- Clean up server-owned resources and the stop descriptor after a pre-mount failure. No mount
occurred, so the device is never entered and no unmount is needed; the stop descriptor is closed
once and the signal handlers are uninstalled. -/
private def shutdownBeforeRun (stop : Shim.StopDescriptor)
    (blocking? : Option Pump.BlockingRunner)
    (adapter? : Option Backing.Adapter) : IO (List String) := do
  let mut errors : List String := []
  match blocking? with
  | some blocking =>
    try
      Pump.BlockingRunner.shutdown blocking
    catch err =>
      errors := errors ++ [s!"shutting down blocking runner: {err}"]
  | none => pure ()
  match adapter? with
  | some adapter =>
    match ← Backing.Adapter.closeAll adapter with
    | .ok () => pure ()
    | .error err => errors := errors ++ [s!"closing adapters: {Backing.Error.describe err}"]
  | none => pure ()
  match ← stop.close with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"closing stop descriptor: errno {errno}"]
  match ← Shim.uninstallStopSignalHandlers with
  | .ok () => pure ()
  | .error errno => errors := errors ++ [s!"uninstalling signal handlers: errno {errno}"]
  pure errors

def run (mountpoint backingPath reportPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let backingBytes ←
    try IO.FS.readFile backingPath
    catch err =>
      reportSafe report
        s!"ERROR phase=backing-file mountTool={Shim.mountTool} mountpoint={mountpoint} detail={toString err}"
      return 1
  let backingSize := UInt64.ofNat backingBytes.toUTF8.size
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
  let stateResult : Except String (Std.Mutex Fuse.Mem.State) ←
    try
      pure (.ok (← Std.Mutex.new (treeState backingSize)))
    catch err =>
      pure (.error s!"startup: {err}")
  let state ←
    match stateResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop none none
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      return 1
    | .ok state => pure state
  let sourceRef ← IO.mkRef (none : Option Source)
  let protocolRef ← IO.mkRef "unknown"
  let fatalBlockedRef ← IO.mkRef (none : Option String)
  let expectedBlockedRef ← IO.mkRef false
  let blockedEmitted ← IO.mkRef false
  let readyEmitted ← IO.mkRef false
  let errorsRef ← IO.mkRef ([] : List String)

  let platform : Backing.Platform :=
    { abi := abi
      ioctl := fun request arg => do
        match ← sourceRef.get with
        | none => pure (.error 9) -- EBADF until the live fuse source is captured
        | some source => source.ioctl request arg
      openBacking := fun key => do
        if key == Backing.logicalIdKey backingLogicalId then
          Shim.openWritable backingPath
        else
          pure (.error 2) -- ENOENT for an unknown model logical backing id
      closeBacking := fun fd => Shim.closeFd fd }

  let onAdapterError : Backing.Error → IO Unit := fun err => do
    let detail := Backing.Error.describe err
    if isRegistrationError err then
      let errno := Backing.Error.toErrno err
      if errno == 1 then
        expectedBlockedRef.set true
        let first ← blockedEmitted.modifyGet fun emitted => (emitted, true)
        if !first then
          let protocol ← protocolRef.get
          reportSafe report
            s!"BLOCKED phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={mountpoint}"
        else pure ()
      else
        errorsRef.modify fun entries => entries ++ [detail]
        let _ ← stop.signal
    else
      errorsRef.modify fun entries => entries ++ [detail]

  let blockingResult : Except String Pump.BlockingRunner ←
    try
      pure (.ok (← Pump.BlockingRunner.new 2))
    catch err =>
      pure (.error s!"startup: {err}")
  let blocking ←
    match blockingResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop none none
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      return 1
    | .ok blocking => pure blocking
  let adapterResult : Except String Backing.Adapter ←
    try
      pure (.ok (← Backing.Adapter.new platform (negotiated := false)
        (onError := some onAdapterError)))
    catch err =>
      pure (.error s!"startup: {err}")
  let adapter ←
    match adapterResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop (some blocking) none
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      return 1
    | .ok adapter => pure adapter
  let handlerResult : Except String (Pump.Handler × Passthrough.StatsCell) ←
    try
      let (rawHandler, stats) ←
        Passthrough.handlerWithStats state adapter abi (blocking := some blocking)
      pure (.ok (clearLockowner rawHandler, stats))
    catch err =>
      pure (.error s!"startup: {err}")
  let (handler, stats) ←
    match handlerResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop (some blocking) (some adapter)
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      return 1
    | .ok pair => pure pair

  let hooks : Pump.Hooks :=
    { onFuseSource := fun source => sourceRef.set (some source)
      onNegotiated := fun protocol => do
        let text := s!"{protocol.major}.{protocol.minor}"
        protocolRef.set text
        Backing.Adapter.setProtocol adapter protocol.flags protocol.flags2
          protocol.maxStackDepth
        let negotiated := Backing.passthroughEnabled abi protocol.flags protocol.flags2
          protocol.maxStackDepth
        if negotiated then
          let first ← readyEmitted.modifyGet fun emitted => (emitted, true)
          if !first then
            try
              report.emit
                s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} passthrough=negotiated mode=writable mountpoint={mountpoint} pump=leanin-iosource"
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
            fatalBlockedRef.set (some textBlocked)
            try
              report.emit s!"BLOCKED {textBlocked}"
            catch err =>
              errorsRef.modify fun entries => entries ++ [s!"report: {err}"]
            let _ ← stop.signal
          else pure ()
      onBeforeClose := do
        match ← Backing.Adapter.closeAll adapter with
        | .ok () => pure (.ok ())
        | .error err => pure (.error (Backing.Error.describe err)) }
  let baseSessionConfig := Backing.passthroughSessionConfig abi
  let sessionConfig : Fuse.Session.Config :=
    { baseSessionConfig with supportedFlags := abi.fuseInitExt ||| fuseAtomicOTrunc }
  let pumpConfig : Pump.Config :=
    { maxInFlight := 16
      maxQueuedReplies := 16
      sessionConfig := sessionConfig }
  let options : Device.MountOptions :=
    { mountpoint := mountpoint
      fsname := "leanin-fuse-writable-mounted"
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
      errorsRef.modify fun entries => entries ++ [s!"shutting down blocking runner: {err}"]
    match ← Backing.Adapter.closeAll adapter with
    | .ok () => pure ()
    | .error err =>
      errorsRef.modify fun entries => entries ++ [s!"closing adapters: {Backing.Error.describe err}"]
    reportSafe report
      s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={detail}"
    return 1
  | _ => pure ()
  try
    Pump.BlockingRunner.shutdown blocking
  catch err =>
    errorsRef.modify fun entries => entries ++ [s!"shutting down blocking runner: {err}"]
  let listedResult ← mountpointListed mountpoint
  let handled ← Passthrough.StatsCell.snapshot stats
  let adapterSnap ← Backing.Adapter.snapshot adapter
  let mut details := ← errorsRef.get
  let expectedBlocked ← expectedBlockedRef.get
  match handled.lastError with
  | some detail =>
    let isExpectedRefusal := expectedBlocked &&
      containsSubstr detail "registering backing file for logical id 1 failed: errno 1"
    if !isExpectedRefusal then
      details := details ++ [s!"handler: {detail}"]
  | none => pure ()
  match ← fatalBlockedRef.get with
  | some blocked => details := details ++ [s!"blocked: {blocked}"]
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
  let fatalBlocked ← fatalBlockedRef.get
  let status :=
    if unmountClean && fatalBlocked.isNone && details.isEmpty then "ok" else "error"
  let cleanText := if unmountClean then "ok" else "failed"
  let protocol ← protocolRef.get
  report.emit
    s!"STATS pid={pid} opensBacking={handled.opensBacking} opensBackingWritable={handled.opensBackingWritable} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} writeRequests={handled.writeRequests} userspaceWrites={handled.userspaceWrites} backingWriteRefusals={handled.backingWriteRefusals} kernelOpens={adapterSnap.kernelOpens} reuses={adapterSnap.reuses} kernelCloses={adapterSnap.kernelCloses} activeEntries={adapterSnap.activeEntries} activeHandles={adapterSnap.activeHandles} closeFailures={adapterSnap.closeFailures}"
  report.emit
    s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
  for detail in details do
    reportSafe report s!"ERROR-DETAIL {detail}"
  pure (if status == "ok" then 0 else 1)

end PassthroughServer

end WritableMounted
