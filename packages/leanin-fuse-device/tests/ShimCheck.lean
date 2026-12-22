import Std
import LeanInFuseDevice

/-!
# `leanin-fuse-device-check`

Focused deterministic checks for the native FUSE device shim. The checks exercise the stop eventfd
(creation flags, nonblocking read, signal/readiness, close and idempotence), the owned-descriptor
raw-fd accessor and ioctl hook (typed errno on a non-FUSE descriptor and `EBADF` after close), the
header-derived ioctl/size constants against a C fixture compiled from `<linux/fuse.h>`, the
`fusermount3` version string, and the helper error and idempotent-unmount paths without mounting.
A failing case prints `FAIL`; each group prints a summary and the process exits nonzero on any
failure. There are no silent skips.
-/

namespace ShimCheck

open LeanInFuseDevice.Shim

instance [BEq α] [BEq β] : BEq (Except α β) where
  beq a b :=
    match a, b with
    | .ok x, .ok y => x == y
    | .error x, .error y => x == y
    | _, _ => false

structure CheckCase where
  label : String
  passed : Bool
  detail : String

structure CheckGroup where
  name : String
  cases : List CheckCase

private def okCase (label : String) : CheckCase :=
  { label, passed := true, detail := "" }

private def failCase (label : String) (detail : String) : CheckCase :=
  { label, passed := false, detail }

private def checkEq [BEq α] [Repr α] (label : String) (expected observed : α) : CheckCase :=
  if expected == observed then
    okCase label
  else
    failCase label s!"expected {repr expected}, observed {repr observed}"

private def checkCond (label : String) (condition : Bool) (detail : String) : CheckCase :=
  if condition then okCase label else failCase label detail

private def numeric? (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c.isDigit)

def runGroups (groups : List CheckGroup) : IO Bool := do
  let mut total := 0
  let mut failures := 0
  for group in groups do
    let mut groupFailures := 0
    for c in group.cases do
      total := total + 1
      if !c.passed then
        failures := failures + 1
        groupFailures := groupFailures + 1
        IO.println s!"FAIL {group.name}/{c.label}: {c.detail}"
    let count := group.cases.length
    if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} checks failed"
    pure false

-- ABI -----------------------------------------------------------------------------------------

private def runAbiFixture : IO (List (String × String)) := do
  let script :=
    "set -euo pipefail; tmp=$(mktemp); trap 'rm -f \"$tmp\"' EXIT; " ++
    "gcc -std=c11 -Wall -Wextra -o \"$tmp\" tests/shim_abi.c; \"$tmp\""
  let out ← IO.Process.output { cmd := "bash", args := #["-c", script] }
  if out.exitCode != 0 then
    throw (IO.userError s!"shim ABI fixture failed ({out.exitCode}): {out.stderr}")
  pure <| (out.stdout.splitOn "\n").filterMap fun line =>
    match line.splitOn "=" with
    | [key, value] => some (key, value)
    | _ => none

private def fixtureValue (pairs : List (String × String)) (key : String) : Option String :=
  (pairs.find? fun p => p.1 == key).map (·.2)

private def abiGroupIO (pairs : List (String × String)) (abi : Abi) : CheckGroup :=
  let expectations :=
    [ ("kernel_version", toString abi.kernelVersion)
    , ("kernel_minor_version", toString abi.kernelMinorVersion)
    , ("min_read_buffer", toString abi.minReadBuffer)
    , ("fuse_dev_ioc_magic", toString abi.fuseDevIocMagic)
    , ("ioc_clone", toString abi.iocClone)
    , ("ioc_backing_open", toString abi.iocBackingOpen)
    , ("ioc_backing_close", toString abi.iocBackingClose)
    , ("ioc_sync_init", toString abi.iocSyncInit)
    , ("fuse_backing_map_size", toString abi.fuseBackingMapSize)
    , ("fuse_in_header_size", toString abi.fuseInHeaderSize)
    , ("fuse_out_header_size", toString abi.fuseOutHeaderSize)
    , ("fuse_init_in_size", toString abi.fuseInitInSize)
    , ("fuse_init_out_size", toString abi.fuseInitOutSize) ]
  let cases := expectations.map fun (key, shimValue) =>
    match fixtureValue pairs key with
    | none => failCase key s!"fixture produced no value for {key}"
    | some fixture =>
      if fixture == shimValue then okCase s!"{key} matches <linux/fuse.h>"
      else failCase s!"{key} matches <linux/fuse.h>"
        s!"fixture {fixture}, shim {shimValue}"
  let ioctls := [abi.iocClone, abi.iocBackingOpen, abi.iocBackingClose, abi.iocSyncInit]
  let distinctIoctls := ioctls.eraseDups.length == 4
  let nonzeroIoctls := ioctls.all (· != 0)
  { name := "ABI (<linux/fuse.h> fixture vs shim)"
    cases := cases ++
      [ checkCond "four FUSE_DEV_IOC_* requests are distinct" distinctIoctls "duplicate ioctl values"
      , checkCond "four FUSE_DEV_IOC_* requests are nonzero" nonzeroIoctls "zero ioctl value" ] }

-- Stop descriptor -----------------------------------------------------------------------------

private def eagain : Int32 := 11
private def ebadf : Int32 := 9
private def enotty : Int32 := 25

private def stopDescriptorGroup : IO CheckGroup := do
  let mut cases : List CheckCase := []
  match ← StopDescriptor.create with
  | .error err =>
    cases := cases ++ [failCase "create succeeds" s!"errno {err}"]
  | .ok stop =>
    let raw? ← stop.rawFd?
    let rawCase ← match raw? with
      | none => pure [failCase "rawFd? is some after create" "got none"]
      | some raw => do
        let mut c := [okCase "rawFd? is some after create"]
        -- The eventfd must be close-on-exec and nonblocking.
        match ← fdIsCloexec raw with
        | .ok true => c := c ++ [okCase "stop descriptor has FD_CLOEXEC"]
        | other => c := c ++ [failCase "stop descriptor has FD_CLOEXEC" s!"observed {repr other}"]
        match ← fdIsNonblocking raw with
        | .ok true => c := c ++ [okCase "stop descriptor has O_NONBLOCK"]
        | other => c := c ++ [failCase "stop descriptor has O_NONBLOCK" s!"observed {repr other}"]
        pure c
    cases := cases ++ rawCase

    -- An unsignaled nonblocking eventfd read fails with EAGAIN rather than blocking.
    let readBefore ← stop.read
    cases := cases ++ [checkEq "read before signal is EAGAIN" (Except.error eagain) readBefore]

    let signalResult ← stop.signal
    cases := cases ++ [checkEq "signal succeeds" (Except.ok () : Except Int32 Unit) signalResult]
    let readAfter ← stop.read
    cases := cases ++ [checkEq "read after signal returns counter 1" (Except.ok (1 : UInt64)) readAfter]
    let readDrained ← stop.read
    cases := cases ++ [checkEq "read after drain is EAGAIN" (Except.error eagain) readDrained]

    let _ ← stop.signal
    let _ ← stop.signal
    let readTwice ← stop.read
    let readTwiceAgain ← stop.read
    cases := cases ++
      [ checkEq "two signals accumulate eventfd counter 2" (Except.ok (2 : UInt64)) readTwice
      , checkEq "read after draining accumulated signals is EAGAIN" (Except.error eagain)
          readTwiceAgain ]

    let installResult ← stop.installSignalHandlers
    cases := cases ++
      [checkEq "installStopSignalHandlers succeeds" (Except.ok () : Except Int32 Unit) installResult]
    let uninstallResult ← uninstallStopSignalHandlers
    cases := cases ++
      [checkEq "uninstallStopSignalHandlers succeeds" (Except.ok () : Except Int32 Unit) uninstallResult]
    let uninstallAgain ← uninstallStopSignalHandlers
    cases := cases ++
      [checkEq "uninstallStopSignalHandlers is idempotent" (Except.ok () : Except Int32 Unit)
        uninstallAgain]

    let closeResult ← stop.close
    cases := cases ++ [checkEq "close succeeds" (Except.ok () : Except Int32 Unit) closeResult]
    let rawAfterClose ← stop.rawFd?
    cases := cases ++
      [checkEq "rawFd? is none after close" (none : Option UInt32) rawAfterClose]
    let closeAgain ← stop.close
    cases := cases ++
      [checkEq "second close is idempotent" (Except.ok () : Except Int32 Unit) closeAgain]
    let signalAfterClose ← stop.signal
    cases := cases ++
      [checkEq "signal after close is EBADF" (Except.error ebadf) signalAfterClose]
    let readAfterClose ← stop.read
    cases := cases ++
      [checkEq "read after close is EBADF" (Except.error ebadf) readAfterClose]
  pure { name := "stop descriptor", cases }

-- Owned descriptor raw-fd/ioctl hook ---------------------------------------------------------

private def fdIoctlGroup (abi : Abi) : IO CheckGroup := do
  let mut cases : List CheckCase := []
  match ← StopDescriptor.create with
  | .error err =>
    cases := cases ++ [failCase "create descriptor for ioctl checks" s!"errno {err}"]
  | .ok stop =>
    let rawBefore ← stop.fd.rawFd?
    cases := cases ++
      [checkCond "owned rawFd? is some before close" rawBefore.isSome s!"observed {repr rawBefore}"]
    -- A non-FUSE descriptor (the eventfd) rejects the FUSE_DEV_IOC_* request with ENOTTY.
    let cloneResult ← stop.fd.ioctl abi.iocClone 0
    cases := cases ++
      [checkEq "ioctl FUSE_DEV_IOC_CLONE on eventfd is ENOTTY" (Except.error enotty) cloneResult]
    let syncResult ← stop.fd.ioctl abi.iocSyncInit 0
    cases := cases ++
      [checkEq "ioctl FUSE_DEV_IOC_SYNC_INIT on eventfd is ENOTTY" (Except.error enotty) syncResult]
    let rawForClose := rawBefore
    let closeResult ← stop.fd.close
    cases := cases ++
      [checkEq "owned close succeeds" (Except.ok () : Except Int32 Unit) closeResult]
    let rawAfter ← stop.fd.rawFd?
    cases := cases ++
      [checkEq "owned rawFd? is none after close" (none : Option UInt32) rawAfter]
    let ioctlClosed ← stop.fd.ioctl abi.iocClone 0
    cases := cases ++
      [checkEq "ioctl on closed owned fd is EBADF without syscall" (Except.error ebadf) ioctlClosed]
    -- The C close(2) path was the owner; no second syscall happens, and close is idempotent.
    let closeAgain ← stop.close
    cases := cases ++
      [checkEq "close on descriptor after owned close is idempotent"
        (Except.ok () : Except Int32 Unit) closeAgain]
    -- Confirm the raw descriptor is really closed by using the raw-fd diagnostic (EBADF).
    match rawForClose with
    | none => cases := cases ++ [failCase "raw fd captured for post-close probe" "none"]
    | some raw =>
      match ← fdIsCloexec raw with
      | .ok _ => cases := cases ++ [failCase "raw fd is closed after close" "fcntl succeeded"]
      | .error err =>
        cases := cases ++ [checkEq "raw fd is closed after close" ebadf err]
  pure { name := "raw-fd accessor and ioctl hook", cases }

-- Tool version and mount error paths ----------------------------------------------------------

private def trimText (s : String) : String := s.trimAscii.toString

private def parseVersionOutput (s : String) : Option String :=
  match s.splitOn "\n" with
  | line :: _ =>
    match (line.splitOn "version:").drop 1 with
    | tail :: _ =>
      let v := trimText tail
      if v.isEmpty then none else some v
    | [] => none
  | [] => none

private def expectedToolVersion : IO (Except String String) := do
  try
    let out ← IO.Process.output { cmd := "bash", args := #["-c", "fusermount3 --version"] }
    if out.exitCode != 0 then
      pure (Except.error s!"fusermount3 --version exited {out.exitCode}: {out.stderr}")
    else
      match parseVersionOutput out.stdout with
      | some v => pure (Except.ok v)
      | none =>
        pure (Except.error s!"could not parse fusermount3 --version output: {out.stdout}")
  catch err =>
    pure (Except.error s!"spawning fusermount3 --version failed: {err}")

private def observedToolVersion : IO (Except String String) := do
  try
    let v ← mountToolVersion
    pure (Except.ok v)
  catch err =>
    pure (Except.error (toString err))

private def toolVersionGroup : IO CheckGroup := do
  let mut cases : List CheckCase := []
  cases := cases ++
    [checkEq "mount tool name is fusermount3" "fusermount3" mountTool]
  match ← expectedToolVersion with
  | .error detail =>
    cases := cases ++ [failCase "independent fusermount3 --version oracle" detail]
  | .ok expectedVersion =>
    match ← observedToolVersion with
    | .ok version =>
      cases := cases ++
        [ checkEq "shim version matches fusermount3 --version" expectedVersion version
        , checkCond "version string is dotted numeric"
            (version.splitOn "." |>.all fun part => numeric? part)
            s!"version {version}" ]
    | .error detail =>
      cases := cases ++ [failCase "mountToolVersion succeeds" detail]
  pure { name := "mount tool version", cases }

private def mountErrorGroup : IO CheckGroup := do
  let mut cases : List CheckCase := []
  let emptyMount ← mount "" "leanin-fuse-check"
  cases := cases ++ [match emptyMount with
    | .error (.invalidArgument _) => okCase "empty mountpoint is invalidArgument"
    | .error err => failCase "empty mountpoint is invalidArgument" s!"observed error {repr err}"
    | .ok _ => failCase "empty mountpoint is invalidArgument" "observed success"]
  let badFsname ← mount "/tmp" "bad,fsname"
  cases := cases ++ [match badFsname with
    | .error (.invalidArgument _) => okCase "fsname with comma is invalidArgument"
    | .error err => failCase "fsname with comma is invalidArgument" s!"observed error {repr err}"
    | .ok _ => failCase "fsname with comma is invalidArgument" "observed success"]
  let badMountpoint := "/nonexistent-leanin-fuse-device-check-mountpoint"
  let failedMount ← mount badMountpoint "leanin-fuse-check"
  cases := cases ++ [match failedMount with
    | .ok _ => failCase "mount of a nonexistent mountpoint fails" "mount reported success"
    | .error (.helperFailed exitCode sig message) =>
      let exited := exitCode.isSome || sig.isSome
      checkCond "mount helper failure carries exit detail and message"
        (exited && !message.isEmpty)
        s!"exit={repr exitCode} signal={repr sig} message={repr message}"
    | .error err =>
      failCase "mount of a nonexistent mountpoint fails with helper detail" s!"observed error {repr err}"]
  let unmountEmpty ← unmount ""
  cases := cases ++ [match unmountEmpty with
    | .error (.invalidArgument _) => okCase "empty unmount mountpoint is invalidArgument"
    | other => failCase "empty unmount mountpoint is invalidArgument" s!"observed {repr other}"]
  let unmountIdempotent ← unmount badMountpoint
  cases := cases ++ [match unmountIdempotent with
    | .ok () => okCase "unmount of an unmounted path succeeds idempotently"
    | .error other => failCase "unmount of an unmounted path succeeds idempotently"
        s!"observed {repr other}"]
  -- Unmount with a closed owned descriptor still succeeds idempotently.
  match ← StopDescriptor.create with
  | .error err =>
    cases := cases ++ [failCase "create descriptor for unmount option" s!"errno {err}"]
  | .ok stop =>
    let _ ← stop.close
    let unmountClosed ← unmount badMountpoint (some stop.fd)
    cases := cases ++ [match unmountClosed with
      | .ok () => okCase "unmount with a closed owned descriptor succeeds"
      | .error other => failCase "unmount with a closed owned descriptor succeeds"
          s!"observed {repr other}"]
  pure { name := "mount/unmount error paths", cases }

def main : IO UInt32 := do
  let mut groups : List CheckGroup := []
  try
    let pairs ← runAbiFixture
    let headerAbi ← abi
    groups := groups ++ [abiGroupIO pairs headerAbi]
    let sameAbi ← abi
    groups := groups ++
      [{ name := "ABI stability"
         cases := [checkEq "repeated abi reads agree" headerAbi sameAbi] }]
  catch err =>
    groups := groups ++
      [{ name := "ABI (<linux/fuse.h> fixture vs shim)"
         cases := [failCase "compile and run tests/shim_abi.c" (toString err)] }]
  let headerAbi ← try abi catch _ => pure default
  let gStop ← try stopDescriptorGroup catch err =>
    pure { name := "stop descriptor", cases := [failCase "unexpected IO error" (toString err)] }
  let gIoctl ← try fdIoctlGroup headerAbi catch err =>
    pure { name := "raw-fd accessor and ioctl hook"
           cases := [failCase "unexpected IO error" (toString err)] }
  let gVersion ← try toolVersionGroup catch err =>
    pure { name := "mount tool version", cases := [failCase "unexpected IO error" (toString err)] }
  let gMount ← try mountErrorGroup catch err =>
    pure { name := "mount/unmount error paths"
           cases := [failCase "unexpected IO error" (toString err)] }
  let ok ← runGroups (groups ++ [gStop, gIoctl, gVersion, gMount])
  if ok then return 0 else return 1

end ShimCheck

def main : IO UInt32 := ShimCheck.main
