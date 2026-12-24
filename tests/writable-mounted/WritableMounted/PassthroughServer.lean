import Fuse
import LeanInFuseDevice
import WritableMounted.Report

/-!
# `WritableMounted.PassthroughServer`

The mounted writable kernel-passthrough server. It builds a writable mixed tree over `Fuse.Mem`
(a writable root directory, a writable backing entry `backing.txt` whose logical backing id is
bound to the supplied host backing path, a writable virtual file `virtual.txt`, and a writable
directory `sub`), mounts the mountpoint writable through `Shim.mountWritable`, and serves requests
through `LeanInFuseDevice.Device.runMounted` with `LeanInFuseDevice.Passthrough.handlerWithStats`
over the `Fuse.Mem` tree and a `Backing.Adapter`. The adapter's `openBacking` opens the host
backing path writable through `Shim.openWritable` for logical id 1, its raw-fd ioctls run through
the live fuse `Source` captured by `Pump.Hooks.onFuseSource`, and `closeBacking` closes through
`Shim.closeFd`. Negotiation is recorded from `Pump.Hooks.onNegotiated`; `onBeforeClose` closes
every live kernel backing id while the fuse source is still live.

A writable `SETATTR` request has `Fuse.fattrLockowner` cleared before delegation, and the session
negotiates `Backing.passthroughSessionConfig` plus `FUSE_ATOMIC_O_TRUNC`.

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

private def describeShimError : Shim.Error → String
  | .invalidArgument message => s!"invalid argument: {message}"
  | .system errno message => s!"system error (errno {errno}): {message}"
  | .helperUnavailable errno message => s!"helper unavailable (errno {errno}): {message}"
  | .helperFailed exitCode signal message =>
    s!"helper failed (exit {repr exitCode}, signal {repr signal}): {message}"
  | .protocol message => s!"protocol error: {message}"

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

def run (mountpoint backingPath reportPath : String) : IO UInt32 := do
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
  match ← Shim.mountWritable mountpoint "leanin-fuse-writable-mounted" with
  | .error err =>
    let _ ← stop.close
    let _ ← Shim.uninstallStopSignalHandlers
    reportSafe report
      s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={describeShimError err}"
    return 1
  | .ok mounted =>
    let state ← Std.Mutex.new (treeState backingSize)
    let sourceRef ← IO.mkRef (none : Option Source)
    let protocolRef ← IO.mkRef "unknown"
    let fatalBlockedRef ← IO.mkRef (none : Option String)
    let expectedBlockedRef ← IO.mkRef false
    let blockedEmitted ← IO.mkRef false
    let readyEmitted ← IO.mkRef false
    let errorsRef ← IO.mkRef ([] : List String)
    let blocking ← Pump.BlockingRunner.new 2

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

    let adapter ← Backing.Adapter.new platform (negotiated := false)
      (onError := some onAdapterError)
    let (rawHandler, stats) ←
      Passthrough.handlerWithStats state adapter abi (blocking := some blocking)
    let handler := clearLockowner rawHandler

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
