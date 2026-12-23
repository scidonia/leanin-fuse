import LeanInFuseDevice

/-!
# `leanin-fuse-mounted-passthrough`

The mounted mixed backing/virtual server over `Fuse.Mem`, `LeanInFuseDevice.Passthrough`, and
`LeanInFuseDevice.Backing`. It is driven by `tests/passthrough/mounted-passthrough.sh`, which
creates the mountpoint and host backing file, starts the server, checks the client-visible tree
(`ls`, metadata, exact-byte `cat`), signals stop, and verifies the clean unmount.

The server:

1. builds a read-only mixed tree: a backing regular file (`backing.txt`) whose logical backing id
   is bound to the host backing path supplied on the command line, a virtual file
   (`virtual.txt`) with known bytes, and a directory (`sub`);
2. creates the separate stop descriptor and installs SIGINT/SIGTERM handlers on it;
3. mounts the mountpoint read-only through the native shim (`fusermount3` + `_FUSE_COMMFD` /
   `SCM_RIGHTS`), reporting the exact blocker and exiting nonzero if the mount fails;
4. serves the tree with `Passthrough.handlerWithStats` over a handler-owned
   `Pump.BlockingRunner` (so adapter file open, ioctl, and release run on the blocking pool)
   and a `Backing.Adapter` whose backing file open uses `Shim.openReadOnly` and whose raw-fd
   ioctls run through `Source.ioctl` on the live fuse source captured by
   `Pump.Hooks.onFuseSource`;
5. negotiates the passthrough session (`Backing.passthroughSessionConfig` with `FUSE_INIT_EXT`,
   the header-derived `FUSE_PASSTHROUGH` flags2 bit, and `maxStackDepth = 1`), records the
   negotiated protocol in `onNegotiated`, verifies `Backing.passthroughEnabled`, and reports one
   machine-readable `READY` line only after negotiation succeeds;
6. on any backing registration failure reports one exact
   `BLOCKED phase=backing-open errno=<n> detail=<described error> ...` line and signals the stop
   descriptor so the pump drains and unmounts cleanly, never claiming mounted success;
7. closes every live kernel backing id in `Pump.Hooks.onBeforeClose` while the fuse source is still
   live, shuts down the blocking runner after the pump and mount teardown complete, then reports a
   `STATS` line and a `DONE` line with the clean-unmount status and counters, and exits nonzero
   unless the unmount completed cleanly, the mountpoint is no longer in `/proc/self/mountinfo`,
   and no blocker or error was recorded.

Usage: `MountedPassthrough <mountpoint> <backing-path> <report-path>`
-/

namespace MountedPassthrough

open LeanInFuseDevice

/-- The virtual file content served from `Fuse.Mem` for `virtual.txt`. -/
private def virtualBytes : ByteArray := "hello from virtual passthrough tree\n".toUTF8

/-- The model's logical backing id for `backing.txt`; the injected platform binds it to the host
backing path supplied on the command line. -/
private def backingLogicalId : Int32 := 1

private def fileAttr (size : UInt64) : Fuse.Projection.NodeAttr :=
  { ino := 0
    size := size
    mode := 292 -- 0o444 read-only regular file
    nlink := 1
    uid := 0
    gid := 0
    mtime := 0
    mtimeNsec := 0 }

private def dirAttr : Fuse.Projection.NodeAttr :=
  { ino := 0
    size := 0
    mode := 493 -- 0o755 directory
    nlink := 2
    uid := 0
    gid := 0
    mtime := 0
    mtimeNsec := 0 }

private def backingEntry (size : UInt64) : Fuse.Provider.Entry :=
  { path := ["backing.txt"]
    kind := .backing backingLogicalId
    attr := fileAttr size
    openPolicy := .mode }

private def virtualEntry : Fuse.Provider.Entry :=
  { path := ["virtual.txt"]
    kind := .virtual { version := 1, data := virtualBytes }
    attr := fileAttr (UInt64.ofNat virtualBytes.size)
    openPolicy := .mode }

private def dirEntry (path : List String) : Fuse.Provider.Entry :=
  { path := path
    kind := .directory
    attr := dirAttr
    openPolicy := .mode }

private def treeState (backingSize : UInt64) : Fuse.Mem.State :=
  let s0 := Fuse.Mem.empty
  let s1 := Fuse.Mem.putBaseEntry s0 (backingEntry backingSize)
  let s2 := Fuse.Mem.putBaseEntry s1 virtualEntry
  Fuse.Mem.putBaseEntry s2 (dirEntry ["sub"])

private def describeShimError : Shim.Error → String
  | .invalidArgument message => s!"invalid argument: {message}"
  | .system errno message => s!"system error (errno {errno}): {message}"
  | .helperUnavailable errno message => s!"helper unavailable (errno {errno}): {message}"
  | .helperFailed exitCode signal message =>
    s!"helper failed (exit {repr exitCode}, signal {repr signal}): {message}"
  | .protocol message => s!"protocol error: {message}"

private def report (reportPath : String) (line : String) : IO Unit := do
  IO.println line
  if reportPath != "" then
    let previous ←
      try IO.FS.readFile reportPath
      catch _ => pure ""
    IO.FS.writeFile reportPath (previous ++ line ++ "\n")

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

private def run (mountpoint backingPath reportPath : String) : IO UInt32 := do
  let backingBytes ←
    try IO.FS.readFile backingPath
    catch err =>
      report reportPath
        s!"ERROR phase=backing-file mountTool={Shim.mountTool} mountpoint={mountpoint} detail={toString err}"
      return 1
  let backingSize := UInt64.ofNat backingBytes.toUTF8.size
  let abi ← Shim.abi
  let stop ← match ← Shim.StopDescriptor.create with
    | .ok stop => pure stop
    | .error errno =>
      report reportPath
        s!"ERROR phase=stop-create mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
      return 1
  match ← stop.installSignalHandlers with
  | .error errno =>
    let _ ← stop.close
    report reportPath
      s!"ERROR phase=signal-install mountTool={Shim.mountTool} mountpoint={mountpoint} errno={errno}"
    return 1
  | .ok () => pure ()
  let toolVersion ←
    try Shim.mountToolVersion
    catch err => pure s!"unavailable({err})"
  match ← Shim.mount mountpoint "leanin-fuse-mounted-passthrough" with
  | .error err =>
    let _ ← stop.close
    let _ ← Shim.uninstallStopSignalHandlers
    report reportPath
      s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountToolVersion={toolVersion} mountpoint={mountpoint} detail={describeShimError err}"
    return 1
  | .ok mounted =>
    let state ← Std.Mutex.new (treeState backingSize)
    let sourceRef ← IO.mkRef (none : Option Source)
    let protocolRef ← IO.mkRef "unknown"
    let blockedRef ← IO.mkRef (none : Option String)
    let blockedEmitted ← IO.mkRef false
    let readyEmitted ← IO.mkRef false
    let adapterErrors ← IO.mkRef ([] : List String)
    let pid ← IO.Process.getPID

    let platform : Backing.Platform :=
      { abi := abi
        ioctl := fun request arg => do
          match ← sourceRef.get with
          | none => pure (.error 9) -- EBADF until the live fuse source is captured
          | some source => source.ioctl request arg
        openBacking := fun key => do
          if key == Backing.logicalIdKey backingLogicalId then
            Shim.openReadOnly backingPath
          else
            pure (.error 2) -- ENOENT for an unknown model logical backing id
        closeBacking := fun fd => Shim.closeFd fd }

    let onAdapterError : Backing.Error → IO Unit := fun err => do
      let detail := Backing.Error.describe err
      if isRegistrationError err then
        let errno := Backing.Error.toErrno err
        let first ← blockedEmitted.modifyGet fun emitted => (emitted, true)
        if !first then
          let protocol ← protocolRef.get
          blockedRef.set
            (some s!"phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={mountpoint}")
          try
            report reportPath
              s!"BLOCKED phase=backing-open errno={errno} detail={detail} mountTool={Shim.mountTool} protocol={protocol} mountpoint={mountpoint}"
          catch reportErr =>
            adapterErrors.modify fun errors => errors ++ [s!"report: {reportErr}"]
          let _ ← stop.signal
        else
          adapterErrors.modify fun errors => errors ++ [detail]
      else
        adapterErrors.modify fun errors => errors ++ [detail]

    let adapter ← Backing.Adapter.new platform (negotiated := false)
      (onError := some onAdapterError)
    let blocking ← Pump.BlockingRunner.new 2
    let (handler, stats) ←
      Passthrough.handlerWithStats state adapter abi (blocking := some blocking)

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
                report reportPath
                  s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} passthrough=negotiated mountpoint={mountpoint}"
              catch reportErr =>
                adapterErrors.modify fun errors => errors ++ [s!"report: {reportErr}"]
                let _ ← stop.signal
            else pure ()
          else
            let first ← blockedEmitted.modifyGet fun emitted => (emitted, true)
            if !first then
              let detail := "passthrough-not-negotiated"
              blockedRef.set
                (some s!"phase=negotiate errno=95 detail={detail} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth}")
              try
                report reportPath
                  s!"BLOCKED phase=negotiate errno=95 detail={detail} flags={protocol.flags} flags2={protocol.flags2} maxStackDepth={protocol.maxStackDepth} mountTool={Shim.mountTool} protocol={text} mountpoint={mountpoint}"
              catch reportErr =>
                adapterErrors.modify fun errors => errors ++ [s!"report: {reportErr}"]
              let _ ← stop.signal
            else pure ()
        onBeforeClose := do
          match ← Backing.Adapter.closeAll adapter with
          | .ok () => pure (.ok ())
          | .error err => pure (.error (Backing.Error.describe err)) }

    let config : Pump.Config :=
      { maxInFlight := 16
        maxQueuedReplies := 16
        sessionConfig := Backing.passthroughSessionConfig abi }

    let pumpResult ←
      try
        Device.runMounted mounted stop config handler hooks
      catch err =>
        pure (.error (.cleanupFailed s!"exception: {err}"))
    let _ ← Shim.uninstallStopSignalHandlers
    try
      Pump.BlockingRunner.shutdown blocking
    catch err =>
      adapterErrors.modify fun errors => errors ++ [s!"blocking runner shutdown: {err}"]

    let listedResult ← mountpointListed mountpoint
    let mut details : List String := []
    match ← blockedRef.get with
    | some blocked => details := details ++ [s!"blocked: {blocked}"]
    | none => pure ()
    for detail in ← adapterErrors.get do
      details := details ++ [detail]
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

    let statsSnap ← Passthrough.StatsCell.snapshot stats
    let adapterSnap ← Backing.Adapter.snapshot adapter
    let protocol ← protocolRef.get
    report reportPath
      s!"STATS pid={pid} opensBacking={statsSnap.opensBacking} opensVirtual={statsSnap.opensVirtual} readsBacking={statsSnap.readsBacking} readsVirtual={statsSnap.readsVirtual} metadataRequests={statsSnap.metadataRequests} releases={statsSnap.releases} deniedOpens={statsSnap.deniedOpens} registerFailures={statsSnap.registerFailures} releaseFailures={statsSnap.releaseFailures} kernelOpens={adapterSnap.kernelOpens} reuses={adapterSnap.reuses} kernelCloses={adapterSnap.kernelCloses} closeFailures={adapterSnap.closeFailures} activeEntries={adapterSnap.activeEntries} activeHandles={adapterSnap.activeHandles}"
    report reportPath
      s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
    for detail in details do
      report reportPath s!"ERROR-DETAIL {detail}"
    pure (if status == "ok" then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | [mountpoint, backingPath, reportPath] => run mountpoint backingPath reportPath
  | _ =>
    IO.eprintln "usage: leanin-fuse-mounted-passthrough <mountpoint> <backing-path> <report-path>"
    pure 2

end MountedPassthrough

def main (args : List String) : IO UInt32 := MountedPassthrough.main args
