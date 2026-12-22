import LeanInFuseDevice

/-!
# `leanin-fuse-mounted-smoke`

The mounted read-only smoke server over the in-memory `Fuse.Mem` provider. It is driven by
`tests/device/mounted-smoke.sh`, which creates the mountpoint, starts the server, performs the
client operations (`ls`, `cat`, concurrent readers), signals stop, and verifies the mount is gone.

The server:

1. creates the separate stop descriptor and installs SIGINT/SIGTERM handlers on it;
2. mounts the mountpoint read-only through the native shim (`fusermount3` + `_FUSE_COMMFD` /
   `SCM_RIGHTS`), reporting the exact blocker and exiting nonzero if the mount fails;
3. builds the in-memory tree (`hello.txt`, `answer.txt`, and `sub/nested.txt` with known virtual
   bytes) and serves it through the pump and `Fuse.Mem.handleRequest` on the LeanIn carrier loop;
4. reports one machine-readable `READY` line (pid, mount tool, mount tool version, negotiated
   FUSE protocol `major.minor`, mountpoint) once the kernel `INIT` exchange has negotiated a
   version;
5. runs until the stop descriptor is signaled, drains and unmounts through the one-shot shutdown
   hook, then reports a `DONE` line with the clean-unmount status and exits nonzero unless the
   unmount completed and the mountpoint is no longer listed in `/proc/self/mountinfo`.

Usage: `MountedSmoke <mountpoint> <report-path>`
-/

namespace MountedSmoke

open LeanInFuseDevice

private def helloBytes : ByteArray := "hello from leanin-fuse mounted smoke\n".toUTF8
private def answerBytes : ByteArray := "42\n".toUTF8
private def nestedBytes : ByteArray := "nested value\n".toUTF8

private def fileEntry (path : List String) (content : ByteArray) :
    Fuse.Provider.Entry :=
  let attr : Fuse.Projection.NodeAttr :=
    { ino := 0
      size := UInt64.ofNat content.size
      mode := 292 -- 0o444 read-only regular file
      nlink := 1
      uid := 0
      gid := 0
      mtime := 0
      mtimeNsec := 0 }
  { path := path
    kind := .virtual { version := 1, data := content }
    attr := attr
    openPolicy := .mode }

private def dirEntry (path : List String) : Fuse.Provider.Entry :=
  let attr : Fuse.Projection.NodeAttr :=
    { ino := 0
      size := 0
      mode := 493 -- 0o755 directory
      nlink := 2
      uid := 0
      gid := 0
      mtime := 0
      mtimeNsec := 0 }
  { path := path
    kind := .directory
    attr := attr
    openPolicy := .mode }

private def smokeState : Fuse.Mem.State :=
  let s0 := Fuse.Mem.empty
  let s1 := Fuse.Mem.putBaseEntry s0 (dirEntry ["sub"])
  let s2 := Fuse.Mem.putBaseEntry s1 (fileEntry ["hello.txt"] helloBytes)
  let s3 := Fuse.Mem.putBaseEntry s2 (fileEntry ["answer.txt"] answerBytes)
  Fuse.Mem.putBaseEntry s3 (fileEntry ["sub", "nested.txt"] nestedBytes)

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

private def run (mountpoint reportPath : String) : IO UInt32 := do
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
  let mountedResult ← Shim.mount mountpoint "leanin-fuse-mounted-smoke"
  match mountedResult with
  | .error err =>
    let _ ← stop.close
    let _ ← Shim.uninstallStopSignalHandlers
    report reportPath
      s!"BLOCKED phase=mount mountTool={Shim.mountTool} mountpoint={mountpoint} detail={describeShimError err}"
    return 1
  | .ok mounted =>
    let handler ← do
      let (handler, _state) ← Pump.newMemHandler smokeState
      pure handler
    let pid ← IO.Process.getPID
    let readyEmitted ← IO.mkRef false
    let protocolText ← IO.mkRef "unknown"
    let hookError ← IO.mkRef (none : Option String)
    let hooks : Pump.Hooks :=
      { onNegotiated := fun protocol => do
          let text := s!"{protocol.major}.{protocol.minor}"
          protocolText.set text
          if !(← readyEmitted.get) then
            readyEmitted.set true
            try
              report reportPath
                s!"READY pid={pid} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={text} mountpoint={mountpoint}"
            catch err =>
              hookError.set (some (toString err)) }
    let config : Pump.Config := { maxInFlight := 16, maxQueuedReplies := 16 }
    let pumpResult ←
      try
        Device.runMounted mounted stop config handler hooks
      catch err =>
        pure (.error (.cleanupFailed s!"exception: {err}"))
    let _ ← Shim.uninstallStopSignalHandlers
    let listedResult ← mountpointListed mountpoint
    let mut details : List String := []
    match ← hookError.get with
    | some detail => details := details ++ [s!"report: {detail}"]
    | none => pure ()
    match pumpResult with
    | .ok () => pure ()
    | .error err => details := details ++ [s!"pump: {Pump.Error.describe err}"]
    let listed ← match listedResult with
      | .ok listed => pure listed
      | .error detail =>
        details := details ++ [detail]
        pure true
    if listed then
      details := details ++ ["mountpoint still listed in /proc/self/mountinfo"]
    let clean := details.isEmpty && !listed
    let protocol ← protocolText.get
    let status := if clean then "ok" else "error"
    let cleanText := if clean then "ok" else "failed"
    report reportPath
      s!"DONE pid={pid} status={status} cleanUnmount={cleanText} mountTool={Shim.mountTool} mountToolVersion={toolVersion} protocol={protocol} mountpoint={mountpoint}"
    for detail in details do
      report reportPath s!"ERROR-DETAIL {detail}"
    pure (if clean then 0 else 1)

def main (args : List String) : IO UInt32 := do
  match args with
  | [mountpoint, reportPath] => run mountpoint reportPath
  | _ =>
    IO.eprintln "usage: leanin-fuse-mounted-smoke <mountpoint> <report-path>"
    pure 2

end MountedSmoke

def main (args : List String) : IO UInt32 := MountedSmoke.main args
