import Std
import LeanInFuseDevice

/-!
# `leanin-fuse-shim-contract-check`

Executable behavior contract for the native device shim. Seven executable groups exercise the
real `LeanInFuseDevice.Shim` API:

- SHIM1: header-derived ABI fields against an independent C fixture compiled from
  `<linux/fuse.h>`;
- SHIM2: stop descriptor lifecycle, descriptor flags, signal/drain counters, and close;
- SHIM3: owned-descriptor raw-fd accessor and ioctl hook errno on live and closed descriptors;
- SHIM4: mount tool identity/version against the installed `fusermount3 --version` oracle and
  mount/unmount refusal paths without creating a mount;
- SHIM6: writable mount validation and helper-failure parity with the read-only mount;
- SHIM7: writable backing-open descriptor flags and typed errno with the read-only control;
- SHIM8: source audit of mount/open options, entries, and thread absence.

SHIM5 is the focused absence audit recorded in `shim.contract.md`.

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

-- SHIM6: writable mount validation and helper-failure parity ---------------------------------

private def errorTag : Except Error Mounted → String
  | .ok _ => "ok"
  | .error (.invalidArgument _) => "invalidArgument"
  | .error (.system _ _) => "system"
  | .error (.helperUnavailable _ _) => "helperUnavailable"
  | .error (.helperFailed _ _ _) => "helperFailed"
  | .error (.protocol _) => "protocol"

private def invalidMessage? : Except Error Mounted → Option String
  | .error (.invalidArgument message) => some message
  | _ => none

private def helperFailureShapeOk : Except Error Mounted → Bool
  | .error (.helperFailed exitCode signal message) =>
      (exitCode.isSome || signal.isSome) && !message.isEmpty
  | _ => false

private def shim6Group : IO CheckGroup := do
  let name := "SHIM6 writable mount validation and helper-failure parity"
  let missing := "/nonexistent-leanin-fuse-shim-contract-writable-mountpoint"
  let mut cases : List CheckCase := []
  let invalidPairs : List (String × String × String) :=
    [ ("", "leanin-fuse-contract-writable", "empty mountpoint")
    , ("/tmp", "", "empty fsname")
    , ("/tmp", "bad,fsname", "fsname containing a comma")
    , ("/tmp\nx", "leanin-fuse-contract-writable", "mountpoint containing a newline") ]
  for (mountpoint, fsname, desc) in invalidPairs do
    let writable ← mountWritable mountpoint fsname
    let control ← mount mountpoint fsname
    let wtag := errorTag writable
    let rtag := errorTag control
    cases := cases ++
      [ checkEq s!"{desc}: mountWritable returns invalidArgument" "invalidArgument" wtag
      , checkEq s!"{desc}: mount control returns the same error constructor" wtag rtag
      , checkCond s!"{desc}: both invalidArgument messages are nonempty"
          ((invalidMessage? writable).any (fun m => !m.isEmpty) &&
            (invalidMessage? control).any (fun m => !m.isEmpty))
          s!"writable tag {wtag} message {(invalidMessage? writable).isSome}, \
             control tag {rtag} message {(invalidMessage? control).isSome}" ]
  let writableMissing ← mountWritable missing "leanin-fuse-contract-writable"
  let controlMissing ← mount missing "leanin-fuse-contract-writable"
  let wMissingTag := errorTag writableMissing
  let rMissingTag := errorTag controlMissing
  cases := cases ++
    [ checkEq s!"nonexistent mountpoint: mountWritable returns helperFailed" "helperFailed"
        wMissingTag
    , checkEq s!"nonexistent mountpoint: mount control returns the same error constructor"
        wMissingTag rMissingTag
    , checkCond s!"nonexistent mountpoint: both helper failures carry exit/signal and message"
        (helperFailureShapeOk writableMissing && helperFailureShapeOk controlMissing)
        s!"writable shape {helperFailureShapeOk writableMissing}, \
           control shape {helperFailureShapeOk controlMissing}"
    , checkCond "nonexistent mountpoint: neither mount entry returns success"
        (wMissingTag != "ok" && rMissingTag != "ok")
        s!"writable tag {wMissingTag}, control tag {rMissingTag}" ]
  pure { name, cases }

-- SHIM7: writable backing-open descriptor and errno contract --------------------------------

private def einval : Int32 := 22
private def enoent : Int32 := 2
private def eisdir : Int32 := 21

private def shim7Group : IO CheckGroup := do
  let name := "SHIM7 writable backing-open descriptor and errno contract"
  let mut cases : List CheckCase := []
  let nonexistent := "/nonexistent-leanin-fuse-open-writable-check-path"
  let embeddedNul := "bad" ++ String.ofList [Char.ofNat 0] ++ "path"

  match ← openWritable "/dev/null" with
  | .error err =>
    cases := cases ++ [checkEq "openWritable /dev/null returns .ok raw"
      (Except.ok (0 : UInt32) : Except Int32 UInt32) (Except.error err)]
  | .ok raw =>
    cases := cases ++ [okCase "openWritable /dev/null returns .ok raw"]
    match ← fdIsCloexec raw with
    | .ok true => cases := cases ++ [okCase "openWritable /dev/null descriptor has FD_CLOEXEC"]
    | other => cases := cases ++ [failCase
        "openWritable /dev/null descriptor has FD_CLOEXEC" s!"observed {repr other}"]
    let closed ← closeFd raw
    cases := cases ++ [checkEq "closeFd on writable descriptor succeeds"
      (Except.ok () : Except Int32 Unit) closed]
    match ← fdIsCloexec raw with
    | .error err => cases := cases ++ [checkEq
        "captured writable descriptor reports EBADF after close" ebadf err]
    | .ok flag => cases := cases ++ [failCase
        "captured writable descriptor reports EBADF after close"
        s!"fdIsCloexec observed {repr flag}"]

  let emptyResult ← openWritable ""
  cases := cases ++ [checkEq "openWritable of empty path is EINVAL"
    (Except.error einval : Except Int32 UInt32) emptyResult]
  let nulResult ← openWritable embeddedNul
  cases := cases ++ [checkEq "openWritable of embedded-NUL path is EINVAL"
    (Except.error einval : Except Int32 UInt32) nulResult]
  let missingResult ← openWritable nonexistent
  cases := cases ++ [checkEq "openWritable of nonexistent path is ENOENT"
    (Except.error enoent : Except Int32 UInt32) missingResult]
  let writableDir ← openWritable "/tmp"
  let readOnlyDir ← openReadOnly "/tmp"
  cases := cases ++ [checkEq "same /tmp path: openWritable returns EISDIR"
    (Except.error eisdir : Except Int32 UInt32) writableDir]
  match readOnlyDir with
  | .error err =>
    cases := cases ++ [checkEq "same /tmp path: openReadOnly succeeds with a live descriptor"
      (Except.ok (0 : UInt32) : Except Int32 UInt32) (Except.error err)]
  | .ok raw =>
    let cloexec ← fdIsCloexec raw
    let closed ← closeFd raw
    cases := cases ++
      [ okCase "same /tmp path: openReadOnly succeeds with a live descriptor"
      , checkEq "same /tmp path: openReadOnly descriptor has FD_CLOEXEC"
          (Except.ok true) cloexec
      , checkEq "same /tmp path: openReadOnly descriptor closes successfully"
          (Except.ok () : Except Int32 Unit) closed ]
  let readOnlyEmpty ← openReadOnly ""
  cases := cases ++ [checkEq "preserved control: openReadOnly of empty path is EINVAL"
    (Except.error einval : Except Int32 UInt32) readOnlyEmpty]
  pure { name, cases }

-- SHIM8: source audit of mount/open options, entries, and thread absence ---------------------

private def shimReadSource? (paths : List String) : IO (Option String) := do
  let rec go : List String → IO (Option String)
    | [] => pure none
    | path :: rest => do
      try
        pure (some (← IO.FS.readFile path))
      catch _ => go rest
  go paths

private def findFunctionBody? (src needle : String) : Option String :=
  match (src.splitOn needle).drop 1 with
  | [] => none
  | rest =>
    let tail := String.intercalate needle rest
    let rec skipToOpen : List Char → Option (List Char)
      | [] => none
      | c :: cs => if c == '{' then some cs else skipToOpen cs
    match skipToOpen tail.toList with
    | none => none
    | some afterOpen =>
      let rec scan (depth : Nat) (acc : List Char) : List Char → Option String
        | [] => none
        | c :: cs =>
          if c == '{' then
            scan (depth + 1) (c :: acc) cs
          else           if c == '}' then
            if depth <= 1 then some (String.ofList acc.reverse)
            else scan (depth - 1) (c :: acc) cs
          else
            scan depth (c :: acc) cs
      scan 1 [] afterOpen

private def shim8ThreadPatterns : List String :=
  ["pthread_create", "std::thread", "Thread.create", "IO.asTask"]

private def shim8ThreadHits (text : String) : List (String × Nat) :=
  let lines := text.splitOn "\n"
  let rec go (lineNo : Nat) : List String → List (String × Nat)
    | [] => []
    | line :: rest =>
      let hits := shim8ThreadPatterns.filterMap (fun p =>
        if line.contains p then some (p, lineNo) else none)
      hits ++ go (lineNo + 1) rest
  go 1 lines

private def shim8Group : IO CheckGroup := do
  let name := "SHIM8 source audit of mount/open options, entries, and thread absence"
  let mut cases : List CheckCase := []
  let cPaths := ["c/fuse_device_shim.c", "../c/fuse_device_shim.c",
    "packages/leanin-fuse-device/c/fuse_device_shim.c"]
  let leanPaths := ["LeanInFuseDevice/Shim.lean", "../LeanInFuseDevice/Shim.lean",
    "packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean"]
  let cSource? ← shimReadSource? cPaths
  let leanSource? ← shimReadSource? leanPaths
  cases := cases ++
    [ checkCond "native shim C source readable" cSource?.isSome
        s!"none of {repr cPaths} readable"
    , checkCond "Shim.lean source readable" leanSource?.isSome
        s!"none of {repr leanPaths} readable" ]
  match cSource?, leanSource? with
  | some cSrc, some leanSrc =>
    let mountRoBody? := findFunctionBody? cSrc "LEAN_EXPORT uint64_t lf_shim_mount("
    let mountRwBody? := findFunctionBody? cSrc "LEAN_EXPORT uint64_t lf_shim_mount_writable("
    let openRoBody? := findFunctionBody? cSrc "LEAN_EXPORT int32_t lf_shim_open_read_only("
    let openRwBody? := findFunctionBody? cSrc "LEAN_EXPORT int32_t lf_shim_open_writable("
    let mountImplBody? := findFunctionBody? cSrc "static uint64_t mount_impl("
    let openImplBody? := findFunctionBody? cSrc "static int32_t open_impl("
    let stopHandlerBody? := findFunctionBody? cSrc "static void stop_signal_handler("
    let bodyHas (body : Option String) (needle : String) : Bool :=
      match body with | some b => b.contains needle | none => false
    cases := cases ++
      [ checkCond "C source defines both mount entries"
          (mountRoBody?.isSome && mountRwBody?.isSome)
          s!"ro {mountRoBody?.isSome}, writable {mountRwBody?.isSome}"
      , checkCond "C source defines both open entries"
          (openRoBody?.isSome && openRwBody?.isSome)
          s!"ro {openRoBody?.isSome}, writable {openRwBody?.isSome}"
      , checkCond "read-only mount entry calls shared mount implementation with \"ro\""
          (bodyHas mountRoBody? "mount_impl(" && bodyHas mountRoBody? "\"ro\"")
          s!"body {repr mountRoBody?}"
      , checkCond "writable mount entry calls shared mount implementation with \"rw\""
          (bodyHas mountRwBody? "mount_impl(" && bodyHas mountRwBody? "\"rw\"")
          s!"body {repr mountRwBody?}"
      , checkCond "shared mount format preserves ,nosuid,nodev,fsname= and mode prefix"
          (bodyHas mountImplBody? ",nosuid,nodev,fsname=" &&
            bodyHas mountImplBody? "%s,nosuid,nodev,fsname=%s")
          s!"body {repr mountImplBody?}"
      , checkCond "read-only open entry calls shared open implementation with O_RDONLY"
          (bodyHas openRoBody? "open_impl(" && bodyHas openRoBody? "O_RDONLY")
          s!"body {repr openRoBody?}"
      , checkCond "writable open entry calls shared open implementation with O_RDWR"
          (bodyHas openRwBody? "open_impl(" && bodyHas openRwBody? "O_RDWR")
          s!"body {repr openRwBody?}"
      , checkCond "shared open implementation applies O_CLOEXEC"
          (bodyHas openImplBody? "O_CLOEXEC")
          s!"body {repr openImplBody?}"
      , checkCond "Shim.lean declares both mount externs and both Lean mount functions"
          (leanSrc.contains "@[extern \"lf_shim_mount\"]" &&
            leanSrc.contains "@[extern \"lf_shim_mount_writable\"]" &&
            leanSrc.contains "def mount " && leanSrc.contains "def mountWritable ")
          "missing mount extern or Lean entry"
      , checkCond "Shim.lean declares both open externs and both Lean open functions"
          (leanSrc.contains "@[extern \"lf_shim_open_read_only\"]" &&
            leanSrc.contains "@[extern \"lf_shim_open_writable\"]" &&
            leanSrc.contains "def openReadOnly " && leanSrc.contains "def openWritable ")
          "missing open extern or Lean entry"
      , checkCond "stop signal handler contains only nonblocking write and no Lean entry"
          (bodyHas stopHandlerBody? "write(fd, &one, sizeof(one))" &&
            !bodyHas stopHandlerBody? "lean_" &&
            (match stopHandlerBody? with
              | some b => !b.contains "pthread" && !b.contains "Thread"
              | none => false))
          s!"body {repr stopHandlerBody?}" ]
    let cHits := shim8ThreadHits cSrc
    let leanHits := shim8ThreadHits leanSrc
    IO.println s!"[SHIM8 detector] c/fuse_device_shim.c: {cHits.length} forbidden thread matches"
    for (pat, lineNo) in cHits do
      IO.println s!"[SHIM8 detector] c/fuse_device_shim.c:{lineNo}: {pat}"
    IO.println s!"[SHIM8 detector] LeanInFuseDevice/Shim.lean: {leanHits.length} forbidden thread matches"
    for (pat, lineNo) in leanHits do
      IO.println s!"[SHIM8 detector] LeanInFuseDevice/Shim.lean:{lineNo}: {pat}"
    let control :=
      "pthread_create\nstd::thread\nThread.create\nIO.asTask"
    let controlHits := shim8ThreadHits control
    for (pat, lineNo) in controlHits do
      IO.println s!"[SHIM8 detector control] line {lineNo}: {pat}"
    let controlPatterns := controlHits.map (·.1)
    cases := cases ++
      [ checkEq "thread detector finds zero forbidden mechanisms in the C shim"
          ([] : List (String × Nat)) cHits
      , checkEq "thread detector finds zero forbidden mechanisms in Shim.lean"
          ([] : List (String × Nat)) leanHits
      , checkEq "same detector on the seeded control finds all four forbidden tokens"
          shim8ThreadPatterns controlPatterns ]
  | _, _ => pure ()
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
  let gWritableMount ← groupOrFailure
    "SHIM6 writable mount validation and helper-failure parity" shim6Group
  let gWritableOpen ← groupOrFailure
    "SHIM7 writable backing-open descriptor and errno contract" shim7Group
  let gSourceAudit ← groupOrFailure
    "SHIM8 source audit of mount/open options, entries, and thread absence" shim8Group
  let ok ← runGroups [gAbi, gStop, gIoctl, gMount, gWritableMount, gWritableOpen, gSourceAudit]
  pure (if ok then 0 else 1)

end ShimContractCheck

def main : IO UInt32 := ShimContractCheck.main
