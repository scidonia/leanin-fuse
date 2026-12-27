import Fuse
import Fuse.Mem
import LeanInFuseDevice
import ExtendedMounted.Fixture
import ExtendedMounted.Report

/-!
# `ExtendedMounted.PassthroughServer`

The mounted extended-operation passthrough server. It builds the deterministic mixed `Fuse.Mem`
fixture tree with `backing.txt` as its writable backing entry (logical id `1`, declared size read
from the supplied host backing file), creates the state, blocking runner, per-session
`Backing.Adapter`, and `LeanInFuseDevice.Passthrough.handlerWithStats` handler before mounting,
and drives `LeanInFuseDevice.Device.runMountedAsync` with `MountOptions` (`fsname :=
"leanin-fuse-extended-mounted"`, `writable := true`) on one explicit caller-owned entry
`LeanIn.Sched.Executor` and carrier loop. The adapter's `openBacking` opens the host backing path
writable through `Shim.openWritable` for logical id `1`.

Startup and request flow:

1. read the host backing file to obtain its declared size (a missing or unreadable backing file
   reports `ERROR phase=backing-file ...` and exits nonzero before mounting);
2. create the single caller-owned entry `LeanIn.Sched.Executor` and the stop descriptor, and
   install SIGINT/SIGTERM handlers on the stop descriptor;
3. create the shared `Std.Mutex Fuse.Mem.State` mixed tree, the blocking runner for adapter
   registration and release, the per-session `Backing.Adapter` (its raw-fd ioctls run through the
   live fuse `Source` captured in `Pump.Hooks.onFuseSource`, `closeBacking` closes through
   `Shim.closeFd`), the `Passthrough.handlerWithStats` handler, and the per-opcode
   extended-operation counter preserving `handle`/`forget` and clearing only
   `Fuse.fattrLockowner` on `SETATTR`, all before mounting; a pre-mount startup failure closes the
   stop descriptor once, uninstalls the signal handlers, shuts down the server resources, reports
   `ERROR phase=startup ...` with any `ERROR-DETAIL` diagnostics, and exits nonzero without
   unmounting;
4. drive `Device.runMountedAsync` with `MountOptions` inside
   `LeanIn.Runtime.withCarrierLoop` / `LeanIn.Runtime.runOn` on that executor, so the device
   mounts the mountpoint writable through `fusermount3` and every pump source binds to the
   calling carrier; serve with the passthrough session configuration
   (`Backing.passthroughSessionConfig`, extended with `FUSE_ATOMIC_O_TRUNC`,
   `FUSE_DO_READDIRPLUS`, and `Fuse.setxattrExt`), recording negotiation in `onNegotiated`,
   emitting one `READY` line when `Backing.passthroughEnabled` holds (or
   `BLOCKED phase=negotiate ...` and signaling stop otherwise), and closing every live kernel
   backing id in `onBeforeClose` while the fuse source is still live;
5. a registration refusal with `EPERM` (errno `1`) records one exact nonterminal
   `BLOCKED phase=backing-open errno=1 detail=<described error> mountTool=fusermount3
   protocol=<7.x> mountpoint=<mnt>` line, returns the mapped errno to the caller, and keeps
   serving userspace requests in the same mount; every other registration or handler failure is
   recorded as `ERROR-DETAIL` and yields `DONE status=error` with a nonzero exit;
6. stop the carrier runtime with `LeanIn.Runtime.Io.stop` and uninstall the signal handlers
   immediately after the carrier block; the device owns closing the stop descriptor and
   unmounting once. On a mount failure, shut down the server-owned blocking runner and adapter,
   emit `BLOCKED phase=mount ...` once (no `DONE`) with the device detail verbatim, and exit
   nonzero. On every other outcome, shut down the blocking runner, close the adapter, and report
   `STATS` (extended-opcode counts, handler counters, and the adapter snapshot) plus `DONE
   pid=... status=ok|error cleanUnmount=ok|failed mountTool=... mountToolVersion=... protocol=...
   mountpoint=...`; exit `0` only when the unmount is clean and only the expected nonfatal `EPERM`
   refusal was recorded.
-/

namespace ExtendedMounted

open Fuse
open LeanInFuseDevice

namespace PassthroughServer

private def fuseAtomicOTrunc : UInt32 := 8
private def fuseDoReaddirplus : UInt32 := 8192

/-- Per-opcode counters for the extended-operation surface reported in `STATS`. -/
structure OpcodeStats where
  readdirplus : Nat := 0
  readlink : Nat := 0
  getxattr : Nat := 0
  listxattr : Nat := 0
  statx : Nat := 0
  lseek : Nat := 0
  fsyncdir : Nat := 0
  symlink : Nat := 0
  link : Nat := 0
  mknod : Nat := 0
  setxattr : Nat := 0
  removexattr : Nat := 0
  fallocate : Nat := 0
  copyFileRange : Nat := 0
  deriving Repr, BEq, Inhabited

private def opcodeFields (ops : OpcodeStats) : String :=
  s!"readdirplus={ops.readdirplus} readlink={ops.readlink} getxattr={ops.getxattr} listxattr={ops.listxattr} statx={ops.statx} lseek={ops.lseek} fsyncdir={ops.fsyncdir} symlink={ops.symlink} link={ops.link} mknod={ops.mknod} setxattr={ops.setxattr} removexattr={ops.removexattr} fallocate={ops.fallocate} copy_file_range={ops.copyFileRange}"

private def statsFields (handled : Passthrough.Stats) (adapterSnap : Backing.Snapshot) : String :=
  s!"opensBacking={handled.opensBacking} opensBackingWritable={handled.opensBackingWritable} opensVirtual={handled.opensVirtual} readsBacking={handled.readsBacking} readsVirtual={handled.readsVirtual} writeRequests={handled.writeRequests} userspaceWrites={handled.userspaceWrites} backingWriteRefusals={handled.backingWriteRefusals} metadataRequests={handled.metadataRequests} releases={handled.releases} deniedOpens={handled.deniedOpens} registerFailures={handled.registerFailures} releaseFailures={handled.releaseFailures} " ++
  s!"kernelOpens={adapterSnap.kernelOpens} reuses={adapterSnap.reuses} kernelCloses={adapterSnap.kernelCloses} closeFailures={adapterSnap.closeFailures} activeEntries={adapterSnap.activeEntries} activeHandles={adapterSnap.activeHandles} adapterRegisterFailures={adapterSnap.registerFailures} adapterReleases={adapterSnap.releases}"

private def bumpOpcode (ops : Std.Mutex OpcodeStats) (body : RequestBody) : IO Unit :=
  ops.atomically do
    let current ← get
    let next :=
      match body with
      | .readdirplus _ =>
        { current with readdirplus := current.readdirplus + 1 }
      | .readlink =>
        { current with readlink := current.readlink + 1 }
      | .getxattr _ _ =>
        { current with getxattr := current.getxattr + 1 }
      | .listxattr _ =>
        { current with listxattr := current.listxattr + 1 }
      | .statx _ =>
        { current with statx := current.statx + 1 }
      | .lseek _ =>
        { current with lseek := current.lseek + 1 }
      | .fsyncdir _ =>
        { current with fsyncdir := current.fsyncdir + 1 }
      | .symlink _ _ =>
        { current with symlink := current.symlink + 1 }
      | .link _ _ =>
        { current with link := current.link + 1 }
      | .mknod _ _ =>
        { current with mknod := current.mknod + 1 }
      | .setxattr _ _ _ =>
        { current with setxattr := current.setxattr + 1 }
      | .removexattr _ =>
        { current with removexattr := current.removexattr + 1 }
      | .fallocate _ =>
        { current with fallocate := current.fallocate + 1 }
      | .copyFileRange _ =>
        { current with copyFileRange := current.copyFileRange + 1 }
      | _ => current
    set next

/-- Clear only `Fuse.fattrLockowner` from a `SETATTR` valid mask before delegating; the writable
`Fuse.Mem` handler refuses that context bit on open-handle truncates. -/
private def normalizeRequest (request : Fuse.Request) : Fuse.Request :=
  match request.body with
  | .setattr setattr =>
    if (setattr.valid &&& Fuse.fattrLockowner) != 0 then
      { request with
        body := .setattr
          { setattr with valid := setattr.valid &&& ~~~Fuse.fattrLockowner } }
    else request
  | _ => request

/-- Wrap the passthrough handler with the extended-opcode counter while preserving its
`handle`/`forget` delegation. -/
private def wrapHandler (raw : Pump.Handler) (ops : Std.Mutex OpcodeStats) : Pump.Handler :=
  { handle := fun request context => do
      LeanIn.Task.Async.ofIO (bumpOpcode ops request.body)
      raw.handle (normalizeRequest request) context
    forget := raw.forget }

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

private structure Running where
  state : Std.Mutex Fuse.Mem.State
  blocking : Pump.BlockingRunner
  adapter : Backing.Adapter
  handler : Pump.Handler
  stats : Passthrough.StatsCell
  ops : Std.Mutex OpcodeStats

def run (mountpoint backingPath reportPath : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let report ← Reporter.new reportPath
  let pid ← IO.Process.getPID
  let backingBytes ←
    try IO.FS.readBinFile backingPath
    catch err =>
      reportSafe report
        s!"ERROR phase=backing-file mountTool={Shim.mountTool} mountpoint={mountpoint} detail={toString err}"
      return 1
  let backingSize := UInt64.ofNat backingBytes.size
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
      pure (.ok (← Std.Mutex.new (Fixture.passthroughState backingSize)))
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
  let opsResult : Except String (Std.Mutex OpcodeStats) ←
    try
      pure (.ok (← Std.Mutex.new ({} : OpcodeStats)))
    catch err =>
      pure (.error s!"startup: {err}")
  let ops ←
    match opsResult with
    | .error detail =>
      let errors ← shutdownBeforeRun stop none none
      reportSafe report
        s!"ERROR phase=startup mountTool={Shim.mountTool} mountpoint={mountpoint} detail={detail}"
      for entry in errors do
        reportSafe report s!"ERROR-DETAIL {entry}"
      return 1
    | .ok ops => pure ops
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
        if key == Backing.logicalIdKey Fixture.backingLogicalId then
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
      pure (.ok (wrapHandler rawHandler ops, stats))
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

  let running : Running :=
    { state := state, blocking := blocking, adapter := adapter,
      handler := handler, stats := stats, ops := ops }
  let hooks : Pump.Hooks :=
    { onFuseSource := fun source => sourceRef.set (some source)
      onNegotiated := fun protocol => do
        let text := s!"{protocol.major}.{protocol.minor}"
        protocolRef.set text
        Backing.Adapter.setProtocol adapter protocol.flags protocol.flags2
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
          (Device.runMountedAsync options stop pumpConfig running.handler hooks)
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
      Pump.BlockingRunner.shutdown running.blocking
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
    Pump.BlockingRunner.shutdown running.blocking
  catch err =>
    errorsRef.modify fun entries => entries ++ [s!"shutting down blocking runner: {err}"]
  match ← Backing.Adapter.closeAll adapter with
  | .ok () => pure ()
  | .error err => errorsRef.modify fun entries => entries ++ [s!"closing adapters: {Backing.Error.describe err}"]
  let listedResult ← mountpointListed mountpoint
  let handled ← Passthrough.StatsCell.snapshot running.stats
  let adapterSnap ← Backing.Adapter.snapshot adapter
  let opsSnap ← running.ops.atomically do pure (← get)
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
    s!"STATS pid={pid} {opcodeFields opsSnap} {statsFields handled adapterSnap}"
  report.emit
    s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
  for detail in details do
    reportSafe report s!"ERROR-DETAIL {detail}"
  pure (if status == "ok" then 0 else 1)

end PassthroughServer

end ExtendedMounted
