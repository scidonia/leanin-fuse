import Std
import LeanIn
import LeanIn.Runtime.Io
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import LeanInFuseDevice

/-!
# `leanin-fuse-passthrough-contract-check`

Executable behavior contract for the S1 passthrough device boundary. Two groups exercise the
public package surface:

- PASS3: header-derived passthrough ABI agreement against an independent C fixture compiled from
  `<linux/fuse.h>`, native argument-buffer accessors, `Backing.rawOpen`/`rawClose` driven through
  an injected ioctl closure, `Shim.openReadOnly`, and raw-fd ioctl typed errno on a non-FUSE
  descriptor and a closed owned descriptor;
- PASS8: passthrough session configuration, INIT negotiation propagation through
  `Hooks.onNegotiated` and `Pump.Snapshot.negotiatedProtocol`, default conservative negotiation,
  and the `Hooks.onFuseSource`/`onBeforeClose` lifecycle ordering and cleanup-failure semantics.

Each failing case prints `FAIL` and each group prints `ok` or `FAIL`; the process exits nonzero on
any failure. No case is skipped silently.
-/

namespace PassthroughContractCheck

open LeanInFuseDevice

instance instBEqExceptPassthrough [BEq α] [BEq β] : BEq (Except α β) where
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

-- Independent header fixture -----------------------------------------------------------------

private def runHeaderFixture : IO (List (String × String)) := do
  let script :=
    "set -euo pipefail; tmp=$(mktemp); trap 'rm -f \"$tmp\"' EXIT; " ++
    "gcc -std=c11 -Wall -Wextra -o \"$tmp\" ../../tests/passthrough/passthrough_abi.c; \"$tmp\""
  let out ← IO.Process.output { cmd := "bash", args := #["-c", script] }
  if out.exitCode != 0 then
    throw (IO.userError
      s!"gcc/run of tests/passthrough/passthrough_abi.c failed (exit {out.exitCode}): {out.stderr}")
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

private def checkFixtureField (pairs : List (String × String)) (field key : String)
    (shimValue : Nat) : CheckCase :=
  match fixtureNat? pairs key with
  | none => failCase s!"{field} equals <linux/fuse.h> {key}"
      s!"fixture produced no parseable value for {key}"
  | some expected => checkEq s!"{field} equals <linux/fuse.h> {key} ({expected})" expected shimValue

-- PASS3: passthrough ABI, map/u32 accessors, raw wrappers, open helper, raw ioctl errors ---------

private structure OpenIoctlObs where
  request : UInt64
  arg : UInt64
  mapFd : Int32
  mapFlags : UInt32
  mapPadding : UInt64

private structure CloseIoctlObs where
  request : UInt64
  arg : UInt64
  value : UInt32

private def runRawOpen (abi : Shim.Abi) (fd : UInt32) (scripted : Except Int32 Int32) :
    IO (Except Int32 UInt32 × Option OpenIoctlObs) := do
  let cell ← Std.Mutex.new (none : Option OpenIoctlObs)
  let platform : Backing.Platform :=
    { abi := abi
      ioctl := fun request arg => do
        let mapFd ← Shim.backingMapFd arg
        let mapFlags ← Shim.backingMapFlags arg
        let mapPadding ← Shim.backingMapPadding arg
        let obs : OpenIoctlObs :=
          { request := request
            arg := arg
            mapFd := mapFd
            mapFlags := mapFlags
            mapPadding := mapPadding }
        cell.atomically do
          set (some obs)
        pure scripted }
  let result ← Backing.rawOpen platform fd
  let seen ← cell.atomically do pure (← get)
  pure (result, seen)

private def runRawClose (abi : Shim.Abi) (backingId : UInt32) (scripted : Except Int32 Int32) :
    IO (Except Int32 Unit × Option CloseIoctlObs) := do
  let cell ← Std.Mutex.new (none : Option CloseIoctlObs)
  let platform : Backing.Platform :=
    { abi := abi
      ioctl := fun request arg => do
        let value ← Shim.backingU32Get arg
        let obs : CloseIoctlObs :=
          { request := request
            arg := arg
            value := value }
        cell.atomically do
          set (some obs)
        pure scripted }
  let result ← Backing.rawClose platform backingId
  let seen ← cell.atomically do pure (← get)
  pure (result, seen)

private def checkOpenObservation (label : String) (abi : Shim.Abi) (fd : UInt32)
    (seen : Option OpenIoctlObs) : List CheckCase :=
  match seen with
  | none => [failCase s!"{label}: ioctl invoked" "no ioctl call observed"]
  | some obs =>
    [ checkEq s!"{label}: uses header-derived iocBackingOpen request" abi.iocBackingOpen obs.request
    , checkCond s!"{label}: passes nonzero fuse_backing_map pointer" (obs.arg != 0)
        s!"arg pointer {obs.arg}"
    , checkEq s!"{label}: map fd binds requested backing fd" fd.toInt32 obs.mapFd
    , checkEq s!"{label}: map flags = 0" (0 : UInt32) obs.mapFlags
    , checkEq s!"{label}: map padding = 0" (0 : UInt64) obs.mapPadding ]

private def checkCloseObservation (label : String) (abi : Shim.Abi) (backingId : UInt32)
    (seen : Option CloseIoctlObs) : List CheckCase :=
  match seen with
  | none => [failCase s!"{label}: ioctl invoked" "no ioctl call observed"]
  | some obs =>
    [ checkEq s!"{label}: uses header-derived iocBackingClose request" abi.iocBackingClose obs.request
    , checkCond s!"{label}: passes nonzero uint32_t pointer" (obs.arg != 0)
        s!"arg pointer {obs.arg}"
    , checkEq s!"{label}: uint32 argument holds backing id" backingId obs.value ]

private def pass3GroupIO : IO CheckGroup := do
  let name := "PASS3 header-derived passthrough ABI and raw-fd ioctl wrappers"
  let pairs ← runHeaderFixture
  let a ← Shim.abi
  let abiCases : List CheckCase :=
    [ checkFixtureField pairs "fuseInitExt" "fuse_init_ext" a.fuseInitExt.toNat
    , checkFixtureField pairs "fopenPassthrough" "fopen_passthrough" a.fopenPassthrough.toNat
    , checkFixtureField pairs "fusePassthroughFlags2" "fuse_passthrough_flags2"
        a.fusePassthroughFlags2.toNat
    , checkFixtureField pairs "fuseWritebackCache" "fuse_writeback_cache"
        a.fuseWritebackCache.toNat
    , checkFixtureField pairs "iocBackingOpen" "ioc_backing_open" a.iocBackingOpen.toNat
    , checkFixtureField pairs "iocBackingClose" "ioc_backing_close" a.iocBackingClose.toNat
    , checkFixtureField pairs "fuseBackingMapSize" "fuse_backing_map_size" a.fuseBackingMapSize
    , checkEq "fusePassthroughFlags2 equals Fuse.passthroughFlags2" Fuse.passthroughFlags2
        a.fusePassthroughFlags2
    , checkEq "fopenPassthrough equals 1 << 7" ((1 : UInt32) <<< 7) a.fopenPassthrough ]
  let layoutCases : List CheckCase :=
    match fixtureNat? pairs "fuse_backing_map_size",
          fixtureNat? pairs "fuse_backing_map_fd_offset",
          fixtureNat? pairs "fuse_backing_map_flags_offset",
          fixtureNat? pairs "fuse_backing_map_padding_offset" with
    | some size, some fdOff, some flagsOff, some padOff =>
      [ checkEq "fuse_backing_map_size equals Shim.abi.fuseBackingMapSize" a.fuseBackingMapSize size
      , checkEq "<linux/fuse.h> fuse_backing_map.fd offset is 0" (0 : Nat) fdOff
      , checkEq "<linux/fuse.h> fuse_backing_map.flags follows fd (4 bytes)" (fdOff + 4) flagsOff
      , checkEq "<linux/fuse.h> fuse_backing_map.padding follows flags (4 bytes)"
          (flagsOff + 4) padOff
      , checkEq "<linux/fuse.h> fuse_backing_map size ends after padding (8 bytes)"
          (padOff + 8) size ]
    | _, _, _, _ =>
      [failCase "fuse_backing_map layout keys printed by fixture"
        "fixture omitted one or more fuse_backing_map size/offset keys"]
  let accessorCases ←
    match ← Shim.backingMapNew 1234 0x55 0x123456789abcdef with
    | .error err =>
      pure [failCase "Shim.backingMapNew allocates a map" s!"observed error {err}"]
    | .ok mapPtr =>
      let mapFd ← Shim.backingMapFd mapPtr
      let mapFlags ← Shim.backingMapFlags mapPtr
      let mapPadding ← Shim.backingMapPadding mapPtr
      let u32 ← Shim.backingU32New 0xdeadbeef
      let u32Cases ← match u32 with
        | .error err => pure [failCase "Shim.backingU32New allocates a u32 argument"
            s!"observed error {err}"]
        | .ok u32Ptr =>
          let value ← Shim.backingU32Get u32Ptr
          Shim.backingU32Free u32Ptr
          pure
            [ checkEq "Shim.backingU32Get reads the value passed to backingU32New"
                (0xdeadbeef : UInt32) value ]
      Shim.backingMapFree mapPtr
      pure
        ([ checkEq "Shim.backingMapFd reads back the fd passed to backingMapNew"
            (1234 : Int32) mapFd
         , checkEq "Shim.backingMapFlags reads back the flags passed to backingMapNew"
            (0x55 : UInt32) mapFlags
         , checkEq "Shim.backingMapPadding reads back the padding passed to backingMapNew"
            (0x123456789abcdef : UInt64) mapPadding ] ++ u32Cases)
  -- rawOpen: positive id, zero result, negative result, typed ioctl error.
  let (openPos, obsPos) ← runRawOpen a 7 (.ok 42)
  let openPosCases :=
    [ checkEq "rawOpen returns the positive backing id from the ioctl"
        (Except.ok (42 : UInt32)) openPos ] ++
      checkOpenObservation "rawOpen positive" a 7 obsPos
  let (openZero, obsZero) ← runRawOpen a 8 (.ok 0)
  let openZeroCases :=
    [ checkEq "rawOpen returns typed EINVAL for a zero ioctl result"
        (Except.error (22 : Int32) : Except Int32 UInt32) openZero ] ++
      checkOpenObservation "rawOpen zero" a 8 obsZero
  let (openNeg, obsNeg) ← runRawOpen a 9 (.ok (-5))
  let openNegCases :=
    [ checkEq "rawOpen returns typed EINVAL for a negative ioctl result"
        (Except.error (22 : Int32) : Except Int32 UInt32) openNeg ] ++
      checkOpenObservation "rawOpen negative" a 9 obsNeg
  let (openErr, obsErr) ← runRawOpen a 11 (.error 13)
  let openErrCases :=
    [ checkEq "rawOpen propagates typed ioctl errno unchanged"
        (Except.error (13 : Int32) : Except Int32 UInt32) openErr ] ++
      checkOpenObservation "rawOpen ioctl error" a 11 obsErr
  -- rawClose: id 0 refuses without ioctl, zero result ok, positive result EIO, errno propagated.
  let (closeZeroId, obsZeroId) ← runRawClose a 0 (.ok 0)
  let closeZeroIdCases :=
    [ checkEq "rawClose refuses backing id 0 with typed EINVAL"
        (Except.error (22 : Int32) : Except Int32 Unit) closeZeroId
    , checkCond "rawClose backing id 0 makes no ioctl call" obsZeroId.isNone
        (if obsZeroId.isSome then "ioctl was called" else "no ioctl call") ]
  let (closeOk, obsOk) ← runRawClose a 9 (.ok 0)
  let closeOkCases :=
    [ checkEq "rawClose succeeds on a zero ioctl result"
        (Except.ok () : Except Int32 Unit) closeOk ] ++
      checkCloseObservation "rawClose ok" a 9 obsOk
  let (closePositive, obsPositive) ← runRawClose a 10 (.ok 1)
  let closePositiveCases :=
    [ checkEq "rawClose returns typed EIO for a positive nonzero ioctl result"
        (Except.error (5 : Int32) : Except Int32 Unit) closePositive ] ++
      checkCloseObservation "rawClose positive" a 10 obsPositive
  let (closeErr, obsErrC) ← runRawClose a 12 (.error 13)
  let closeErrCases :=
    [ checkEq "rawClose propagates typed ioctl errno unchanged"
        (Except.error (13 : Int32) : Except Int32 Unit) closeErr ] ++
      checkCloseObservation "rawClose ioctl error" a 12 obsErrC
  -- openReadOnly: empty path EINVAL; valid temporary file opens FD_CLOEXEC and closes cleanly.
  let openEmpty ← Shim.openReadOnly ""
  let emptyCases : List CheckCase :=
    [ checkEq "Shim.openReadOnly \"\" returns typed EINVAL"
        (Except.error (22 : Int32) : Except Int32 UInt32) openEmpty ]
  let tmpPath := System.FilePath.mk "/tmp/leanin-fuse-passthrough-openreadonly.fixture"
  try IO.FS.removeFile tmpPath catch _ => pure ()
  IO.FS.writeFile tmpPath "passthrough-openreadonly-fixture\n"
  let openValid ← Shim.openReadOnly "/tmp/leanin-fuse-passthrough-openreadonly.fixture"
  let validCases : List CheckCase ← match openValid with
    | .error err =>
      pure [failCase "Shim.openReadOnly opens a valid temporary file"
        s!"observed error {err}"]
    | .ok rawFd =>
      let cloexec ← Shim.fdIsCloexec rawFd
      let closed ← Shim.closeFd rawFd
      pure
        [ okCase "Shim.openReadOnly opens a valid temporary file"
        , checkEq "opened descriptor reports FD_CLOEXEC" (Except.ok true) cloexec
        , checkEq "Shim.closeFd closes the opened descriptor cleanly"
            (Except.ok () : Except Int32 Unit) closed ]
  try IO.FS.removeFile tmpPath catch _ => pure ()
  -- Raw ioctl on non-FUSE stop eventfd: ENOTTY live, EBADF after close without syscall.
  let ioctlCases : List CheckCase ← match ← Shim.StopDescriptor.create with
    | .error err =>
      pure [failCase "StopDescriptor.create succeeds for raw ioctl errno checks"
        s!"observed errno {err}"]
    | .ok stop =>
      let liveOpen ← stop.fd.ioctl a.iocBackingOpen 0
      let liveClose ← stop.fd.ioctl a.iocBackingClose 0
      let closeResult ← stop.fd.close
      let rawAfter ← stop.fd.rawFd?
      let closedOpen ← stop.fd.ioctl a.iocBackingOpen 0
      let closedClose ← stop.fd.ioctl a.iocBackingClose 0
      let stopClose ← stop.close
      pure
        [ checkEq "live stop eventfd ioctl BACKING_OPEN returns typed ENOTTY"
            (Except.error (25 : Int32) : Except Int32 Int32) liveOpen
        , checkEq "live stop eventfd ioctl BACKING_CLOSE returns typed ENOTTY"
            (Except.error (25 : Int32) : Except Int32 Int32) liveClose
        , checkEq "stop owned fd closes cleanly" (Except.ok () : Except Int32 Unit) closeResult
        , checkEq "closed stop owned fd has no raw descriptor" (none : Option UInt32) rawAfter
        , checkEq "closed OwnedFd ioctl BACKING_OPEN returns typed EBADF"
            (Except.error (9 : Int32) : Except Int32 Int32) closedOpen
        , checkEq "closed OwnedFd ioctl BACKING_CLOSE returns typed EBADF"
            (Except.error (9 : Int32) : Except Int32 Int32) closedClose
        , checkEq "stop descriptor close remains idempotent"
            (Except.ok () : Except Int32 Unit) stopClose ]
  let cases := abiCases ++ layoutCases ++ accessorCases ++
    openPosCases ++ openZeroCases ++ openNegCases ++ openErrCases ++
    closeZeroIdCases ++ closeOkCases ++ closePositiveCases ++ closeErrCases ++
    emptyCases ++ validCases ++ ioctlCases
  pure { name, cases }

-- PASS8: session negotiation propagation and pump lifecycle hooks ------------------------------

private def mkRequest (unique nodeid : UInt64) (body : Fuse.RequestBody) : Fuse.Request :=
  { header :=
      { len := 0
        opcode := 0
        unique := unique
        nodeid := nodeid
        uid := 1000
        gid := 1000
        pid := 4321
        totalExtlen := 0
        padding := 0 }
    body := body }

private def initRequestFrame (unique : UInt64) (flags flags2 : UInt32) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique 0
    (.init { major := 7, minor := 50, maxReadahead := 262144, flags := flags, flags2 := flags2 }))

private def decodeInitOutOfReply (frame : ByteArray) : Option Fuse.InitOut :=
  match Fuse.decodeOutHeader frame with
  | .error _ => none
  | .ok _ =>
    match Fuse.decodeInitOut (frame.extract Fuse.outHeaderSize frame.size) with
    | .ok out => some out
    | .error _ => none

private def defaultHandler : Pump.Handler :=
  { handle := fun _ _ => pure (.ok .empty) }

private def runPumpWithReads (pump : Pump) (fuseS : ScriptedSource)
    (reads : List (Except SourceFailure (Option ByteArray))) :
    LeanIn.Task.Async (Except Pump.Error Unit) := do
  for r in reads do
    let _ ← LeanIn.Task.Async.ofIO (fuseS.provideRead r)
  let _ ← LeanIn.Task.Async.ofIO fuseS.signalReadable
  LeanIn.Task.Async.ofIO pump.run

private def initThenEof (frame : ByteArray) :
    List (Except SourceFailure (Option ByteArray)) :=
  [.ok (some frame), .ok none]

private structure NegotiatedObs where
  calls : Nat := 0
  value : Option Pump.ProtocolVersion := none

private structure FuseSourceObs where
  calls : Nat := 0
  rawFd : Option Nat := none
  closed : Bool := true

private structure BeforeCloseObs where
  calls : Nat := 0
  fuseClosed : Bool := true
  stopClosed : Bool := true
  fuseCloseCalls : Nat := 0
  stopCloseCalls : Nat := 0
  fuseWrites : Nat := 0

private def describePumpResult : Except Pump.Error Unit → String
  | .ok () => "ok ()"
  | .error e => s!"error {repr e}"

private def pumpSucceeded : Except Pump.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def pass8Group : LeanIn.Task.Async CheckGroup := do
  let name := "PASS8 passthrough session configuration, INIT negotiation, and pump lifecycle hooks"
  let a ← LeanIn.Task.Async.ofIO Shim.abi
  let cfg := Backing.passthroughSessionConfig a
  let mut cases : List CheckCase :=
    [ checkEq "passthroughSessionConfig supportedFlags equals abi.fuseInitExt"
        a.fuseInitExt cfg.supportedFlags
    , checkEq "passthroughSessionConfig supportedFlags2 equals abi.fusePassthroughFlags2"
        a.fusePassthroughFlags2 cfg.supportedFlags2
    , checkEq "passthroughSessionConfig maxStackDepth equals 1"
        (1 : UInt32) cfg.maxStackDepth
    , checkCond "passthroughSessionConfig does not offer FUSE_WRITEBACK_CACHE"
        ((cfg.supportedFlags &&& a.fuseWritebackCache) == 0)
        s!"supportedFlags {cfg.supportedFlags}, writeback bit {a.fuseWritebackCache}" ]

  -- Passthrough-configured INIT negotiation and ProtocolVersion propagation.
  let negCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new ({} : NegotiatedObs))
  let passthroughConfig : Pump.Config := { sessionConfig := cfg }
  let kernelFlags := a.fuseInitExt ||| a.fuseWritebackCache ||| 1
  let kernelFlags2 := a.fusePassthroughFlags2 ||| 4
  let hooks : Pump.Hooks :=
    { onNegotiated := fun pv => do
        negCell.atomically do
          let obs ← get
          set { obs with calls := obs.calls + 1, value := some pv } }
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let pump ← LeanIn.Task.Async.ofIO
    (Pump.new passthroughConfig fuseS.source stopS.source defaultHandler hooks)
  let result ← runPumpWithReads pump fuseS
    (initThenEof (initRequestFrame 0x801 kernelFlags kernelFlags2))
  let snapshot ← LeanIn.Task.Async.ofIO pump.snapshot
  let fs ← LeanIn.Task.Async.ofIO fuseS.snapshot
  let ss ← LeanIn.Task.Async.ofIO stopS.snapshot
  let neg ← LeanIn.Task.Async.ofIO (negCell.atomically do pure (← get))
  let initOut? := fs.writes.head?.bind decodeInitOutOfReply
  cases := cases ++
    [ checkCond "passthrough pump returns ok" (pumpSucceeded result)
        (describePumpResult result)
    , checkEq "passthrough pump writes exactly one INIT reply" (1 : Nat) fs.writes.length
    , checkEq "passthrough pump closes fuse once" (1 : Nat) fs.closeCalls
    , checkEq "passthrough pump closes stop once" (1 : Nat) ss.closeCalls ]
  match initOut? with
  | none =>
    cases := cases ++ [failCase "INIT reply decodes as fuse_init_out" (describePumpResult result)]
  | some out =>
    let expectedPV : Pump.ProtocolVersion :=
      { major := out.major
        minor := out.minor
        flags := out.flags
        flags2 := out.flags2
        maxStackDepth := out.maxStackDepth }
    cases := cases ++
      [ checkCond "INIT reply flags carry FUSE_INIT_EXT"
          ((out.flags &&& a.fuseInitExt) != 0) s!"flags {out.flags}"
      , checkCond "INIT reply flags2 carry FUSE_PASSTHROUGH"
          ((out.flags2 &&& a.fusePassthroughFlags2) != 0) s!"flags2 {out.flags2}"
      , checkEq "INIT reply maxStackDepth equals 1" (1 : UInt32) out.maxStackDepth
      , checkCond "INIT reply flags do not enable FUSE_WRITEBACK_CACHE"
          ((out.flags &&& a.fuseWritebackCache) == 0)
          s!"flags {out.flags}, writeback bit {a.fuseWritebackCache}"
      , checkEq "Hooks.onNegotiated is invoked once" (1 : Nat) neg.calls
      , checkEq "Hooks.onNegotiated ProtocolVersion binds all five fields to the INIT reply"
          (some expectedPV) neg.value
      , checkEq "Snapshot.negotiatedProtocol binds all five fields to the INIT reply"
          (some expectedPV) snapshot.negotiatedProtocol ]

  -- Default Pump.Config stays conservative when the kernel offers passthrough bits.
  let defaultFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let defaultStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let defaultPump ← LeanIn.Task.Async.ofIO
    (Pump.new {} defaultFuse.source defaultStop.source defaultHandler)
  let defaultResult ← runPumpWithReads defaultPump defaultFuse
    (initThenEof (initRequestFrame 0x802 kernelFlags kernelFlags2))
  let defaultSnap ← LeanIn.Task.Async.ofIO defaultPump.snapshot
  let defaultFs ← LeanIn.Task.Async.ofIO defaultFuse.snapshot
  let defaultInitOut? := defaultFs.writes.head?.bind decodeInitOutOfReply
  cases := cases ++
    [ checkCond "default pump returns ok" (pumpSucceeded defaultResult)
        (describePumpResult defaultResult) ]
  match defaultInitOut? with
  | none =>
    cases := cases ++ [failCase "default INIT reply decodes as fuse_init_out"
      (describePumpResult defaultResult)]
  | some out =>
    let expectedPV : Pump.ProtocolVersion :=
      { major := out.major
        minor := out.minor
        flags := out.flags
        flags2 := out.flags2
        maxStackDepth := out.maxStackDepth }
    cases := cases ++
      [ checkEq "default config INIT reply flags = 0" (0 : UInt32) out.flags
      , checkEq "default config INIT reply flags2 = 0" (0 : UInt32) out.flags2
      , checkEq "default config INIT reply maxStackDepth = 0" (0 : UInt32) out.maxStackDepth
      , checkEq "default config Snapshot.negotiatedProtocol carries the zero negotiation fields"
          (some expectedPV) defaultSnap.negotiatedProtocol ]

  -- onFuseSource: invoked once with the live fuse Source after validation; not on invalid config.
  let sourceCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new ({} : FuseSourceObs))
  let sourceHooks : Pump.Hooks :=
    { onFuseSource := fun src => do
        let raw ← src.rawFd?
        let closed ← src.isClosed
        sourceCell.atomically do
          let obs ← get
          set { obs with calls := obs.calls + 1, rawFd := raw, closed } }
  let sourceFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let sourceStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let sourcePump ← LeanIn.Task.Async.ofIO
    (Pump.new {} sourceFuse.source sourceStop.source defaultHandler sourceHooks)
  let sourceResult ← runPumpWithReads sourcePump sourceFuse
    (initThenEof (initRequestFrame 0x803 kernelFlags kernelFlags2))
  let sourceObs ← LeanIn.Task.Async.ofIO (sourceCell.atomically do pure (← get))
  cases := cases ++
    [ checkCond "onFuseSource pump returns ok" (pumpSucceeded sourceResult)
        (describePumpResult sourceResult)
    , checkEq "Hooks.onFuseSource is invoked once" (1 : Nat) sourceObs.calls
    , checkEq "Hooks.onFuseSource receives the live fuse Source raw descriptor"
        (some (7 : Nat)) sourceObs.rawFd
    , checkEq "Hooks.onFuseSource receives a source not yet closed" false sourceObs.closed ]

  -- Invalid configuration refuses before any source contact and skips onFuseSource.
  let invalidSourceCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new ({} : FuseSourceObs))
  let invalidFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let invalidStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let invalidHooks : Pump.Hooks :=
    { onFuseSource := fun src => do
        let raw ← src.rawFd?
        let closed ← src.isClosed
        invalidSourceCell.atomically do
          let obs ← get
          set { obs with calls := obs.calls + 1, rawFd := raw, closed } }
  let invalidConfig : Pump.Config := { maxInFlight := 0 }
  let invalidPump ← LeanIn.Task.Async.ofIO
    (Pump.new invalidConfig invalidFuse.source invalidStop.source defaultHandler invalidHooks)
  let invalidResult ← LeanIn.Task.Async.ofIO invalidPump.run
  let invalidFuseSnap ← LeanIn.Task.Async.ofIO invalidFuse.snapshot
  let invalidStopSnap ← LeanIn.Task.Async.ofIO invalidStop.snapshot
  let invalidObs ← LeanIn.Task.Async.ofIO (invalidSourceCell.atomically do pure (← get))
  cases := cases ++
    [ checkEq "invalid config returns typed invalidConfig"
        (Except.error (Pump.Error.invalidConfig 0 16) : Except Pump.Error Unit) invalidResult
    , checkEq "Hooks.onFuseSource is not invoked on invalid config" (0 : Nat) invalidObs.calls
    , checkEq "invalid config contacts neither source"
        (0 : Nat) (invalidFuseSnap.waitCalls + invalidFuseSnap.readCalls.length +
          invalidFuseSnap.writes.length + invalidFuseSnap.closeCalls +
          invalidStopSnap.waitCalls + invalidStopSnap.readCalls.length +
          invalidStopSnap.writes.length + invalidStopSnap.closeCalls) ]

  -- onBeforeClose: once after drain/flush, before either source close.
  let beforeCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new ({} : BeforeCloseObs))
  let beforeFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let beforeStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let beforeHooks : Pump.Hooks :=
    { onBeforeClose := do
        let fs ← beforeFuse.snapshot
        let ss ← beforeStop.snapshot
        beforeCell.atomically do
          let obs ← get
          set { obs with
            calls := obs.calls + 1
            fuseClosed := fs.closed
            stopClosed := ss.closed
            fuseCloseCalls := fs.closeCalls
            stopCloseCalls := ss.closeCalls
            fuseWrites := fs.writes.length }
        pure (.ok ()) }
  let beforePump ← LeanIn.Task.Async.ofIO
    (Pump.new {} beforeFuse.source beforeStop.source defaultHandler beforeHooks)
  let beforeResult ← runPumpWithReads beforePump beforeFuse
    (initThenEof (initRequestFrame 0x804 kernelFlags kernelFlags2))
  let beforeObs ← LeanIn.Task.Async.ofIO (beforeCell.atomically do pure (← get))
  let afterFuse ← LeanIn.Task.Async.ofIO beforeFuse.snapshot
  let afterStop ← LeanIn.Task.Async.ofIO beforeStop.snapshot
  cases := cases ++
    [ checkCond "onBeforeClose pump returns ok" (pumpSucceeded beforeResult)
        (describePumpResult beforeResult)
    , checkEq "Hooks.onBeforeClose is invoked once" (1 : Nat) beforeObs.calls
    , checkEq "inside onBeforeClose the fuse source is not yet closed" false beforeObs.fuseClosed
    , checkEq "inside onBeforeClose the stop source is not yet closed" false beforeObs.stopClosed
    , checkEq "inside onBeforeClose fuse closeCalls = 0" (0 : Nat) beforeObs.fuseCloseCalls
    , checkEq "inside onBeforeClose stop closeCalls = 0" (0 : Nat) beforeObs.stopCloseCalls
    , checkEq "inside onBeforeClose the INIT reply has already been flushed"
        (1 : Nat) beforeObs.fuseWrites
    , checkEq "after run the fuse source closeCalls = 1" (1 : Nat) afterFuse.closeCalls
    , checkEq "after run the stop source closeCalls = 1" (1 : Nat) afterStop.closeCalls ]

  -- onBeforeClose failure: cleanupFailed only when no earlier failure exists.
  let failCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let failFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let failStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let failHooks : Pump.Hooks :=
    { onBeforeClose := do
        failCell.atomically do
          let n ← get
          set (n + 1)
        pure (.error "before-close boom") }
  let failPump ← LeanIn.Task.Async.ofIO
    (Pump.new {} failFuse.source failStop.source defaultHandler failHooks)
  let failResult ← runPumpWithReads failPump failFuse
    (initThenEof (initRequestFrame 0x805 kernelFlags kernelFlags2))
  let failCalls ← LeanIn.Task.Async.ofIO (failCell.atomically do pure (← get))
  let failFuseSnap ← LeanIn.Task.Async.ofIO failFuse.snapshot
  let failStopSnap ← LeanIn.Task.Async.ofIO failStop.snapshot
  let cleanupOk := match failResult with
    | .error (.cleanupFailed detail) => detail.contains "before-close boom"
    | _ => false
  cases := cases ++
    [ checkCond "onBeforeClose error with no earlier failure returns typed cleanupFailed"
        cleanupOk (describePumpResult failResult)
    , checkEq "onBeforeClose failure hook invoked once" (1 : Nat) failCalls
    , checkEq "onBeforeClose failure still closes fuse once" (1 : Nat)
        failFuseSnap.closeCalls
    , checkEq "onBeforeClose failure still closes stop once" (1 : Nat)
        failStopSnap.closeCalls ]
  let precCell ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let precFuse ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let precStop ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let precHooks : Pump.Hooks :=
    { onBeforeClose := do
        precCell.atomically do
          let n ← get
          set (n + 1)
        pure (.error "before-close boom") }
  let precPump ← LeanIn.Task.Async.ofIO
    (Pump.new {} precFuse.source precStop.source defaultHandler precHooks)
  let precReads : List (Except SourceFailure (Option ByteArray)) :=
    [.ok (some (initRequestFrame 0x806 kernelFlags kernelFlags2)),
     .error (.io "early boom")]
  let precResult ← runPumpWithReads precPump precFuse precReads
  let precCalls ← LeanIn.Task.Async.ofIO (precCell.atomically do pure (← get))
  let precFuseSnap ← LeanIn.Task.Async.ofIO precFuse.snapshot
  let precStopSnap ← LeanIn.Task.Async.ofIO precStop.snapshot
  let readFailPreserved := match precResult with
    | .error (.readFailed detail) => detail.contains "early boom"
    | _ => false
  cases := cases ++
    [ checkCond "earlier read failure is preserved over onBeforeClose cleanup failure"
        readFailPreserved (describePumpResult precResult)
    , checkEq "onBeforeClose still invoked once with an earlier failure" (1 : Nat) precCalls
    , checkEq "earlier failure still closes fuse once" (1 : Nat)
        precFuseSnap.closeCalls
    , checkEq "earlier failure still closes stop once" (1 : Nat)
        precStopSnap.closeCalls ]
  pure { name, cases }

-- Main ----------------------------------------------------------------------------------------

private def allGroups : LeanIn.Task.Async (List CheckGroup) := do
  let pass3 ← LeanIn.Task.Async.ofIO pass3GroupIO
  let pass8 ← pass8Group
  pure [pass3, pass8]

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let outcome : Except String (List CheckGroup) ←
    try
      let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3 allGroups
      pure (.ok groups)
    catch err => pure (.error (toString err))
  let ok ← match outcome with
    | .ok groups => runGroups groups
    | .error detail =>
      let group : CheckGroup :=
        { name := "passthrough contract check", cases :=
          [failCase "group execution completes" detail] }
      runGroups [group]
  pure (if ok then 0 else 1)

end PassthroughContractCheck

def main : IO UInt32 := PassthroughContractCheck.main
