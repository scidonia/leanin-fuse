import Std
import LeanInFuseDevice

/-!
# `leanin-fuse-shim-contract-check`

Executable behavior contract for the native device shim. Four groups exercise the real
`LeanInFuseDevice.Shim` API:

- SHIM1: header-derived ABI fields against an independent C fixture compiled from
  `<linux/fuse.h>`;
- SHIM2: stop descriptor lifecycle, descriptor flags, signal/drain counters, and close;
- SHIM3: owned-descriptor raw-fd accessor and ioctl hook errno on live and closed descriptors;
- SHIM4: mount tool identity/version against the installed `fusermount3 --version` oracle and
  mount/unmount refusal paths without creating a mount.

Each failing case prints `FAIL` and each group prints `ok` or `FAIL`; the process exits nonzero on
any failure. No case is skipped silently.
-/

namespace ShimContractCheck

open LeanInFuseDevice.Shim

instance instBEqExceptShimContract [BEq α] [BEq β] : BEq (Except α β) where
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

private def runGroups (groups : List CheckGroup) : IO Bool := do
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
    if count == 0 then
      IO.println s!"FAIL {group.name} (no cases ran)"
    else if groupFailures == 0 then
      IO.println s!"ok   {group.name} ({count} cases)"
    else
      IO.println s!"FAIL {group.name} ({groupFailures}/{count} cases failed)"
  if failures == 0 then
    IO.println s!"all contract checks passed ({total} cases)"
    pure true
  else
    IO.println s!"{failures} of {total} contract checks failed"
    pure false

private def parseNat? (s : String) : Option Nat :=
  if s.isEmpty then
    none
  else if s.toList.all Char.isDigit then
    some (s.toList.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0)
  else
    none

private def isDottedNumeric (s : String) : Bool :=
  let parts := s.splitOn "."
  parts.length >= 2 && parts.all fun part => !part.isEmpty && part.toList.all Char.isDigit

-- Independent header fixture -----------------------------------------------------------------

private def runHeaderFixture : IO (List (String × String)) := do
  let script :=
    "set -euo pipefail; tmp=$(mktemp); trap 'rm -f \"$tmp\"' EXIT; " ++
    "gcc -std=c11 -Wall -Wextra -o \"$tmp\" ../../tests/device/shim_abi.c; \"$tmp\""
  let out ← IO.Process.output { cmd := "bash", args := #["-c", script] }
  if out.exitCode != 0 then
    throw (IO.userError s!"gcc/run of tests/device/shim_abi.c failed (exit {out.exitCode}): {out.stderr}")
  let lines := (out.stdout.splitOn "\n").filter fun line => !(line.trimAscii.toString).isEmpty
  let mut pairs : List (String × String) := []
  for line in lines do
    match line.splitOn "=" with
    | [key, value] => pairs := pairs ++ [(key.trimAscii.toString, value.trimAscii.toString)]
    | _ => throw (IO.userError s!"malformed header fixture line: {line}")
  pure pairs

private def fixtureNat? (pairs : List (String × String)) (key : String) : Option Nat :=
  match pairs.find? (fun p => p.1 == key) with
  | none => none
  | some (_, value) => parseNat? value

-- SHIM1: header-derived ABI agreement -------------------------------------------------------

private def shim1Group (pairs : List (String × String)) : IO CheckGroup := do
  let a ← abi
  let b ← abi
  let fields : List (String × String × Nat) :=
    [ ("kernelVersion", "kernel_version", a.kernelVersion.toNat)
    , ("kernelMinorVersion", "kernel_minor_version", a.kernelMinorVersion.toNat)
    , ("minReadBuffer", "min_read_buffer", a.minReadBuffer)
    , ("fuseDevIocMagic", "fuse_dev_ioc_magic", a.fuseDevIocMagic.toNat)
    , ("iocClone", "ioc_clone", a.iocClone.toNat)
    , ("iocBackingOpen", "ioc_backing_open", a.iocBackingOpen.toNat)
    , ("iocBackingClose", "ioc_backing_close", a.iocBackingClose.toNat)
    , ("iocSyncInit", "ioc_sync_init", a.iocSyncInit.toNat)
    , ("fuseBackingMapSize", "fuse_backing_map_size", a.fuseBackingMapSize)
    , ("fuseInHeaderSize", "fuse_in_header_size", a.fuseInHeaderSize)
    , ("fuseOutHeaderSize", "fuse_out_header_size", a.fuseOutHeaderSize)
    , ("fuseInitInSize", "fuse_init_in_size", a.fuseInitInSize)
    , ("fuseInitOutSize", "fuse_init_out_size", a.fuseInitOutSize)
    , ("fopenDirectIo", "fopen_direct_io", a.fopenDirectIo.toNat) ]
  let fieldCases := fields.map fun (shimField, fixtureKey, shimValue) =>
    match fixtureNat? pairs fixtureKey with
    | none => failCase s!"{shimField} equals <linux/fuse.h> {fixtureKey}"
        s!"fixture produced no parseable value for {fixtureKey}"
    | some expected =>
      if shimValue == expected then
        okCase s!"{shimField} equals <linux/fuse.h> {fixtureKey} ({expected})"
      else
        failCase s!"{shimField} equals <linux/fuse.h> {fixtureKey}"
          s!"fixture {expected}, shim {shimValue}"
  let ioctls := [a.iocClone, a.iocBackingOpen, a.iocBackingClose, a.iocSyncInit]
  let nonzero := ioctls.all (· != 0)
  let distinct := ioctls.eraseDups.length == 4
  let cases := fieldCases ++
    [ checkCond "four FUSE_DEV_IOC_* requests are nonzero" nonzero
        s!"observed {repr ioctls}"
    , checkCond "four FUSE_DEV_IOC_* requests are pairwise distinct" distinct
        s!"observed {repr ioctls}"
    , checkEq "minReadBuffer equals 8192" (8192 : Nat) a.minReadBuffer
    , checkEq "repeated abi reads agree" a b ]
  pure { name := "SHIM1 header-derived ABI agreement", cases }

-- SHIM2: stop descriptor lifecycle ----------------------------------------------------------

private def eagain : Int32 := 11
private def ebadf : Int32 := 9
private def enotty : Int32 := 25

private def shim2Group : IO CheckGroup := do
  let name := "SHIM2 stop descriptor lifecycle"
  match ← StopDescriptor.create with
  | .error err =>
    pure { name, cases := [failCase "StopDescriptor.create succeeds" s!"observed errno {err}"] }
  | .ok stop =>
    let mut cases : List CheckCase := [okCase "StopDescriptor.create succeeds"]
    match ← stop.rawFd? with
    | none =>
      cases := cases ++ [failCase "rawFd? is some after create" "observed none"]
    | some raw =>
      cases := cases ++ [okCase "rawFd? is some after create"]
      match ← fdIsCloexec raw with
      | .ok true => cases := cases ++ [okCase "stop descriptor has FD_CLOEXEC"]
      | other =>
        cases := cases ++ [failCase "stop descriptor has FD_CLOEXEC" s!"observed {repr other}"]
      match ← fdIsNonblocking raw with
      | .ok true => cases := cases ++ [okCase "stop descriptor has O_NONBLOCK"]
      | other =>
        cases := cases ++ [failCase "stop descriptor has O_NONBLOCK" s!"observed {repr other}"]

    let readBefore ← stop.read
    cases := cases ++ [checkEq "read before signal is typed EAGAIN" (Except.error eagain) readBefore]

    let sig1 ← stop.signal
    cases := cases ++ [checkEq "signal succeeds" (Except.ok () : Except Int32 Unit) sig1]
    let readOne ← stop.read
    cases := cases ++ [checkEq "read after one signal returns counter 1"
      (Except.ok (1 : UInt64)) readOne]
    let drained ← stop.read
    cases := cases ++ [checkEq "read after draining returns EAGAIN"
      (Except.error eagain) drained]

    let sig2 ← stop.signal
    let sig3 ← stop.signal
    cases := cases ++
      [ checkEq "two further signals succeed" (Except.ok () : Except Int32 Unit) sig2
      , checkEq "third signal succeeds" (Except.ok () : Except Int32 Unit) sig3 ]
    let readTwo ← stop.read
    cases := cases ++ [checkEq "two signals accumulate counter 2"
      (Except.ok (2 : UInt64)) readTwo]
    let drainedTwo ← stop.read
    cases := cases ++ [checkEq "read after draining accumulated signals is EAGAIN"
      (Except.error eagain) drainedTwo]

    let installed ← stop.installSignalHandlers
    cases := cases ++ [checkEq "installSignalHandlers succeeds"
      (Except.ok () : Except Int32 Unit) installed]
    let uninstalled ← uninstallStopSignalHandlers
    cases := cases ++ [checkEq "uninstallStopSignalHandlers succeeds"
      (Except.ok () : Except Int32 Unit) uninstalled]
    let uninstalledAgain ← uninstallStopSignalHandlers
    cases := cases ++ [checkEq "uninstallStopSignalHandlers is idempotent"
      (Except.ok () : Except Int32 Unit) uninstalledAgain]

    let closed ← stop.close
    cases := cases ++ [checkEq "close succeeds" (Except.ok () : Except Int32 Unit) closed]
    let rawAfter ← stop.rawFd?
    cases := cases ++ [checkEq "rawFd? is none after close" (none : Option UInt32) rawAfter]
    let closedAgain ← stop.close
    cases := cases ++ [checkEq "second close succeeds idempotently"
      (Except.ok () : Except Int32 Unit) closedAgain]
    let sigAfter ← stop.signal
    cases := cases ++ [checkEq "signal after close is typed EBADF" (Except.error ebadf) sigAfter]
    let readAfter ← stop.read
    cases := cases ++ [checkEq "read after close is typed EBADF" (Except.error ebadf) readAfter]
    pure { name, cases }

-- SHIM3: raw-fd/ioctl hook ------------------------------------------------------------------

private def shim3Group (pairs : List (String × String)) : IO CheckGroup := do
  let name := "SHIM3 raw-fd/ioctl hook"
  match (fixtureNat? pairs "ioc_clone").map Nat.toUInt64,
        (fixtureNat? pairs "ioc_sync_init").map Nat.toUInt64 with
  | some cloneReq, some syncReq =>
    match ← StopDescriptor.create with
    | .error err =>
      pure { name, cases := [failCase "StopDescriptor.create succeeds" s!"observed errno {err}"] }
    | .ok stop =>
      let mut cases : List CheckCase := [okCase "StopDescriptor.create succeeds"]
      let rawBefore ← stop.fd.rawFd?
      cases := cases ++ [checkCond "owned rawFd? is some while open"
        rawBefore.isSome s!"observed {repr rawBefore}"]

      let cloneLive ← stop.fd.ioctl cloneReq 0
      cases := cases ++ [checkEq
        s!"ioctl FUSE_DEV_IOC_CLONE ({cloneReq}) on live eventfd is ENOTTY"
        (Except.error enotty) cloneLive]
      let syncLive ← stop.fd.ioctl syncReq 0
      cases := cases ++ [checkEq
        s!"ioctl FUSE_DEV_IOC_SYNC_INIT ({syncReq}) on live eventfd is ENOTTY"
        (Except.error enotty) syncLive]

      let closed ← stop.fd.close
      cases := cases ++ [checkEq "owned close succeeds"
        (Except.ok () : Except Int32 Unit) closed]
      let rawAfter ← stop.fd.rawFd?
      cases := cases ++ [checkEq "owned rawFd? is none after close"
        (none : Option UInt32) rawAfter]

      let cloneClosed ← stop.fd.ioctl cloneReq 0
      cases := cases ++ [checkEq
        s!"ioctl FUSE_DEV_IOC_CLONE ({cloneReq}) after close is EBADF"
        (Except.error ebadf) cloneClosed]
      let syncClosed ← stop.fd.ioctl syncReq 0
      cases := cases ++ [checkEq
        s!"ioctl FUSE_DEV_IOC_SYNC_INIT ({syncReq}) after close is EBADF"
        (Except.error ebadf) syncClosed]

      let closedAgain ← stop.close
      cases := cases ++ [checkEq "second close succeeds idempotently"
        (Except.ok () : Except Int32 Unit) closedAgain]

      match rawBefore with
      | none =>
        cases := cases ++ [failCase "captured raw descriptor is closed after close"
          "no raw descriptor captured while open"]
      | some raw =>
        match ← fdIsCloexec raw with
        | .error err =>
          cases := cases ++ [checkEq "captured raw descriptor is closed after close (EBADF)"
            ebadf err]
        | .ok flag =>
          cases := cases ++ [failCase "captured raw descriptor is closed after close"
            s!"fdIsCloexec observed {repr flag}"]
      pure { name, cases }
  | _, _ =>
    pure { name, cases :=
      [failCase "parse ioc_clone and ioc_sync_init from header fixture"
        "fixture produced no parseable request values"] }

-- SHIM4: mount tool version and mount/unmount refusal paths ---------------------------------

private def parseFusermountVersion (stdout : String) : Except String String :=
  match stdout.splitOn "\n" with
  | first :: _ =>
    let words := ((first.trimAscii.toString).splitOn " ").filter (· != "")
    match words with
    | tool :: label :: version :: _ =>
      if tool == "fusermount3" && label == "version:" then
        if isDottedNumeric version then .ok version
        else .error s!"parsed version token is not dotted numeric: {version}"
      else
        .error s!"unexpected fusermount3 --version first line: {first}"
    | _ => .error s!"unparseable fusermount3 --version first line: {first}"
  | [] => .error "empty fusermount3 --version output"

private def queryFusermountVersion : IO (Except String String) := do
  try
    let out ← IO.Process.output { cmd := "fusermount3", args := #["--version"] }
    if out.exitCode != 0 then
      pure (.error s!"fusermount3 --version exited {out.exitCode}: {out.stderr}")
    else
      pure (parseFusermountVersion out.stdout)
  catch err =>
    pure (.error s!"spawning fusermount3 --version failed: {err}")

private def shim4Group : IO CheckGroup := do
  let name := "SHIM4 mount tool version and mount refusal paths"
  let mut cases : List CheckCase :=
    [checkEq "mountTool is fusermount3" "fusermount3" mountTool]

  match ← queryFusermountVersion with
  | .error detail =>
    cases := cases ++ [failCase "independent fusermount3 --version oracle parses" detail]
  | .ok expectedVersion =>
    try
      let observed ← mountToolVersion
      cases := cases ++
        [ checkEq "mountToolVersion equals parsed fusermount3 --version" expectedVersion observed
        , checkCond "mountToolVersion is dotted numeric" (isDottedNumeric observed) observed ]
    catch err =>
      cases := cases ++ [failCase "mountToolVersion succeeds" (toString err)]

  let emptyMount ← mount "" "leanin-fuse-contract"
  cases := cases ++ [match emptyMount with
    | .error (.invalidArgument _) => okCase "mount of empty mountpoint is invalidArgument"
    | .error err => failCase "mount of empty mountpoint is invalidArgument"
        s!"observed {repr err}"
    | .ok _ => failCase "mount of empty mountpoint is invalidArgument" "observed success"]

  let badFsname ← mount "/tmp" "bad,fsname"
  cases := cases ++ [match badFsname with
    | .error (.invalidArgument _) =>
      okCase "mount with comma in fsname is invalidArgument"
    | .error err => failCase "mount with comma in fsname is invalidArgument"
        s!"observed {repr err}"
    | .ok _ => failCase "mount with comma in fsname is invalidArgument" "observed success"]

  let missing := "/nonexistent-leanin-fuse-shim-contract-mountpoint"
  let failedMount ← mount missing "leanin-fuse-contract"
  cases := cases ++ [match failedMount with
    | .ok _ => failCase "mount of nonexistent mountpoint fails with helper detail"
        "observed fabricated success"
    | .error (.helperFailed exitCode signal message) =>
      checkCond "mount of nonexistent mountpoint fails with helper detail and message"
        ((exitCode.isSome || signal.isSome) && !message.isEmpty)
        s!"exit={repr exitCode} signal={repr signal} message={repr message}"
    | .error err =>
      failCase "mount of nonexistent mountpoint fails with helper detail"
        s!"observed {repr err}"]

  let emptyUnmount ← unmount ""
  cases := cases ++ [match emptyUnmount with
    | .error (.invalidArgument _) => okCase "unmount of empty mountpoint is invalidArgument"
    | .error err => failCase "unmount of empty mountpoint is invalidArgument"
        s!"observed {repr err}"
    | .ok () => failCase "unmount of empty mountpoint is invalidArgument" "observed success"]

  let unmountedPath ← unmount missing
  cases := cases ++ [match unmountedPath with
    | .ok () => okCase "unmount of unmounted path succeeds idempotently"
    | .error err => failCase "unmount of unmounted path succeeds idempotently"
        s!"observed {repr err}"]

  match ← StopDescriptor.create with
  | .error err =>
    cases := cases ++ [failCase "create descriptor for closed-descriptor unmount"
      s!"observed errno {err}"]
  | .ok stop =>
    let _ ← stop.close
    let closedUnmount ← unmount missing (some stop.fd)
    cases := cases ++ [match closedUnmount with
      | .ok () => okCase "unmount with already-closed owned descriptor succeeds idempotently"
      | .error err => failCase "unmount with already-closed owned descriptor succeeds idempotently"
          s!"observed {repr err}"]
  pure { name, cases }

-- Main --------------------------------------------------------------------------------------

private def groupOrFailure (name : String) (action : IO CheckGroup) : IO CheckGroup := do
  try action catch err =>
    pure { name, cases := [failCase "scenario setup and execution" (toString err)] }

def main : IO UInt32 := do
  let fixture ← (do
    try
      let pairs ← runHeaderFixture
      pure (Except.ok pairs : Except String (List (String × String)))
    catch err =>
      pure (Except.error (toString err) : Except String (List (String × String))))
  let gAbi ← match fixture with
    | .ok pairs => groupOrFailure "SHIM1 header-derived ABI agreement" (shim1Group pairs)
    | .error detail =>
      pure { name := "SHIM1 header-derived ABI agreement"
             cases := [failCase "compile and run tests/device/shim_abi.c" detail] }
  let gStop ← groupOrFailure "SHIM2 stop descriptor lifecycle" shim2Group
  let gIoctl ← match fixture with
    | .ok pairs => groupOrFailure "SHIM3 raw-fd/ioctl hook" (shim3Group pairs)
    | .error detail =>
      pure { name := "SHIM3 raw-fd/ioctl hook"
             cases := [failCase "compile and run tests/device/shim_abi.c" detail] }
  let gMount ← groupOrFailure "SHIM4 mount tool version and mount refusal paths" shim4Group
  let ok ← runGroups [gAbi, gStop, gIoctl, gMount]
  pure (if ok then 0 else 1)

end ShimContractCheck

def main : IO UInt32 := ShimContractCheck.main
