import Std
import LeanIn
import LeanIn.Runtime.Io
import Fuse.Op
import Fuse.Wire
import Fuse.Session
import LeanInFuse
import LeanInFuseDevice

/-!
# `leanin-fuse-passthrough-contract-check`

Executable behavior contract for the passthrough device boundary. Six groups exercise the
public package surface over deterministic fakes:

- PASS3: header-derived passthrough ABI agreement against an independent C fixture compiled from
  `<linux/fuse.h>`, native argument-buffer accessors, `Backing.rawOpen`/`rawClose` driven through
  an injected ioctl closure, `Shim.openReadOnly`, and raw-fd ioctl typed errno on a non-FUSE
  descriptor and a closed owned descriptor;
- PASS8: passthrough session configuration, INIT negotiation propagation through
  `Hooks.onNegotiated` and `Pump.Snapshot.negotiatedProtocol`, default conservative negotiation,
  and the `Hooks.onFuseSource`/`onBeforeClose` lifecycle ordering and cleanup-failure semantics;
- PASS1: backing-id lifecycle through `Backing.Adapter.register`/`release`, including reuse,
  reference-counted release, reopen, per-node independence, and signed logical-id keys;
- PASS2: adapter errors, rollback, close failure, duplicate/conflict refusals, idempotent
  release and `closeAll`, negotiation gating, and `Error.toErrno`/`describe` mapping;
- PASS4: mixed request replies over `Fuse.Mem` through async `Passthrough.handlerWithStats`/`handler`,
  including backing open rewrite, virtual files, metadata pass-through, backing-read `ENOSYS`,
  denied opens, rollback, release failure replies, statistics, and `errnoToFuse`;
- PASS23: adapter notification `ENOENT` suppression continues later frames;
- PASS24: fatal adapter write regressions — a non-notification `ENOENT` reply failure and a
  notification failure with a non-`ENOENT` error drop later queued frames.
- PASS9: optional `Pump.BlockingRunner` offload of adapter registration and release through
  `Passthrough.handlerWithStats`/`handler`, with inline behavior when absent and preserved replies
  and statistics under blocking failures;
- PASS10: write-intent `OPEN` on a writable backing entry allocates a handle, registers a kernel
  backing id, replies `FOPEN_PASSTHROUGH`, and `RELEASE` closes the kernel backing id;
- PASS11: read-intent and write-intent opens on a writable backing entry share the node's kernel
  backing id with reference counting and last-release close;
- PASS12: writable backing write-intent refusals (`O_TRUNC` `EROFS`, policy/mode errno, non-writable
  backing `EROFS` via Mem) with no Mem state or platform change and exact `deniedOpens` deltas;
- PASS13: unnegotiated and EPERM registration failures reply `.perm` with Mem handle rollback,
  monotonic `nextFh`, and exact adapter error/snapshot/counter/`lastError` records;
- PASS14: writable virtual userspace delegation for write-category requests and metadata deltas,
  with backing passthrough handle `WRITE` refused as `ENOSYS` without userspace fallback;
- PASS15: blocking-runner write-intent backing grant and EPERM failure preserve replies, adapter
  records, rollback, and exact `lastError`;
- PASS16: source audit of the additive writable-path `Stats` fields, their zero defaults, and
  their increment sites.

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

-- Fake backing platform for adapter and handler checks ----------------------------------------

private structure FakePlatformState where
  openScript : List (Except Int32 UInt32) := []
  closeScript : List (Except Int32 Unit) := []
  openIoctlScript : List (Except Int32 Int32) := []
  closeIoctlScript : List (Except Int32 Int32) := []
  openKeys : List UInt64 := []
  closedFds : List UInt32 := []
  openIoctls : List OpenIoctlObs := []
  closeIoctls : List CloseIoctlObs := []
  ioctlCalls : Nat := 0
  openCalls : Nat := 0
  closeCalls : Nat := 0

private structure FakeObs where
  openKeys : List UInt64 := []
  closedFds : List UInt32 := []
  openIoctls : List OpenIoctlObs := []
  closeIoctls : List CloseIoctlObs := []
  ioctlCalls : Nat := 0
  openCalls : Nat := 0
  closeCalls : Nat := 0

private structure FakePlatform where
  abi : Shim.Abi
  cell : Std.Mutex FakePlatformState

private def FakePlatform.snapshot (fp : FakePlatform) : IO FakeObs :=
  fp.cell.atomically do
    let st ← get
    pure
      { openKeys := st.openKeys
        closedFds := st.closedFds
        openIoctls := st.openIoctls
        closeIoctls := st.closeIoctls
        ioctlCalls := st.ioctlCalls
        openCalls := st.openCalls
        closeCalls := st.closeCalls }

private def popScript {α : Type} (script : List (Except Int32 α))
    (fallback : Except Int32 α) : Except Int32 α × List (Except Int32 α) :=
  match script with
  | result :: rest => (result, rest)
  | [] => (fallback, [])

private structure ReleaseGate where
  cell : Std.Mutex Bool
  cv : Std.Condvar

private def ReleaseGate.new : IO ReleaseGate := do
  let cell ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  pure { cell := cell, cv := cv }

private def ReleaseGate.wait (g : ReleaseGate) : IO Unit := do
  let mut opened := false
  while !opened do
    let current ← g.cell.atomically do pure (← get)
    opened := current
  pure ()

private def ReleaseGate.open (g : ReleaseGate) : IO Unit :=
  g.cell.atomically do
    set true
    g.cv.notifyAll

private structure PlatformGate where
  gate : ReleaseGate
  enteredJoin : Option (LeanIn.Task.Join Unit) := none
  push : Option (LeanIn.Task.Item → BaseIO Unit) := none

private def PlatformGate.enterAndWait (pg : PlatformGate) : IO Unit := do
  match pg.enteredJoin, pg.push with
  | some j, some push => LeanIn.Task.Join.resolveFirst j push ()
  | _, _ => pure ()
  pg.gate.wait

private structure PlatformGates where
  openBacking : Option PlatformGate := none
  openIoctl : Option PlatformGate := none
  closeIoctl : Option PlatformGate := none

private def runPlatformGate (gates : Option PlatformGates)
    (select : PlatformGates → Option PlatformGate) : IO Unit := do
  match gates with
  | none => pure ()
  | some gs =>
      match select gs with
      | none => pure ()
      | some pg => pg.enterAndWait

private def mkFakePlatform (abi : Shim.Abi)
    (openScript : List (Except Int32 UInt32) := [])
    (closeScript : List (Except Int32 Unit) := [])
    (openIoctlScript : List (Except Int32 Int32) := [])
    (closeIoctlScript : List (Except Int32 Int32) := [])
    (gates : Option PlatformGates := none)
    (throwOpenBacking : Option String := none) :
    IO (Backing.Platform × FakePlatform) := do
  let cell ← Std.Mutex.new
    ({ openScript := openScript
       closeScript := closeScript
       openIoctlScript := openIoctlScript
       closeIoctlScript := closeIoctlScript } : FakePlatformState)
  let fp : FakePlatform := { abi := abi, cell := cell }
  let platform : Backing.Platform :=
    { abi := abi
      ioctl := fun request arg => do
        if request == abi.iocBackingOpen then
          let mapFd ← Shim.backingMapFd arg
          let mapFlags ← Shim.backingMapFlags arg
          let mapPadding ← Shim.backingMapPadding arg
          let obs : OpenIoctlObs :=
            { request := request
              arg := arg
              mapFd := mapFd
              mapFlags := mapFlags
              mapPadding := mapPadding }
          let scripted ← cell.atomically do
            let st ← get
            let (scripted, rest) := popScript st.openIoctlScript (.error 5)
            set { st with
              openIoctls := st.openIoctls ++ [obs]
              ioctlCalls := st.ioctlCalls + 1
              openIoctlScript := rest }
            pure scripted
          runPlatformGate gates (fun gs => gs.openIoctl)
          pure scripted
        else
          let value ← Shim.backingU32Get arg
          let obs : CloseIoctlObs :=
            { request := request
              arg := arg
              value := value }
          let scripted ← cell.atomically do
            let st ← get
            let (scripted, rest) := popScript st.closeIoctlScript (.error 5)
            set { st with
              closeIoctls := st.closeIoctls ++ [obs]
              ioctlCalls := st.ioctlCalls + 1
              closeIoctlScript := rest }
            pure scripted
          runPlatformGate gates (fun gs => gs.closeIoctl)
          pure scripted
      openBacking := fun key => do
        let scripted ← cell.atomically do
          let st ← get
          let (scripted, rest) := popScript st.openScript (.error 2)
          set { st with
            openKeys := st.openKeys ++ [key]
            openCalls := st.openCalls + 1
            openScript := rest }
          pure scripted
        runPlatformGate gates (fun gs => gs.openBacking)
        match throwOpenBacking with
        | some msg => throw (IO.userError msg)
        | none => pure scripted
      closeBacking := fun rawFd => do
        cell.atomically do
          let st ← get
          let (scripted, rest) := popScript st.closeScript (.error 5)
          set { st with
            closedFds := st.closedFds ++ [rawFd]
            closeCalls := st.closeCalls + 1
            closeScript := rest }
          pure scripted }
  pure (platform, fp)

private def newCapturingAdapter (platform : Backing.Platform) (negotiated : Bool := true) :
    IO (Backing.Adapter × Std.Mutex (List Backing.Error)) := do
  let cell ← Std.Mutex.new ([] : List Backing.Error)
  let adapter ← Backing.Adapter.new platform (negotiated := negotiated)
    (onError := some fun err => do
      cell.atomically do
        let current ← get
        set (current ++ [err]))
  pure (adapter, cell)

private def captureErrorList (cell : Std.Mutex (List Backing.Error)) :
    IO (List Backing.Error) :=
  cell.atomically do pure (← get)

private def checkOpenObsAt (label : String) (abi : Shim.Abi) (obs : FakeObs) (index : Nat)
    (fd : UInt32) : List CheckCase :=
  match obs.openIoctls[index]? with
  | none =>
    [ failCase s!"{label}: backing-open ioctl observed"
        s!"open ioctl count {obs.openIoctls.length}" ]
  | some o =>
    [ checkEq s!"{label}: uses header-derived iocBackingOpen request"
        abi.iocBackingOpen o.request
    , checkCond s!"{label}: passes nonzero fuse_backing_map pointer" (o.arg != 0)
        s!"arg pointer {o.arg}"
    , checkEq s!"{label}: map fd binds requested backing fd" fd.toInt32 o.mapFd
    , checkEq s!"{label}: map flags = 0" (0 : UInt32) o.mapFlags
    , checkEq s!"{label}: map padding = 0" (0 : UInt64) o.mapPadding ]

private def checkCloseObsAt (label : String) (abi : Shim.Abi) (obs : FakeObs) (index : Nat)
    (backingId : UInt32) : List CheckCase :=
  match obs.closeIoctls[index]? with
  | none =>
    [ failCase s!"{label}: backing-close ioctl observed"
        s!"close ioctl count {obs.closeIoctls.length}" ]
  | some o =>
    [ checkEq s!"{label}: uses header-derived iocBackingClose request"
        abi.iocBackingClose o.request
    , checkCond s!"{label}: passes nonzero uint32_t pointer" (o.arg != 0)
        s!"arg pointer {o.arg}"
    , checkEq s!"{label}: uint32 argument holds backing id" backingId o.value ]

private def optionStringContains (value : Option String) (needle : String) : Bool :=
  match value with
  | some text => text.contains needle
  | none => false

private def checkByteEq (label : String) (expected observed : ByteArray) : CheckCase :=
  if expected.toList == observed.toList then
    okCase label
  else
    failCase label
      s!"expected {expected.size} bytes, observed {observed.size} bytes"

private def checkErrorMapping (label : String) (err : Backing.Error) (expectedErrno : Int32)
    (tokens : List String) : List CheckCase :=
  let text := Backing.Error.describe err
  [ checkEq s!"{label}: toErrno" expectedErrno (Backing.Error.toErrno err)
  , checkCond s!"{label}: describe nonempty" (!text.isEmpty) "describe is empty" ] ++
    tokens.map fun token =>
      checkCond s!"{label}: describe names {token}" (text.contains token)
        s!"describe {text} lacks {token}"

-- PASS1: backing-id lifecycle -----------------------------------------------------------------

private def pass1GroupIO : IO CheckGroup := do
  let name := "PASS1 backing-id lifecycle: open, reuse, release, reopen, per-node independence"
  let a ← Shim.abi
  let (platform, fp) ← mkFakePlatform a
    (openScript := [.ok 41, .ok 42, .ok 43])
    (closeScript := [.ok (), .ok (), .ok ()])
    (openIoctlScript := [.ok 7, .ok 9, .ok 11])
    (closeIoctlScript := [.ok 0])
  let adapter ← Backing.Adapter.new platform (negotiated := true)
  let mut cases : List CheckCase := []

  -- 1. first registration opens fd 41 / kernel id 7.
  let r1 ← Backing.Adapter.register adapter 10 2 5
  cases := cases ++
    [ checkEq "PASS1.1 register fh=10 node=2 logical=5 returns kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) r1 ]
  let obs1 ← fp.snapshot
  cases := cases ++
    [ checkEq "PASS1.1 openBacking called once" (1 : Nat) obs1.openCalls
    , checkEq "PASS1.1 openBacking key equals logicalIdKey 5"
        [Backing.logicalIdKey 5] obs1.openKeys
    , checkEq "PASS1.1 closeBacking called once" (1 : Nat) obs1.closeCalls
    , checkEq "PASS1.1 closeBacking closed fd 41" [41] obs1.closedFds
    , checkEq "PASS1.1 backing-open ioctl count 1" (1 : Nat) obs1.openIoctls.length
    , checkEq "PASS1.1 backing-close ioctl count 0" (0 : Nat) obs1.closeIoctls.length
    , checkEq "PASS1.1 ioctl call count 1" (1 : Nat) obs1.ioctlCalls ] ++
    checkOpenObsAt "PASS1.1" a obs1 0 41
  let s1 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.1 snapshot kernelOpens = 1" (1 : Nat) s1.kernelOpens
    , checkEq "PASS1.1 snapshot reuses = 0" (0 : Nat) s1.reuses
    , checkEq "PASS1.1 snapshot kernelCloses = 0" (0 : Nat) s1.kernelCloses
    , checkEq "PASS1.1 snapshot registerFailures = 0" (0 : Nat) s1.registerFailures
    , checkEq "PASS1.1 snapshot entries bind node, logical id, kernel id, refs"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 7, refs := 1 }] :
          List Backing.Entry) s1.entries
    , checkEq "PASS1.1 snapshot handles bind fh, node, logical id, kernel id"
        ([{ fh := 10, nodeId := 2, logicalId := 5, kernelBackingId := 7 }] :
          List Backing.HandleBinding) s1.handles
    , checkEq "PASS1.1 snapshot activeEntries = 1" (1 : Nat) s1.activeEntries
    , checkEq "PASS1.1 snapshot activeHandles = 1" (1 : Nat) s1.activeHandles ]

  -- 2. second open of the same node reuses kernel id 7.
  let r2 ← Backing.Adapter.register adapter 11 2 5
  let obs2 ← fp.snapshot
  let s2 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.2 second register returns reused kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) r2
    , checkEq "PASS1.2 openBacking count unchanged" (1 : Nat) obs2.openCalls
    , checkEq "PASS1.2 open keys unchanged" [5] obs2.openKeys
    , checkEq "PASS1.2 backing-open ioctl count unchanged" (1 : Nat)
        obs2.openIoctls.length
    , checkEq "PASS1.2 closeBacking count unchanged" (1 : Nat) obs2.closeCalls
    , checkEq "PASS1.2 snapshot reuses = 1" (1 : Nat) s2.reuses
    , checkEq "PASS1.2 snapshot kernelOpens = 1" (1 : Nat) s2.kernelOpens
    , checkEq "PASS1.2 snapshot entry refs = 2"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 7, refs := 2 }] :
          List Backing.Entry) s2.entries
    , checkEq "PASS1.2 snapshot both handles bind node 2 and kernel id 7"
        ([{ fh := 10, nodeId := 2, logicalId := 5, kernelBackingId := 7 },
          { fh := 11, nodeId := 2, logicalId := 5, kernelBackingId := 7 }] :
            List Backing.HandleBinding) s2.handles
    , checkEq "PASS1.2 snapshot activeHandles = 2" (2 : Nat) s2.activeHandles ]

  -- 3. releasing one of two handles leaves the backing live.
  let rel1 ← Backing.Adapter.release adapter 10
  let obs3 ← fp.snapshot
  let s3 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.3 release fh=10 returns ok"
        (Except.ok () : Except Backing.Error Unit) rel1
    , checkEq "PASS1.3 no backing-close ioctl on reference decrement" (0 : Nat)
        obs3.closeIoctls.length
    , checkEq "PASS1.3 snapshot entry refs = 1"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 7, refs := 1 }] :
          List Backing.Entry) s3.entries
    , checkEq "PASS1.3 snapshot only handle 11 remains"
        ([{ fh := 11, nodeId := 2, logicalId := 5, kernelBackingId := 7 }] :
          List Backing.HandleBinding) s3.handles
    , checkEq "PASS1.3 snapshot releases = 1" (1 : Nat) s3.releases
    , checkEq "PASS1.3 snapshot kernelCloses = 0" (0 : Nat) s3.kernelCloses
    , checkEq "PASS1.3 snapshot activeEntries = 1" (1 : Nat) s3.activeEntries
    , checkEq "PASS1.3 snapshot activeHandles = 1" (1 : Nat) s3.activeHandles ]

  -- 4. releasing the last handle closes kernel id 7.
  let rel2 ← Backing.Adapter.release adapter 11
  let obs4 ← fp.snapshot
  let s4 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.4 release fh=11 returns ok"
        (Except.ok () : Except Backing.Error Unit) rel2
    , checkEq "PASS1.4 exactly one backing-close ioctl issued" (1 : Nat)
        obs4.closeIoctls.length ] ++
    checkCloseObsAt "PASS1.4" a obs4 0 7 ++
    [ checkEq "PASS1.4 snapshot entries empty" ([] : List Backing.Entry) s4.entries
    , checkEq "PASS1.4 snapshot handles empty" ([] : List Backing.HandleBinding) s4.handles
    , checkEq "PASS1.4 snapshot activeEntries = 0" (0 : Nat) s4.activeEntries
    , checkEq "PASS1.4 snapshot activeHandles = 0" (0 : Nat) s4.activeHandles
    , checkEq "PASS1.4 snapshot releases = 2" (2 : Nat) s4.releases
    , checkEq "PASS1.4 snapshot kernelCloses = 1" (1 : Nat) s4.kernelCloses ]

  -- 5. reopening the released node allocates the next scripted kernel id.
  let r5 ← Backing.Adapter.register adapter 12 2 5
  let obs5 ← fp.snapshot
  let s5 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.5 reopen returns next scripted kernel id 9"
        (Except.ok (9 : UInt32) : Except Backing.Error UInt32) r5
    , checkEq "PASS1.5 openBacking called a second time" (2 : Nat) obs5.openCalls
    , checkEq "PASS1.5 openBacking keys are both logicalIdKey 5" [5, 5] obs5.openKeys
    , checkEq "PASS1.5 closeBacking closed descriptors 41 and 42"
        [41, 42] obs5.closedFds
    , checkEq "PASS1.5 backing-open ioctl count is 2" (2 : Nat)
        obs5.openIoctls.length
    , checkEq "PASS1.5 ioctl call count is 3" (3 : Nat) obs5.ioctlCalls ] ++
    checkOpenObsAt "PASS1.5" a obs5 1 42 ++
    [ checkEq "PASS1.5 snapshot kernelOpens = 2" (2 : Nat) s5.kernelOpens
    , checkEq "PASS1.5 snapshot reuses remains 1" (1 : Nat) s5.reuses
    , checkEq "PASS1.5 snapshot entry binds new kernel id 9"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 9, refs := 1 }] :
          List Backing.Entry) s5.entries
    , checkEq "PASS1.5 snapshot handle binds fh 12 to kernel id 9"
        ([{ fh := 12, nodeId := 2, logicalId := 5, kernelBackingId := 9 }] :
          List Backing.HandleBinding) s5.handles ]

  -- 6. another node gets its own independent registration.
  let r6 ← Backing.Adapter.register adapter 13 3 6
  let obs6 ← fp.snapshot
  let s6 ← Backing.Adapter.snapshot adapter
  cases := cases ++
    [ checkEq "PASS1.6 register node=3 logical=6 returns kernel id 11"
        (Except.ok (11 : UInt32) : Except Backing.Error UInt32) r6
    , checkEq "PASS1.6 openBacking called a third time" (3 : Nat) obs6.openCalls
    , checkEq "PASS1.6 openBacking keys are 5, 5, 6" [5, 5, 6] obs6.openKeys
    , checkEq "PASS1.6 closeBacking closed descriptors 41, 42, 43"
        [41, 42, 43] obs6.closedFds
    , checkEq "PASS1.6 backing-open ioctl count is 3" (3 : Nat)
        obs6.openIoctls.length ] ++
    checkOpenObsAt "PASS1.6" a obs6 2 43 ++
    [ checkEq "PASS1.6 snapshot holds both independent entries"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 9, refs := 1 },
          { nodeId := 3, logicalId := 6, kernelBackingId := 11, refs := 1 }] :
            List Backing.Entry) s6.entries
    , checkEq "PASS1.6 snapshot holds two independent handles"
        ([{ fh := 12, nodeId := 2, logicalId := 5, kernelBackingId := 9 },
          { fh := 13, nodeId := 3, logicalId := 6, kernelBackingId := 11 }] :
            List Backing.HandleBinding) s6.handles
    , checkEq "PASS1.6 snapshot kernelOpens = 3" (3 : Nat) s6.kernelOpens
    , checkEq "PASS1.6 snapshot reuses remains 1" (1 : Nat) s6.reuses ]

  -- 7. signed logical ids map to two's-complement keys.
  cases := cases ++
    [ checkEq "PASS1.7 logicalIdKey (-1) equals 0xffffffff"
        (4294967295 : UInt64) (Backing.logicalIdKey (-1))
    , checkEq "PASS1.7 logicalIdKey 0 equals 0" (0 : UInt64) (Backing.logicalIdKey 0)
    , checkEq "PASS1.7 logicalIdKey 5 equals 5" (5 : UInt64) (Backing.logicalIdKey 5)
    , checkCond "PASS1.7 logicalIdKey (-1) differs from logicalIdKey 0"
        (Backing.logicalIdKey (-1) != Backing.logicalIdKey 0) "keys are equal" ]
  let (platformS, fpS) ← mkFakePlatform a
    (openScript := [.ok 61])
    (closeScript := [.ok ()])
    (openIoctlScript := [.ok 77])
  let adapterS ← Backing.Adapter.new platformS (negotiated := true)
  let rs ← Backing.Adapter.register adapterS 1 9 (-3)
  let obsS ← fpS.snapshot
  cases := cases ++
    [ checkEq "PASS1.7 register logicalId=-3 returns scripted kernel id 77"
        (Except.ok (77 : UInt32) : Except Backing.Error UInt32) rs
    , checkEq "PASS1.7 openBacking key is UInt64.ofNat (-3).toUInt32"
        [UInt64.ofNat ((-3 : Int32).toUInt32.toNat)] obsS.openKeys
    , checkEq "PASS1.7 openBacking key equals logicalIdKey (-3)"
        [Backing.logicalIdKey (-3)] obsS.openKeys
    , checkEq "PASS1.7 closeBacking closed descriptor 61" [61] obsS.closedFds ] ++
    checkOpenObsAt "PASS1.7" a obsS 0 61
  pure { name, cases }

-- PASS2: adapter errors, rollback, closeAll, and negotiation gating ---------------------------

private def pass2GroupIO : IO CheckGroup := do
  let name := "PASS2 adapter errors, rollback, close failure, closeAll, and negotiation gating"
  let a ← Shim.abi
  let mut cases : List CheckCase := []

  -- 1. backing-open failure leaves nothing behind.
  let (p1, fp1) ← mkFakePlatform a (openScript := [.error 2])
  let (ad1, err1) ← newCapturingAdapter p1 (negotiated := true)
  let r1 ← Backing.Adapter.register ad1 20 2 5
  let obs1 ← fp1.snapshot
  let s1 ← Backing.Adapter.snapshot ad1
  let er1 ← captureErrorList err1
  cases := cases ++
    [ checkEq "PASS2.1 open failure returns openBackingFailed 5 2"
        (Except.error (Backing.Error.openBackingFailed 5 2) :
          Except Backing.Error UInt32) r1
    , checkEq "PASS2.1 no ioctl calls" (0 : Nat) obs1.ioctlCalls
    , checkEq "PASS2.1 no closeBacking calls" (0 : Nat) obs1.closeCalls
    , checkEq "PASS2.1 openBacking key 5" [5] obs1.openKeys
    , checkEq "PASS2.1 snapshot entries empty" ([] : List Backing.Entry) s1.entries
    , checkEq "PASS2.1 snapshot handles empty" ([] : List Backing.HandleBinding) s1.handles
    , checkEq "PASS2.1 snapshot registerFailures = 1" (1 : Nat) s1.registerFailures
    , checkEq "PASS2.1 snapshot kernelOpens = 0" (0 : Nat) s1.kernelOpens
    , checkEq "PASS2.1 onError captured openBackingFailed 5 2"
        [Backing.Error.openBackingFailed 5 2] er1
    , checkEq "PASS2.1 toErrno is 2" (2 : Int32)
        (Backing.Error.toErrno (.openBackingFailed 5 2)) ]

  -- 2. registration ioctl failure closes the userspace descriptor.
  let (p2, fp2) ← mkFakePlatform a
    (openScript := [.ok 51])
    (closeScript := [.ok ()])
    (openIoctlScript := [.error 1])
  let (ad2, err2) ← newCapturingAdapter p2 (negotiated := true)
  let r2 ← Backing.Adapter.register ad2 21 2 5
  let obs2 ← fp2.snapshot
  let s2 ← Backing.Adapter.snapshot ad2
  let er2 ← captureErrorList err2
  cases := cases ++
    [ checkEq "PASS2.2 ioctl failure returns registerFailed 5 1 none"
        (Except.error (Backing.Error.registerFailed 5 1 none) :
          Except Backing.Error UInt32) r2
    , checkEq "PASS2.2 closeBacking called once" (1 : Nat) obs2.closeCalls
    , checkEq "PASS2.2 closeBacking closed fd 51" [51] obs2.closedFds
    , checkEq "PASS2.2 backing-open ioctl count 1" (1 : Nat) obs2.openIoctls.length
    , checkEq "PASS2.2 backing-close ioctl count 0" (0 : Nat) obs2.closeIoctls.length ] ++
    checkOpenObsAt "PASS2.2" a obs2 0 51 ++
    [ checkEq "PASS2.2 snapshot entries empty" ([] : List Backing.Entry) s2.entries
    , checkEq "PASS2.2 snapshot handles empty" ([] : List Backing.HandleBinding) s2.handles
    , checkEq "PASS2.2 snapshot registerFailures = 1" (1 : Nat) s2.registerFailures
    , checkEq "PASS2.2 snapshot kernelOpens = 0" (0 : Nat) s2.kernelOpens
    , checkEq "PASS2.2 snapshot closeFailures = 0" (0 : Nat) s2.closeFailures
    , checkEq "PASS2.2 onError captured registerFailed 5 1 none"
        [Backing.Error.registerFailed 5 1 none] er2
    , checkEq "PASS2.2 toErrno is 1" (1 : Int32)
        (Backing.Error.toErrno (.registerFailed 5 1 none)) ]

  -- 3. ioctl failure plus backing-fd close failure records both errnos.
  let (p3, fp3) ← mkFakePlatform a
    (openScript := [.ok 52])
    (closeScript := [.error 5])
    (openIoctlScript := [.error 13])
  let (ad3, err3) ← newCapturingAdapter p3 (negotiated := true)
  let r3 ← Backing.Adapter.register ad3 22 2 5
  let obs3 ← fp3.snapshot
  let s3 ← Backing.Adapter.snapshot ad3
  let er3 ← captureErrorList err3
  cases := cases ++
    [ checkEq "PASS2.3 ioctl and close failure returns registerFailed 5 13 (some 5)"
        (Except.error (Backing.Error.registerFailed 5 13 (some 5)) :
          Except Backing.Error UInt32) r3
    , checkEq "PASS2.3 closeBacking called once with 52" [52] obs3.closedFds
    , checkEq "PASS2.3 snapshot entries empty" ([] : List Backing.Entry) s3.entries
    , checkEq "PASS2.3 snapshot handles empty" ([] : List Backing.HandleBinding) s3.handles
    , checkEq "PASS2.3 snapshot registerFailures = 1" (1 : Nat) s3.registerFailures
    , checkEq "PASS2.3 snapshot closeFailures = 1" (1 : Nat) s3.closeFailures
    , checkEq "PASS2.3 snapshot kernelOpens = 0" (0 : Nat) s3.kernelOpens
    , checkEq "PASS2.3 onError captured registerFailed 5 13 (some 5)"
        [Backing.Error.registerFailed 5 13 (some 5)] er3
    , checkEq "PASS2.3 toErrno is 13" (13 : Int32)
        (Backing.Error.toErrno (.registerFailed 5 13 (some 5))) ]

  -- 4. backing-fd close failure after successful registration rolls back kernel id 8.
  let (p4, fp4) ← mkFakePlatform a
    (openScript := [.ok 53])
    (closeScript := [.error 5])
    (openIoctlScript := [.ok 8])
    (closeIoctlScript := [.ok 0])
  let (ad4, err4) ← newCapturingAdapter p4 (negotiated := true)
  let r4 ← Backing.Adapter.register ad4 23 2 5
  let obs4 ← fp4.snapshot
  let s4 ← Backing.Adapter.snapshot ad4
  let er4 ← captureErrorList err4
  cases := cases ++
    [ checkEq "PASS2.4 close failure after registration returns closeBackingFailed 5 5 8 none"
        (Except.error (Backing.Error.closeBackingFailed 5 5 8 none) :
          Except Backing.Error UInt32) r4
    , checkEq "PASS2.4 rollback issues one backing-close ioctl" (1 : Nat)
        obs4.closeIoctls.length ] ++
    checkCloseObsAt "PASS2.4" a obs4 0 8 ++
    [ checkEq "PASS2.4 snapshot entries empty" ([] : List Backing.Entry) s4.entries
    , checkEq "PASS2.4 snapshot handles empty" ([] : List Backing.HandleBinding) s4.handles
    , checkEq "PASS2.4 snapshot registerFailures = 1" (1 : Nat) s4.registerFailures
    , checkEq "PASS2.4 snapshot kernelOpens = 1" (1 : Nat) s4.kernelOpens
    , checkEq "PASS2.4 snapshot kernelCloses = 1" (1 : Nat) s4.kernelCloses
    , checkEq "PASS2.4 snapshot closeFailures = 0" (0 : Nat) s4.closeFailures
    , checkEq "PASS2.4 onError captured closeBackingFailed 5 5 8 none"
        [Backing.Error.closeBackingFailed 5 5 8 none] er4
    , checkEq "PASS2.4 toErrno is 5" (5 : Int32)
        (Backing.Error.toErrno (.closeBackingFailed 5 5 8 none)) ]

  -- 5. rollback close also failing records the rollback errno.
  let (p5, fp5) ← mkFakePlatform a
    (openScript := [.ok 53])
    (closeScript := [.error 5])
    (openIoctlScript := [.ok 8])
    (closeIoctlScript := [.error 13])
  let (ad5, err5) ← newCapturingAdapter p5 (negotiated := true)
  let r5 ← Backing.Adapter.register ad5 23 2 5
  let obs5 ← fp5.snapshot
  let s5 ← Backing.Adapter.snapshot ad5
  let er5 ← captureErrorList err5
  cases := cases ++
    [ checkEq "PASS2.5 failed rollback returns closeBackingFailed 5 5 8 (some 13)"
        (Except.error (Backing.Error.closeBackingFailed 5 5 8 (some 13)) :
          Except Backing.Error UInt32) r5
    , checkEq "PASS2.5 rollback issues one backing-close ioctl" (1 : Nat)
        obs5.closeIoctls.length ] ++
    checkCloseObsAt "PASS2.5" a obs5 0 8 ++
    [ checkEq "PASS2.5 snapshot entries empty" ([] : List Backing.Entry) s5.entries
    , checkEq "PASS2.5 snapshot handles empty" ([] : List Backing.HandleBinding) s5.handles
    , checkEq "PASS2.5 snapshot registerFailures = 1" (1 : Nat) s5.registerFailures
    , checkEq "PASS2.5 snapshot kernelOpens = 1" (1 : Nat) s5.kernelOpens
    , checkEq "PASS2.5 snapshot kernelCloses = 0" (0 : Nat) s5.kernelCloses
    , checkEq "PASS2.5 snapshot closeFailures = 1" (1 : Nat) s5.closeFailures
    , checkEq "PASS2.5 onError captured closeBackingFailed 5 5 8 (some 13)"
        [Backing.Error.closeBackingFailed 5 5 8 (some 13)] er5
    , checkEq "PASS2.5 toErrno is 5" (5 : Int32)
        (Backing.Error.toErrno (.closeBackingFailed 5 5 8 (some 13))) ]

  -- 6. duplicate handle and node conflict do not touch the platform.
  let (p6, fp6) ← mkFakePlatform a
    (openScript := [.ok 41])
    (closeScript := [.ok ()])
    (openIoctlScript := [.ok 7])
  let (ad6, err6) ← newCapturingAdapter p6 (negotiated := true)
  let r6a ← Backing.Adapter.register ad6 30 2 5
  let obs6a ← fp6.snapshot
  let s6a ← Backing.Adapter.snapshot ad6
  let r6b ← Backing.Adapter.register ad6 30 9 5
  let obs6b ← fp6.snapshot
  let s6b ← Backing.Adapter.snapshot ad6
  let r6c ← Backing.Adapter.register ad6 31 2 6
  let obs6c ← fp6.snapshot
  let s6c ← Backing.Adapter.snapshot ad6
  let er6 ← captureErrorList err6
  cases := cases ++
    [ checkEq "PASS2.6 initial registration succeeds with kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) r6a
    , checkEq "PASS2.6 duplicate handle returns duplicateHandle 30"
        (Except.error (Backing.Error.duplicateHandle 30) :
          Except Backing.Error UInt32) r6b
    , checkEq "PASS2.6 duplicate handle makes no new open/ioctl/close calls"
        (obs6a.openCalls, obs6a.ioctlCalls, obs6a.closeCalls)
        (obs6b.openCalls, obs6b.ioctlCalls, obs6b.closeCalls)
    , checkEq "PASS2.6 duplicate handle increments registerFailures"
        (1 : Nat) s6b.registerFailures
    , checkEq "PASS2.6 duplicate handle leaves entries unchanged"
        s6a.entries s6b.entries
    , checkEq "PASS2.6 duplicate handle leaves handles unchanged"
        s6a.handles s6b.handles
    , checkEq "PASS2.6 duplicate handle toErrno is 22" (22 : Int32)
        (Backing.Error.toErrno (.duplicateHandle 30))
    , checkEq "PASS2.6 node conflict returns nodeConflict 2 5 6"
        (Except.error (Backing.Error.nodeConflict 2 5 6) :
          Except Backing.Error UInt32) r6c
    , checkEq "PASS2.6 node conflict makes no new open/ioctl calls"
        (obs6b.openCalls, obs6b.ioctlCalls)
        (obs6c.openCalls, obs6c.ioctlCalls)
    , checkEq "PASS2.6 node conflict increments registerFailures to 2"
        (2 : Nat) s6c.registerFailures
    , checkEq "PASS2.6 node conflict leaves node 2 entry at logical 5 and kernel 7"
        ([{ nodeId := 2, logicalId := 5, kernelBackingId := 7, refs := 1 }] :
          List Backing.Entry) s6c.entries
    , checkEq "PASS2.6 node conflict toErrno is 16" (16 : Int32)
        (Backing.Error.toErrno (.nodeConflict 2 5 6))
    , checkEq "PASS2.6 onError captured duplicateHandle then nodeConflict"
        [Backing.Error.duplicateHandle 30, Backing.Error.nodeConflict 2 5 6] er6 ]

  -- 7. unknown release and double release are no-ops.
  let (p7, fp7) ← mkFakePlatform a
    (openScript := [.ok 41])
    (closeScript := [.ok ()])
    (openIoctlScript := [.ok 7])
    (closeIoctlScript := [.ok 0])
  let (ad7, _err7) ← newCapturingAdapter p7 (negotiated := true)
  let rr7a ← Backing.Adapter.release ad7 999
  let obs7a ← fp7.snapshot
  let s7a ← Backing.Adapter.snapshot ad7
  cases := cases ++
    [ checkEq "PASS2.7 unknown release returns ok"
        (Except.ok () : Except Backing.Error Unit) rr7a
    , checkEq "PASS2.7 unknown release makes no calls"
        (0 : Nat) (obs7a.openCalls + obs7a.ioctlCalls + obs7a.closeCalls)
    , checkEq "PASS2.7 unknown release snapshot releases = 0"
        (0 : Nat) s7a.releases
    , checkEq "PASS2.7 unknown release snapshot entries empty"
        ([] : List Backing.Entry) s7a.entries
    , checkEq "PASS2.7 unknown release snapshot handles empty"
        ([] : List Backing.HandleBinding) s7a.handles ]
  let reg7 ← Backing.Adapter.register ad7 1 2 5
  let rel7a ← Backing.Adapter.release ad7 1
  let obs7b ← fp7.snapshot
  let rel7b ← Backing.Adapter.release ad7 1
  let obs7c ← fp7.snapshot
  let s7c ← Backing.Adapter.snapshot ad7
  cases := cases ++
    [ checkEq "PASS2.7 register succeeds with kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) reg7
    , checkEq "PASS2.7 first release returns ok"
        (Except.ok () : Except Backing.Error Unit) rel7a
    , checkEq "PASS2.7 first release issues one close ioctl" (1 : Nat)
        obs7b.closeIoctls.length
    , checkEq "PASS2.7 second release returns ok"
        (Except.ok () : Except Backing.Error Unit) rel7b
    , checkEq "PASS2.7 second release issues no second close ioctl"
        (1 : Nat) obs7c.closeIoctls.length
    , checkEq "PASS2.7 second release leaves kernelCloses = 1"
        (1 : Nat) s7c.kernelCloses
    , checkEq "PASS2.7 second release leaves releases = 1"
        (1 : Nat) s7c.releases ]

  -- 8. release close failure removes the mapping and never retries.
  let (p8, fp8) ← mkFakePlatform a
    (openScript := [.ok 42])
    (closeScript := [.ok ()])
    (openIoctlScript := [.ok 12])
    (closeIoctlScript := [.error 13])
  let (ad8, err8) ← newCapturingAdapter p8 (negotiated := true)
  let reg8 ← Backing.Adapter.register ad8 40 2 5
  let rr8a ← Backing.Adapter.release ad8 40
  let s8a ← Backing.Adapter.snapshot ad8
  let er8 ← captureErrorList err8
  let rr8b ← Backing.Adapter.release ad8 40
  let obs8b ← fp8.snapshot
  let s8b ← Backing.Adapter.snapshot ad8
  cases := cases ++
    [ checkEq "PASS2.8 register succeeds with kernel id 12"
        (Except.ok (12 : UInt32) : Except Backing.Error UInt32) reg8
    , checkEq "PASS2.8 release close failure returns closeFailed 12 13"
        (Except.error (Backing.Error.closeFailed 12 13) :
          Except Backing.Error Unit) rr8a
    , checkEq "PASS2.8 release close failure snapshot entries empty"
        ([] : List Backing.Entry) s8a.entries
    , checkEq "PASS2.8 release close failure snapshot handles empty"
        ([] : List Backing.HandleBinding) s8a.handles
    , checkEq "PASS2.8 release close failure activeEntries = 0"
        (0 : Nat) s8a.activeEntries
    , checkEq "PASS2.8 release close failure activeHandles = 0"
        (0 : Nat) s8a.activeHandles
    , checkEq "PASS2.8 release close failure kernelCloses = 0"
        (0 : Nat) s8a.kernelCloses
    , checkEq "PASS2.8 release close failure closeFailures = 1"
        (1 : Nat) s8a.closeFailures
    , checkEq "PASS2.8 release close failure releases = 1"
        (1 : Nat) s8a.releases
    , checkEq "PASS2.8 onError captured closeFailed 12 13"
        [Backing.Error.closeFailed 12 13] er8
    , checkEq "PASS2.8 second release returns ok"
        (Except.ok () : Except Backing.Error Unit) rr8b
    , checkEq "PASS2.8 second release issues no further close ioctl"
        (1 : Nat) obs8b.closeIoctls.length
    , checkEq "PASS2.8 second release leaves closeFailures = 1"
        (1 : Nat) s8b.closeFailures
    , checkEq "PASS2.8 release close failure toErrno is 13" (13 : Int32)
        (Backing.Error.toErrno (.closeFailed 12 13)) ]

  -- 9. unnegotiated registration refuses before any file open or ioctl.
  let (p9, fp9) ← mkFakePlatform a
  let (ad9, err9) ← newCapturingAdapter p9 (negotiated := false)
  let r9 ← Backing.Adapter.register ad9 50 2 5
  let obs9 ← fp9.snapshot
  let s9 ← Backing.Adapter.snapshot ad9
  let er9 ← captureErrorList err9
  cases := cases ++
    [ checkEq "PASS2.9 unnegotiated register returns notNegotiated"
        (Except.error Backing.Error.notNegotiated : Except Backing.Error UInt32) r9
    , checkEq "PASS2.9 no open, close, or ioctl calls"
        (0 : Nat) (obs9.openCalls + obs9.closeCalls + obs9.ioctlCalls)
    , checkEq "PASS2.9 snapshot entries empty" ([] : List Backing.Entry) s9.entries
    , checkEq "PASS2.9 snapshot handles empty" ([] : List Backing.HandleBinding) s9.handles
    , checkEq "PASS2.9 snapshot negotiated = false" false s9.negotiated
    , checkEq "PASS2.9 snapshot registerFailures = 1" (1 : Nat) s9.registerFailures
    , checkEq "PASS2.9 onError captured notNegotiated"
        [Backing.Error.notNegotiated] er9
    , checkEq "PASS2.9 toErrno is 1" (1 : Int32)
        (Backing.Error.toErrno .notNegotiated) ]

  -- 10. setProtocol negotiation predicate and Passthrough mirror.
  let (p10, fp10) ← mkFakePlatform a
  let ad10 ← Backing.Adapter.new p10 (negotiated := false)
  let checkPredicate (label : String) (flags flags2 depth : UInt32) (expected : Bool) :
      IO (List CheckCase) := do
    Backing.Adapter.setProtocol ad10 flags flags2 depth
    let neg ← Backing.Adapter.isNegotiated ad10
    let snap ← Backing.Adapter.snapshot ad10
    let pv : Pump.ProtocolVersion :=
      { major := 7, minor := 45, flags := flags, flags2 := flags2, maxStackDepth := depth }
    let viaFlags := Backing.passthroughEnabled a flags flags2 depth
    let viaProtocol := Passthrough.protocolPassthroughEnabled a pv
    pure
      [ checkEq s!"PASS2.10 {label}: isNegotiated" expected neg
      , checkEq s!"PASS2.10 {label}: snapshot.negotiated" expected snap.negotiated
      , checkEq s!"PASS2.10 {label}: Backing.passthroughEnabled" expected viaFlags
      , checkEq s!"PASS2.10 {label}: protocolPassthroughEnabled equals passthroughEnabled"
          viaFlags viaProtocol
      , checkEq s!"PASS2.10 {label}: protocolPassthroughEnabled" expected viaProtocol ]
  cases := cases ++
    (← checkPredicate "valid flags/flags2/depth 1"
      a.fuseInitExt a.fusePassthroughFlags2 1 true)
  cases := cases ++
    (← checkPredicate "missing INIT_EXT"
      (0 : UInt32) a.fusePassthroughFlags2 1 false)
  cases := cases ++
    (← checkPredicate "missing FUSE_PASSTHROUGH"
      a.fuseInitExt (0 : UInt32) 1 false)
  cases := cases ++
    (← checkPredicate "maxStackDepth 0"
      a.fuseInitExt a.fusePassthroughFlags2 0 false)
  cases := cases ++
    (← checkPredicate "maxStackDepth 3"
      a.fuseInitExt a.fusePassthroughFlags2 3 false)
  cases := cases ++
    (← checkPredicate "maxStackDepth 2"
      a.fuseInitExt a.fusePassthroughFlags2 2 true)
  cases := cases ++
    (← checkPredicate "writeback cache flag present"
      (a.fuseInitExt ||| a.fuseWritebackCache) a.fusePassthroughFlags2 1 false)
  Backing.Adapter.setNegotiated ad10 true
  let negTrue ← Backing.Adapter.isNegotiated ad10
  let snapTrue ← Backing.Adapter.snapshot ad10
  Backing.Adapter.setNegotiated ad10 false
  let negFalse ← Backing.Adapter.isNegotiated ad10
  let snapFalse ← Backing.Adapter.snapshot ad10
  let obs10 ← fp10.snapshot
  cases := cases ++
    [ checkEq "PASS2.10 setNegotiated true reports isNegotiated true" true negTrue
    , checkEq "PASS2.10 setNegotiated true reports snapshot.negotiated true"
        true snapTrue.negotiated
    , checkEq "PASS2.10 setNegotiated false reports isNegotiated false" false negFalse
    , checkEq "PASS2.10 setNegotiated false reports snapshot.negotiated false"
        false snapFalse.negotiated
    , checkEq "PASS2.10 negotiation checks make no platform calls"
        (0 : Nat) (obs10.openCalls + obs10.closeCalls + obs10.ioctlCalls) ]

  -- 11. closeAll partial failure, one close per entry, idempotence.
  let (p11, fp11) ← mkFakePlatform a
    (openScript := [.ok 41, .ok 43])
    (closeScript := [.ok (), .ok ()])
    (openIoctlScript := [.ok 7, .ok 9])
    (closeIoctlScript := [.ok 0, .error 13])
  let (ad11, err11) ← newCapturingAdapter p11 (negotiated := true)
  let reg11a ← Backing.Adapter.register ad11 60 2 5
  let reg11b ← Backing.Adapter.register ad11 61 2 5
  let reg11c ← Backing.Adapter.register ad11 62 3 6
  let close11a ← Backing.Adapter.closeAll ad11
  let obs11a ← fp11.snapshot
  let s11a ← Backing.Adapter.snapshot ad11
  let er11 ← captureErrorList err11
  let close11b ← Backing.Adapter.closeAll ad11
  let obs11b ← fp11.snapshot
  let s11b ← Backing.Adapter.snapshot ad11
  cases := cases ++
    [ checkEq "PASS2.11 first register returns kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) reg11a
    , checkEq "PASS2.11 second handle reuses kernel id 7"
        (Except.ok (7 : UInt32) : Except Backing.Error UInt32) reg11b
    , checkEq "PASS2.11 third register returns kernel id 9"
        (Except.ok (9 : UInt32) : Except Backing.Error UInt32) reg11c
    , checkEq "PASS2.11 closeAll partial failure returns closeAllFailed"
        (Except.error (Backing.Error.closeAllFailed
          [{ kernelBackingId := 9, errno := 13 }]) : Except Backing.Error Unit) close11a
    , checkEq "PASS2.11 closeAll issued two close ioctls, one per live entry"
        (2 : Nat) obs11a.closeIoctls.length
    , checkEq "PASS2.11 closeAll close ids are ordered [7, 9]"
        [7, 9] (obs11a.closeIoctls.map fun o => o.value) ] ++
    checkCloseObsAt "PASS2.11 first close" a obs11a 0 7 ++
    checkCloseObsAt "PASS2.11 second close" a obs11a 1 9 ++
    [ checkEq "PASS2.11 snapshot entries empty" ([] : List Backing.Entry) s11a.entries
    , checkEq "PASS2.11 snapshot handles empty" ([] : List Backing.HandleBinding) s11a.handles
    , checkEq "PASS2.11 snapshot activeEntries = 0" (0 : Nat) s11a.activeEntries
    , checkEq "PASS2.11 snapshot activeHandles = 0" (0 : Nat) s11a.activeHandles
    , checkEq "PASS2.11 snapshot kernelCloses = 1" (1 : Nat) s11a.kernelCloses
    , checkEq "PASS2.11 snapshot closeFailures = 1" (1 : Nat) s11a.closeFailures
    , checkEq "PASS2.11 onError captured closeAllFailed"
        [Backing.Error.closeAllFailed [{ kernelBackingId := 9, errno := 13 }]] er11
    , checkEq "PASS2.11 second closeAll returns ok"
        (Except.ok () : Except Backing.Error Unit) close11b
    , checkEq "PASS2.11 second closeAll issues no additional ioctl"
        (2 : Nat) obs11b.closeIoctls.length
    , checkEq "PASS2.11 second closeAll leaves kernelCloses = 1"
        (1 : Nat) s11b.kernelCloses
    , checkEq "PASS2.11 second closeAll leaves closeFailures = 1"
        (1 : Nat) s11b.closeFailures ]
  let (p11b, fp11b) ← mkFakePlatform a
    (openScript := [.ok 51])
    (closeScript := [.ok ()])
    (openIoctlScript := [.ok 21])
    (closeIoctlScript := [.ok 0])
  let (ad11b, err11b) ← newCapturingAdapter p11b (negotiated := true)
  let reg11d ← Backing.Adapter.register ad11b 1 2 5
  let close11c ← Backing.Adapter.closeAll ad11b
  let obs11c ← fp11b.snapshot
  let s11c ← Backing.Adapter.snapshot ad11b
  let close11d ← Backing.Adapter.closeAll ad11b
  let obs11d ← fp11b.snapshot
  let er11b ← captureErrorList err11b
  cases := cases ++
    [ checkEq "PASS2.11 single-entry register returns kernel id 21"
        (Except.ok (21 : UInt32) : Except Backing.Error UInt32) reg11d
    , checkEq "PASS2.11 single-entry closeAll returns ok"
        (Except.ok () : Except Backing.Error Unit) close11c
    , checkEq "PASS2.11 single-entry closeAll issues exactly one close ioctl"
        (1 : Nat) obs11c.closeIoctls.length ] ++
    checkCloseObsAt "PASS2.11 single close" a obs11c 0 21 ++
    [ checkEq "PASS2.11 single-entry closeAll clears entries"
        ([] : List Backing.Entry) s11c.entries
    , checkEq "PASS2.11 single-entry closeAll clears handles"
        ([] : List Backing.HandleBinding) s11c.handles
    , checkEq "PASS2.11 single-entry closeAll increments kernelCloses"
        (1 : Nat) s11c.kernelCloses
    , checkEq "PASS2.11 single-entry closeAll leaves closeFailures 0"
        (0 : Nat) s11c.closeFailures
    , checkEq "PASS2.11 second single-entry closeAll returns ok"
        (Except.ok () : Except Backing.Error Unit) close11d
    , checkEq "PASS2.11 second single-entry closeAll issues no further ioctl"
        (1 : Nat) obs11d.closeIoctls.length
    , checkEq "PASS2.11 single-entry closeAll reports no errors"
        ([] : List Backing.Error) er11b ]

  -- 12. Error.toErrno and Error.describe mapping.
  cases := cases ++
    checkErrorMapping "notNegotiated" .notNegotiated 1 []
  cases := cases ++
    checkErrorMapping "duplicateHandle 7" (.duplicateHandle 7) 22 ["7"]
  cases := cases ++
    checkErrorMapping "nodeConflict 2 5 6" (.nodeConflict 2 5 6) 16 ["2", "5", "6"]
  cases := cases ++
    checkErrorMapping "openBackingFailed 5 2" (.openBackingFailed 5 2) 2 ["5", "2"]
  cases := cases ++
    checkErrorMapping "registerFailed 5 13 (some 5)"
      (.registerFailed 5 13 (some 5)) 13 ["5", "13"]
  cases := cases ++
    checkErrorMapping "closeBackingFailed 5 5 8 none"
      (.closeBackingFailed 5 5 8 none) 5 ["logical id 5", "errno 5"]
  cases := cases ++
    checkErrorMapping "closeFailed 12 13" (.closeFailed 12 13) 13 ["12", "13"]
  cases := cases ++
    checkErrorMapping "closeAllFailed [9/13]"
      (.closeAllFailed [{ kernelBackingId := 9, errno := 13 }]) 13 ["9", "13"]
  cases := cases ++
    checkErrorMapping "closeAllFailed []" (.closeAllFailed []) 5 []
  pure { name, cases }

-- PASS4: mixed handler replies over Fuse.Mem --------------------------------------------------

private def sp4Entry (path : List String) (kind : Fuse.Projection.NodeKind)
    (mode : UInt32) (size : UInt64) (policy : Fuse.Projection.OpenPolicy) :
    Fuse.Provider.Entry :=
  { path := path
    kind := kind
    attr :=
      { ino := 0
        size := size
        mode := mode
        nlink := 1
        uid := 0
        gid := 0
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := policy }

private def sp4BaseState : Fuse.Mem.State :=
  let s := Fuse.Mem.empty
  let s := Fuse.Mem.putBaseEntry s (sp4Entry ["backing"] (.backing 5) 0x124 0 .allow)
  let s := Fuse.Mem.putBaseEntry s
    (sp4Entry ["backing-zero"] (.backing 0) 0x124 0 .allow)
  let s := Fuse.Mem.putBaseEntry s
    (sp4Entry ["backing-neg"] (.backing (-7)) 0x124 0 .allow)
  let s := Fuse.Mem.putBaseEntry s
    (sp4Entry ["virtual"]
      (.virtual { version := 1, data := "hello-virtual".toUTF8 }) 0x124 13 .allow)
  let s := Fuse.Mem.putBaseEntry s
    (sp4Entry ["denied"] (.backing 9) 0x124 0 (.deny .acces))
  s

private structure Sp4Rig where
  platform : FakePlatform
  adapter : Backing.Adapter
  errors : Std.Mutex (List Backing.Error)
  state : Std.Mutex Fuse.Mem.State
  handler : Pump.Handler
  stats : Passthrough.StatsCell

private def sp4Rig (abi : Shim.Abi) (initial : Fuse.Mem.State)
    (openScript : List (Except Int32 UInt32) := [])
    (closeScript : List (Except Int32 Unit) := [])
    (openIoctlScript : List (Except Int32 Int32) := [])
    (closeIoctlScript : List (Except Int32 Int32) := [])
    (negotiate : Bool := true)
    (blocking : Option Pump.BlockingRunner := none)
    (gates : Option PlatformGates := none)
    (throwOpenBacking : Option String := none) : IO Sp4Rig := do
  let (platform, fp) ← mkFakePlatform abi
    (openScript := openScript)
    (closeScript := closeScript)
    (openIoctlScript := openIoctlScript)
    (closeIoctlScript := closeIoctlScript)
    (gates := gates)
    (throwOpenBacking := throwOpenBacking)
  let (adapter, errors) ← newCapturingAdapter platform (negotiated := false)
  if negotiate then
    Backing.Adapter.setProtocol adapter abi.fuseInitExt abi.fusePassthroughFlags2 1
  let state ← Std.Mutex.new initial
  let (handler, stats) ← Passthrough.handlerWithStats state adapter abi blocking
  pure
    { platform := fp
      adapter := adapter
      errors := errors
      state := state
      handler := handler
      stats := stats }

private def parseLookupReply : Except Fuse.Errno Fuse.Reply → Except String UInt64
  | .ok (.entry out) => .ok out.nodeid
  | .ok other => .error s!"expected entry reply, observed {repr other}"
  | .error err => .error s!"lookup failed: {repr err}"

private def parseOpenReply : Except Fuse.Errno Fuse.Reply → Except String Fuse.OpenOut
  | .ok (.open out) => .ok out
  | .ok other => .error s!"expected open reply, observed {repr other}"
  | .error err => .error s!"open failed: {repr err}"

private def parseAttrReply : Except Fuse.Errno Fuse.Reply → Except String Fuse.AttrOut
  | .ok (.attr out) => .ok out
  | .ok other => .error s!"expected attr reply, observed {repr other}"
  | .error err => .error s!"getattr failed: {repr err}"

private def parseDataReply : Except Fuse.Errno Fuse.Reply → Except String ByteArray
  | .ok (.data bytes) => .ok bytes
  | .ok other => .error s!"expected data reply, observed {repr other}"
  | .error err => .error s!"read failed: {repr err}"

private def parseStatfsReply : Except Fuse.Errno Fuse.Reply → Except String Fuse.StatfsOut
  | .ok (.statfs out) => .ok out
  | .ok other => .error s!"expected statfs reply, observed {repr other}"
  | .error err => .error s!"statfs failed: {repr err}"

private def parseEmptyReply : Except Fuse.Errno Fuse.Reply → Except String Unit
  | .ok .empty => .ok ()
  | .ok other => .error s!"expected empty reply, observed {repr other}"
  | .error err => .error s!"request failed: {repr err}"

private def sp4Take {α : Type} [Inhabited α] (label : String) (cases : List CheckCase)
    (result : Except String α) : List CheckCase × α :=
  match result with
  | .ok value => (cases, value)
  | .error detail => (cases ++ [failCase label detail], default)

private def sp4Lookup (rig : Sp4Rig) (ctx : Pump.InterruptContext) (unique root : UInt64)
    (name : String) : LeanIn.Task.Async (Except String UInt64) := do
  let result ← rig.handler.handle
    (mkRequest unique root (.lookup name.toUTF8)) ctx
  pure (parseLookupReply result)

private def sp4OpenAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId : UInt64) : LeanIn.Task.Async (Except String Fuse.OpenOut) := do
  let result ← rig.handler.handle
    (mkRequest unique nodeId (.open { flags := 0, openFlags := 0 })) ctx
  pure (parseOpenReply result)

private def sp4GetattrAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId : UInt64) : LeanIn.Task.Async (Except String Fuse.AttrOut) := do
  let result ← rig.handler.handle
    (mkRequest unique nodeId (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })) ctx
  pure (parseAttrReply result)

private def sp4AccessAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId : UInt64) (mask : UInt32) : LeanIn.Task.Async (Except String Unit) := do
  let result ← rig.handler.handle
    (mkRequest unique nodeId (.access { mask := mask, padding := 0 })) ctx
  pure (parseEmptyReply result)

private def sp4StatfsAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique : UInt64) : LeanIn.Task.Async (Except String Fuse.StatfsOut) := do
  let result ← rig.handler.handle (mkRequest unique 1 .statfs) ctx
  pure (parseStatfsReply result)

private def sp4ReadAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId fh offset : UInt64) (size : UInt32) :
    LeanIn.Task.Async (Except String ByteArray) := do
  let result ← rig.handler.handle
    (mkRequest unique nodeId
      (.read { fh := fh, offset := offset, size := size, readFlags := 0,
               lockOwner := 0, flags := 0, padding := 0 })) ctx
  pure (parseDataReply result)

private def sp4ReleaseAt (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId fh : UInt64) : LeanIn.Task.Async (Except String Unit) := do
  let result ← rig.handler.handle
    (mkRequest unique nodeId
      (.release { fh := fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  pure (parseEmptyReply result)

private def sp4MemHandles (state : Std.Mutex Fuse.Mem.State) :
    IO (List Fuse.Projection.Handle) :=
  state.atomically do
    let st ← get
    pure st.handles.handles

private def sp4MemHandleInfo (state : Std.Mutex Fuse.Mem.State) : IO (UInt64 × Nat) :=
  state.atomically do
    let st ← get
    pure (st.handles.nextFh, st.handles.handles.length)

private def pass4Scenario1 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21]))
  let negotiated ← LeanIn.Task.Async.ofIO (Backing.Adapter.isNegotiated rig.adapter)
  let mut cases : List CheckCase :=
    [ checkEq "PASS4.1 setProtocol negotiates adapter" true negotiated ]
  let lookupRes ← sp4Lookup rig ctx 0x2011 1 "backing"
  let (cs1, nBacking) := sp4Take "PASS4.1 lookup backing" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2012 nBacking
  let (cs2, out) := sp4Take "PASS4.1 open backing" cases openRes
  cases := cs2
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS4.1 openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough out.openFlags
    , checkEq "PASS4.1 backingId equals kernel id 21"
        (Int32.ofUInt32 21) out.backingId
    , checkCond "PASS4.1 backingId is not the model logical id 5"
        (out.backingId != (5 : Int32)) s!"backingId {out.backingId}"
    , checkEq "PASS4.1 adapter entry binds lookup node id, logical id, kernel id, refs"
        ([{ nodeId := nBacking, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snap.entries
    , checkEq "PASS4.1 adapter handle binds open fh to node id and kernel id"
        ([{ fh := out.fh, nodeId := nBacking, logicalId := 5, kernelBackingId := 21 }] :
          List Backing.HandleBinding) snap.handles
    , checkEq "PASS4.1 openBacking key is 5" [5] obs.openKeys
    , checkEq "PASS4.1 openBacking called once" (1 : Nat) obs.openCalls
    , checkEq "PASS4.1 closeBacking closes fd 101" [101] obs.closedFds
    , checkEq "PASS4.1 closeBacking called once" (1 : Nat) obs.closeCalls
    , checkEq "PASS4.1 backing-open ioctl count 1" (1 : Nat) obs.openIoctls.length
    , checkEq "PASS4.1 stats opensBacking = 1" (1 : Nat) stats.opensBacking ] ++
    checkOpenObsAt "PASS4.1" abi obs 0 101
  pure cases

private def pass4Scenario2 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2021 1 "backing"
  let (cs1, nBacking) := sp4Take "PASS4.2 lookup backing" cases lookupRes
  cases := cs1
  let open1Res ← sp4OpenAt rig ctx 0x2022 nBacking
  let (cs2, out1) := sp4Take "PASS4.2 open backing first handle" cases open1Res
  cases := cs2
  let obs1 ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let open2Res ← sp4OpenAt rig ctx 0x2023 nBacking
  let (cs3, out2) := sp4Take "PASS4.2 open backing second handle" cases open2Res
  cases := cs3
  let obs2 ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  cases := cases ++
    [ checkEq "PASS4.2 second openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough out2.openFlags
    , checkEq "PASS4.2 second backingId equals kernel id 21"
        (Int32.ofUInt32 21) out2.backingId
    , checkCond "PASS4.2 second open allocates fresh fh"
        (out2.fh != out1.fh) s!"first {out1.fh}, second {out2.fh}"
    , checkEq "PASS4.2 no additional openBacking call"
        obs1.openCalls obs2.openCalls
    , checkEq "PASS4.2 no additional backing-open ioctl"
        obs1.openIoctls.length obs2.openIoctls.length
    , checkEq "PASS4.2 no additional closeBacking call"
        obs1.closeCalls obs2.closeCalls
    , checkEq "PASS4.2 snapshot entry refs = 2"
        ([{ nodeId := nBacking, logicalId := 5, kernelBackingId := 21, refs := 2 }] :
          List Backing.Entry) snap.entries
    , checkEq "PASS4.2 snapshot reuses = 1" (1 : Nat) snap.reuses
    , checkEq "PASS4.2 snapshot both handles bind node id and kernel id"
        ([{ fh := out1.fh, nodeId := nBacking, logicalId := 5, kernelBackingId := 21 },
          { fh := out2.fh, nodeId := nBacking, logicalId := 5, kernelBackingId := 21 }] :
            List Backing.HandleBinding) snap.handles ]
  pure cases

private def pass4Scenario3 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 102])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 22]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2031 1 "backing-zero"
  let (cs1, nB0) := sp4Take "PASS4.3 lookup backing-zero" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2032 nB0
  let (cs2, out) := sp4Take "PASS4.3 open backing-zero" cases openRes
  cases := cs2
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS4.3 openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough out.openFlags
    , checkEq "PASS4.3 backingId equals kernel id 22 not zero"
        (Int32.ofUInt32 22) out.backingId
    , checkEq "PASS4.3 openBacking received key 0" [0] obs.openKeys
    , checkEq "PASS4.3 adapter entry records logical id 0 and kernel id 22"
        ([{ nodeId := nB0, logicalId := 0, kernelBackingId := 22, refs := 1 }] :
          List Backing.Entry) snap.entries
    , checkEq "PASS4.3 adapter handle binds open fh"
        ([{ fh := out.fh, nodeId := nB0, logicalId := 0, kernelBackingId := 22 }] :
          List Backing.HandleBinding) snap.handles ] ++
    checkOpenObsAt "PASS4.3" abi obs 0 102
  pure cases

private def pass4Scenario4 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 103])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 23]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2041 1 "backing-neg"
  let (cs1, nBn) := sp4Take "PASS4.4 lookup backing-neg" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2042 nBn
  let (cs2, out) := sp4Take "PASS4.4 open backing-neg" cases openRes
  cases := cs2
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS4.4 openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough out.openFlags
    , checkEq "PASS4.4 backingId equals kernel id 23"
        (Int32.ofUInt32 23) out.backingId
    , checkEq "PASS4.4 adapter entry records logical id -7 and kernel id 23"
        ([{ nodeId := nBn, logicalId := -7, kernelBackingId := 23, refs := 1 }] :
          List Backing.Entry) snap.entries
    , checkEq "PASS4.4 openBacking received logicalIdKey (-7)"
        [4294967289] obs.openKeys
    , checkEq "PASS4.4 openBacking key equals logicalIdKey (-7)"
        [Backing.logicalIdKey (-7)] obs.openKeys ] ++
    checkOpenObsAt "PASS4.4" abi obs 0 103
  pure cases

private def pass4Scenario5 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO (sp4Rig abi sp4BaseState)
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2051 1 "virtual"
  let (cs1, nV) := sp4Take "PASS4.5 lookup virtual" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2052 nV
  let (cs2, out) := sp4Take "PASS4.5 open virtual" cases openRes
  cases := cs2
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let handles ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  cases := cases ++
    [ checkEq "PASS4.5 virtual openFlags equals 0" (0 : UInt32) out.openFlags
    , checkEq "PASS4.5 virtual backingId equals 0" (0 : Int32) out.backingId
    , checkCond "PASS4.5 virtual open allocates a handle"
        (handles.any fun h => h.fh == out.fh) s!"fh {out.fh} not in handle table"
    , checkEq "PASS4.5 virtual open makes no platform calls"
        (0 : Nat) (obs.openCalls + obs.closeCalls + obs.ioctlCalls)
    , checkEq "PASS4.5 adapter entries empty" ([] : List Backing.Entry) snap.entries
    , checkEq "PASS4.5 adapter handles empty" ([] : List Backing.HandleBinding) snap.handles
    , checkCond "PASS4.5 adapter has no handle for virtual node/fh"
        (!snap.handles.any fun h => h.fh == out.fh || h.nodeId == nV)
        s!"adapter handles {repr snap.handles}"
    , checkEq "PASS4.5 stats opensVirtual = 1" (1 : Nat) stats.opensVirtual ]
  pure cases

private def pass4Scenario6 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21]))
  let mut cases : List CheckCase := []
  let lookupBRes ← sp4Lookup rig ctx 0x2061 1 "backing"
  let (cs1, nBacking) := sp4Take "PASS4.6 lookup backing" cases lookupBRes
  cases := cs1
  let openBRes ← sp4OpenAt rig ctx 0x2062 nBacking
  let (cs2, _outB) := sp4Take "PASS4.6 open backing precondition" cases openBRes
  cases := cs2
  let lookupVRes ← sp4Lookup rig ctx 0x2063 1 "virtual"
  let (cs3, nV) := sp4Take "PASS4.6 lookup virtual" cases lookupVRes
  cases := cs3
  let openVRes ← sp4OpenAt rig ctx 0x2064 nV
  let (cs4, _outV) := sp4Take "PASS4.6 open virtual precondition" cases openVRes
  cases := cs4
  let obsBefore ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let snapBefore ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let handlesBefore ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let statsBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let getVRes ← sp4GetattrAt rig ctx 0x2065 nV
  let (cs5, attrV) := sp4Take "PASS4.6 getattr virtual" cases getVRes
  cases := cs5
  let getBRes ← sp4GetattrAt rig ctx 0x2066 nBacking
  let (cs6, attrB) := sp4Take "PASS4.6 getattr backing" cases getBRes
  cases := cs6
  let accessRes ← sp4AccessAt rig ctx 0x2067 nV 4
  let (cs7, _) := sp4Take "PASS4.6 access virtual" cases accessRes
  cases := cs7
  let statfsRes ← sp4StatfsAt rig ctx 0x2068
  let (cs8, statfsOut) := sp4Take "PASS4.6 statfs" cases statfsRes
  cases := cs8
  rig.handler.forget 1 1
  let obsAfter ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let snapAfter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let handlesAfter ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let statsAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS4.6 getattr virtual attr.ino equals node id" nV attrV.attr.ino
    , checkEq "PASS4.6 getattr virtual preserves entry mode bits"
        (0x124 : UInt32) (attrV.attr.mode &&& 0xFFF)
    , checkEq "PASS4.6 getattr backing attr.ino equals node id" nBacking attrB.attr.ino
    , checkEq "PASS4.6 getattr backing preserves entry mode bits"
        (0x124 : UInt32) (attrB.attr.mode &&& 0xFFF)
    , checkEq "PASS4.6 statfs bsize equals 4096" (4096 : UInt32) statfsOut.st.bsize
    , checkEq "PASS4.6 statfs namelen equals 255" (255 : UInt32) statfsOut.st.namelen
    , checkEq "PASS4.6 metadata requests make no new open/close/ioctl calls"
        (obsBefore.openCalls, obsBefore.closeCalls, obsBefore.ioctlCalls)
        (obsAfter.openCalls, obsAfter.closeCalls, obsAfter.ioctlCalls)
    , checkEq "PASS4.6 metadata requests leave adapter snapshot unchanged"
        snapBefore snapAfter
    , checkEq "PASS4.6 metadata requests leave open handles unchanged"
        handlesBefore handlesAfter
    , checkEq "PASS4.6 metadata stats increment by five including forget"
        (statsBefore.metadataRequests + 5) statsAfter.metadataRequests ]
  pure cases

private def pass4Scenario7 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO (sp4Rig abi sp4BaseState)
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2071 1 "virtual"
  let (cs1, nV) := sp4Take "PASS4.7 lookup virtual" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2072 nV
  let (cs2, out) := sp4Take "PASS4.7 open virtual" cases openRes
  cases := cs2
  let snapBefore ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let read1Res ← sp4ReadAt rig ctx 0x2073 nV out.fh 0 64
  let (cs3, bytes1) := sp4Take "PASS4.7 read virtual from offset 0" cases read1Res
  cases := cs3
  let read2Res ← sp4ReadAt rig ctx 0x2074 nV out.fh 6 4
  let (cs4, bytes2) := sp4Take "PASS4.7 read virtual slice" cases read2Res
  cases := cs4
  let snapAfter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkByteEq "PASS4.7 virtual read returns exact content bytes"
        "hello-virtual".toUTF8 bytes1
    , checkByteEq "PASS4.7 virtual read slice offset 6 size 4 returns virt"
        "virt".toUTF8 bytes2
    , checkEq "PASS4.7 virtual reads leave adapter snapshot unchanged"
        snapBefore snapAfter
    , checkEq "PASS4.7 virtual reads make no platform calls"
        (0 : Nat) (obs.openCalls + obs.closeCalls + obs.ioctlCalls)
    , checkEq "PASS4.7 stats readsVirtual = 2" (2 : Nat) stats.readsVirtual ]
  pure cases

private def pass4Scenario8 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2081 1 "backing"
  let (cs1, nBacking) := sp4Take "PASS4.8 lookup backing" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x2082 nBacking
  let (cs2, out) := sp4Take "PASS4.8 open backing" cases openRes
  cases := cs2
  let snapBefore ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let handlesBefore ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let readResult ← rig.handler.handle
    (mkRequest 0x2083 nBacking
      (.read { fh := out.fh, offset := 0, size := 64, readFlags := 0,
               lockOwner := 0, flags := 0, padding := 0 })) ctx
  let snapAfter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let handlesAfter ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS4.8 backing read returns ENOSYS"
        (Except.error Fuse.Errno.nosys : Except Fuse.Errno Fuse.Reply) readResult
    , checkEq "PASS4.8 backing read leaves adapter snapshot unchanged"
        snapBefore snapAfter
    , checkEq "PASS4.8 backing read leaves handle mappings unchanged"
        handlesBefore handlesAfter
    , checkEq "PASS4.8 stats readsBacking = 1" (1 : Nat) stats.readsBacking
    , checkEq "PASS4.8 backing read makes no additional platform calls"
        (1 : Nat) obs.openCalls
    , checkEq "PASS4.8 backing read makes no close calls" (1 : Nat) obs.closeCalls ]
  pure cases

private def pass4Scenario9 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO (sp4Rig abi sp4BaseState)
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x2091 1 "denied"
  let (cs1, nD) := sp4Take "PASS4.9 lookup denied" cases lookupRes
  cases := cs1
  let handlesBefore ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let snapBefore ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let openResult ← rig.handler.handle
    (mkRequest 0x2092 nD (.open { flags := 0, openFlags := 0 })) ctx
  let handlesAfter ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let snapAfter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let errors ← LeanIn.Task.Async.ofIO (captureErrorList rig.errors)
  cases := cases ++
    [ checkEq "PASS4.9 denied open returns acces"
        (Except.error Fuse.Errno.acces : Except Fuse.Errno Fuse.Reply) openResult
    , checkEq "PASS4.9 denied open allocates no Mem handle"
        handlesBefore handlesAfter
    , checkEq "PASS4.9 denied open makes no platform calls"
        (0 : Nat) (obs.openCalls + obs.closeCalls + obs.ioctlCalls)
    , checkEq "PASS4.9 denied open leaves adapter snapshot unchanged"
        snapBefore snapAfter
    , checkEq "PASS4.9 denied open registerFailures = 0"
        (0 : Nat) snapAfter.registerFailures
    , checkEq "PASS4.9 stats deniedOpens = 1" (1 : Nat) stats.deniedOpens
    , checkEq "PASS4.9 denied open does not invoke onError"
        ([] : List Backing.Error) errors ]
  pure cases

private def pass4Scenario10 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp4Entry ["failing"] (.backing 7) 0x124 0 .allow)
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state (openScript := [.error 2]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x20A1 1 "failing"
  let (cs1, nF) := sp4Take "PASS4.10 lookup failing" cases lookupRes
  cases := cs1
  let (n0, h0) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let openResult ← rig.handler.handle
    (mkRequest 0x20A2 nF (.open { flags := 0, openFlags := 0 })) ctx
  let (n1, h1) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let errors ← LeanIn.Task.Async.ofIO (captureErrorList rig.errors)
  cases := cases ++
    [ checkEq "PASS4.10 failed backing open returns noent"
        (Except.error Fuse.Errno.noent : Except Fuse.Errno Fuse.Reply) openResult
    , checkEq "PASS4.10 Mem nextFh remains monotonic" (n0 + 1) n1
    , checkEq "PASS4.10 allocated Mem handle removed on rollback" h0 h1
    , checkEq "PASS4.10 openBacking called once with key 7" [7] obs.openKeys
    , checkEq "PASS4.10 no ioctl call on openBacking failure"
        (0 : Nat) obs.ioctlCalls
    , checkEq "PASS4.10 no closeBacking call on openBacking failure"
        (0 : Nat) obs.closeCalls
    , checkEq "PASS4.10 adapter entries empty" ([] : List Backing.Entry) snap.entries
    , checkEq "PASS4.10 adapter handles empty" ([] : List Backing.HandleBinding) snap.handles
    , checkEq "PASS4.10 adapter registerFailures = 1" (1 : Nat) snap.registerFailures
    , checkEq "PASS4.10 stats registerFailures = 1" (1 : Nat) stats.registerFailures
    , checkCond "PASS4.10 stats lastError names errno 2"
        (optionStringContains stats.lastError "errno 2")
        s!"lastError {repr stats.lastError}"
    , checkEq "PASS4.10 onError captured openBackingFailed 7 2"
        [Backing.Error.openBackingFailed 7 2] errors ]
  pure cases

private def pass4Scenario11 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp4Entry ["failing-ioctl"] (.backing 8) 0x124 0 .allow)
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 71])
      (closeScript := [.ok ()])
      (openIoctlScript := [.error 1]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x20B1 1 "failing-ioctl"
  let (cs1, nI) := sp4Take "PASS4.11 lookup failing-ioctl" cases lookupRes
  cases := cs1
  let (n0, h0) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let openResult ← rig.handler.handle
    (mkRequest 0x20B2 nI (.open { flags := 0, openFlags := 0 })) ctx
  let (n1, h1) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let errors ← LeanIn.Task.Async.ofIO (captureErrorList rig.errors)
  cases := cases ++
    [ checkEq "PASS4.11 ioctl failure returns perm"
        (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.Reply) openResult
    , checkEq "PASS4.11 Mem nextFh remains monotonic" (n0 + 1) n1
    , checkEq "PASS4.11 allocated Mem handle removed on rollback" h0 h1
    , checkEq "PASS4.11 closeBacking called once with fd 71" [71] obs.closedFds
    , checkEq "PASS4.11 backing-open ioctl count 1" (1 : Nat) obs.openIoctls.length
    , checkEq "PASS4.11 no backing-close ioctl" (0 : Nat) obs.closeIoctls.length
    , checkEq "PASS4.11 adapter entries empty" ([] : List Backing.Entry) snap.entries
    , checkEq "PASS4.11 adapter handles empty" ([] : List Backing.HandleBinding) snap.handles
    , checkEq "PASS4.11 adapter registerFailures = 1" (1 : Nat) snap.registerFailures
    , checkEq "PASS4.11 adapter kernelOpens = 0" (0 : Nat) snap.kernelOpens
    , checkEq "PASS4.11 stats registerFailures = 1" (1 : Nat) stats.registerFailures
    , checkCond "PASS4.11 stats lastError names errno 1"
        (optionStringContains stats.lastError "errno 1")
        s!"lastError {repr stats.lastError}"
    , checkEq "PASS4.11 onError captured registerFailed 8 1 none"
        [Backing.Error.registerFailed 8 1 none] errors ] ++
    checkOpenObsAt "PASS4.11" abi obs 0 71
  pure cases

private def pass4Scenario12 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp4Entry ["backing"] (.backing 5) 0x124 0 .allow)
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state (negotiate := false))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x20C1 1 "backing"
  let (cs1, nB) := sp4Take "PASS4.12 lookup backing" cases lookupRes
  cases := cs1
  let (n0, h0) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let openResult ← rig.handler.handle
    (mkRequest 0x20C2 nB (.open { flags := 0, openFlags := 0 })) ctx
  let (n1, h1) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let errors ← LeanIn.Task.Async.ofIO (captureErrorList rig.errors)
  cases := cases ++
    [ checkEq "PASS4.12 unnegotiated open returns perm"
        (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.Reply) openResult
    , checkEq "PASS4.12 Mem nextFh remains monotonic" (n0 + 1) n1
    , checkEq "PASS4.12 allocated Mem handle removed on rollback" h0 h1
    , checkEq "PASS4.12 unnegotiated refusal makes no platform calls"
        (0 : Nat) (obs.openCalls + obs.closeCalls + obs.ioctlCalls)
    , checkEq "PASS4.12 adapter entries empty" ([] : List Backing.Entry) snap.entries
    , checkEq "PASS4.12 adapter handles empty" ([] : List Backing.HandleBinding) snap.handles
    , checkEq "PASS4.12 adapter registerFailures = 1" (1 : Nat) snap.registerFailures
    , checkEq "PASS4.12 stats registerFailures = 1" (1 : Nat) stats.registerFailures
    , checkCond "PASS4.12 stats lastError names errno 1"
        (optionStringContains stats.lastError "errno 1")
        s!"lastError {repr stats.lastError}"
    , checkEq "PASS4.12 onError captured notNegotiated"
        [Backing.Error.notNegotiated] errors ]
  pure cases

private def pass4Scenario13 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp4Entry ["backing"] (.backing 5) 0x124 0 .allow)
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 81])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 31])
      (closeIoctlScript := [.error 5]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x20D1 1 "backing"
  let (cs1, nB) := sp4Take "PASS4.13 lookup backing" cases lookupRes
  cases := cs1
  let openRes ← sp4OpenAt rig ctx 0x20D2 nB
  let (cs2, out) := sp4Take "PASS4.13 open backing" cases openRes
  cases := cs2
  cases := cases ++
    [ checkEq "PASS4.13 open backingId equals kernel id 31"
        (Int32.ofUInt32 31) out.backingId ]
  let releaseRes ← rig.handler.handle
    (mkRequest 0x20D3 nB
      (.release { fh := out.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let handlesAfter ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let snapAfter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsAfter ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let statsAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let release2Res ← rig.handler.handle
    (mkRequest 0x20D4 nB
      (.release { fh := out.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let snap2 ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obs2 ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let stats2 ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS4.13 release close failure returns io"
        (Except.error Fuse.Errno.io : Except Fuse.Errno Fuse.Reply) releaseRes
    , checkCond "PASS4.13 Mem handle table no longer holds F"
        (!handlesAfter.any fun h => h.fh == out.fh) s!"fh {out.fh} still present"
    , checkEq "PASS4.13 adapter entries empty" ([] : List Backing.Entry) snapAfter.entries
    , checkEq "PASS4.13 adapter handles empty" ([] : List Backing.HandleBinding) snapAfter.handles
    , checkEq "PASS4.13 adapter closeFailures = 1" (1 : Nat) snapAfter.closeFailures
    , checkEq "PASS4.13 adapter kernelCloses = 0" (0 : Nat) snapAfter.kernelCloses
    , checkEq "PASS4.13 adapter releases = 1" (1 : Nat) snapAfter.releases
    , checkEq "PASS4.13 stats releases = 1" (1 : Nat) statsAfter.releases
    , checkEq "PASS4.13 stats releaseFailures = 1" (1 : Nat) statsAfter.releaseFailures
    , checkCond "PASS4.13 stats lastError names errno 5"
        (optionStringContains statsAfter.lastError "errno 5")
        s!"lastError {repr statsAfter.lastError}"
    , checkEq "PASS4.13 second release returns ok empty"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) release2Res
    , checkEq "PASS4.13 second release issues no further close ioctl"
        obsAfter.closeIoctls.length obs2.closeIoctls.length
    , checkEq "PASS4.13 second release leaves releaseFailures = 1"
        (1 : Nat) stats2.releaseFailures
    , checkEq "PASS4.13 second release leaves adapter releases = 1"
        (1 : Nat) snap2.releases ]
  pure cases

private def pass4Scenario14 (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi sp4BaseState
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21])
      (closeIoctlScript := [.ok 0]))
  let mut cases : List CheckCase := []
  let lookupBRes ← sp4Lookup rig ctx 0x2401 1 "backing"
  let (cs1, nBacking) := sp4Take "PASS4.14 lookup backing" cases lookupBRes
  cases := cs1
  let open1Res ← sp4OpenAt rig ctx 0x2402 nBacking
  let (cs2, out1) := sp4Take "PASS4.14 open backing first handle" cases open1Res
  cases := cs2
  cases := cases ++
    [ checkEq "PASS4.14 first backing open rewrites passthrough flags"
        abi.fopenPassthrough out1.openFlags
    , checkEq "PASS4.14 first backing open binds kernel id 21"
        (Int32.ofUInt32 21) out1.backingId ]
  let open2Res ← sp4OpenAt rig ctx 0x2403 nBacking
  let (cs3, out2) := sp4Take "PASS4.14 open backing second handle" cases open2Res
  cases := cs3
  cases := cases ++
    [ checkEq "PASS4.14 second backing open reuses kernel id 21"
        (Int32.ofUInt32 21) out2.backingId
    , checkCond "PASS4.14 second backing open allocates fresh fh"
        (out2.fh != out1.fh) s!"first {out1.fh}, second {out2.fh}" ]
  let rel1Res ← sp4ReleaseAt rig ctx 0x2404 nBacking out1.fh
  let (cs4, _) := sp4Take "PASS4.14 release first backing handle" cases rel1Res
  cases := cs4
  let snapRel1 ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsRel1 ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS4.14 first backing release leaves one reference" (1 : Nat)
        (match snapRel1.entries with | [entry] => entry.refs | _ => 0)
    , checkEq "PASS4.14 first backing release issues no close ioctl" (0 : Nat)
        obsRel1.closeIoctls.length ]
  let lookupVRes ← sp4Lookup rig ctx 0x2405 1 "virtual"
  let (cs5, nVirtual) := sp4Take "PASS4.14 lookup virtual" cases lookupVRes
  cases := cs5
  let openVRes ← sp4OpenAt rig ctx 0x2406 nVirtual
  let (cs6, outV) := sp4Take "PASS4.14 open virtual" cases openVRes
  cases := cs6
  cases := cases ++
    [ checkEq "PASS4.14 virtual openFlags equals 0" (0 : UInt32) outV.openFlags
    , checkEq "PASS4.14 virtual backingId equals 0" (0 : Int32) outV.backingId ]
  let readBRes ← rig.handler.handle
    (mkRequest 0x2407 nBacking
      (.read { fh := out2.fh, offset := 0, size := 64, readFlags := 0,
               lockOwner := 0, flags := 0, padding := 0 })) ctx
  cases := cases ++
    [ checkEq "PASS4.14 backing read returns nosys"
        (Except.error Fuse.Errno.nosys : Except Fuse.Errno Fuse.Reply) readBRes ]
  let readVRes ← sp4ReadAt rig ctx 0x2408 nVirtual outV.fh 0 64
  let (cs7, bytesV) := sp4Take "PASS4.14 read virtual" cases readVRes
  cases := cs7
  cases := cases ++
    [ checkByteEq "PASS4.14 virtual read returns exact content bytes"
        "hello-virtual".toUTF8 bytesV ]
  let getVRes ← sp4GetattrAt rig ctx 0x2409 nVirtual
  let (cs8, attrV) := sp4Take "PASS4.14 getattr virtual" cases getVRes
  cases := cs8
  cases := cases ++
    [ checkEq "PASS4.14 getattr virtual ino equals node id" nVirtual attrV.attr.ino ]
  let lookupDRes ← sp4Lookup rig ctx 0x240A 1 "denied"
  let (cs9, nDenied) := sp4Take "PASS4.14 lookup denied" cases lookupDRes
  cases := cs9
  let openDRes ← rig.handler.handle
    (mkRequest 0x240B nDenied (.open { flags := 0, openFlags := 0 })) ctx
  cases := cases ++
    [ checkEq "PASS4.14 denied open returns acces"
        (Except.error Fuse.Errno.acces : Except Fuse.Errno Fuse.Reply) openDRes ]
  rig.handler.forget 1 1
  let relBRes ← sp4ReleaseAt rig ctx 0x240C nBacking out2.fh
  let (cs10, _) := sp4Take "PASS4.14 release second backing handle" cases relBRes
  cases := cs10
  let relVRes ← sp4ReleaseAt rig ctx 0x240D nVirtual outV.fh
  let (cs11, _) := sp4Take "PASS4.14 release virtual handle" cases relVRes
  cases := cs11
  let stats1 ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let stats2 ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let snapFinal ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsFinal ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let expectedStats : Passthrough.Stats :=
    { opensBacking := 2
      opensVirtual := 1
      readsBacking := 1
      readsVirtual := 1
      metadataRequests := 5
      releases := 3
      deniedOpens := 1
      registerFailures := 0
      releaseFailures := 0
      lastError := none }
  cases := cases ++
    [ checkEq "PASS4.14 final stats snapshot exact" expectedStats stats1
    , checkEq "PASS4.14 repeated stats snapshot stable" stats1 stats2
    , checkEq "PASS4.14 final adapter entries empty" ([] : List Backing.Entry) snapFinal.entries
    , checkEq "PASS4.14 final adapter handles empty"
        ([] : List Backing.HandleBinding) snapFinal.handles
    , checkEq "PASS4.14 final adapter kernelCloses = 1" (1 : Nat) snapFinal.kernelCloses
    , checkEq "PASS4.14 final adapter reuses = 1" (1 : Nat) snapFinal.reuses
    , checkEq "PASS4.14 final adapter registerFailures = 0"
        (0 : Nat) snapFinal.registerFailures
    , checkEq "PASS4.14 final adapter closeFailures = 0"
        (0 : Nat) snapFinal.closeFailures
    , checkEq "PASS4.14 openBacking called once" (1 : Nat) obsFinal.openCalls
    , checkEq "PASS4.14 openBacking key 5" [5] obsFinal.openKeys
    , checkEq "PASS4.14 closeBacking closes descriptor 101" [101] obsFinal.closedFds
    , checkEq "PASS4.14 backing-close ioctl count 1" (1 : Nat)
        obsFinal.closeIoctls.length ] ++
    checkCloseObsAt "PASS4.14" abi obsFinal 0 21
  pure cases

private def pass4HandlerEquivalence (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async (List CheckCase) := do
  let (platform, fp) ← LeanIn.Task.Async.ofIO
    (mkFakePlatform abi
      (openScript := [.ok 104])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 24]))
  let (adapter, _errors) ← LeanIn.Task.Async.ofIO
    (newCapturingAdapter platform (negotiated := false))
  LeanIn.Task.Async.ofIO (Backing.Adapter.setProtocol adapter
    abi.fuseInitExt abi.fusePassthroughFlags2 1)
  let state ← LeanIn.Task.Async.ofIO (Std.Mutex.new sp4BaseState)
  let handler ← LeanIn.Task.Async.ofIO (Passthrough.handler state adapter)
  let mut cases : List CheckCase := []
  let lookupBRaw ← handler.handle (mkRequest 0x2101 1 (.lookup "backing".toUTF8)) ctx
  let (cs1, nBacking) := sp4Take "PASS4 handler lookup backing" cases
    (parseLookupReply lookupBRaw)
  cases := cs1
  let openBRaw ← handler.handle (mkRequest 0x2102 nBacking
    (.open { flags := 0, openFlags := 0 })) ctx
  let (cs2, outB) := sp4Take "PASS4 handler open backing" cases
    (parseOpenReply openBRaw)
  cases := cs2
  let lookupVRaw ← handler.handle (mkRequest 0x2103 1 (.lookup "virtual".toUTF8)) ctx
  let (cs3, nVirtual) := sp4Take "PASS4 handler lookup virtual" cases
    (parseLookupReply lookupVRaw)
  cases := cs3
  let openVRaw ← handler.handle (mkRequest 0x2104 nVirtual
    (.open { flags := 0, openFlags := 0 })) ctx
  let (cs4, outV) := sp4Take "PASS4 handler open virtual" cases
    (parseOpenReply openVRaw)
  cases := cs4
  let snap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot adapter)
  let obs ← LeanIn.Task.Async.ofIO (fp.snapshot)
  cases := cases ++
    [ checkEq "PASS4 handler backing openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough outB.openFlags
    , checkEq "PASS4 handler backing open binds kernel id 24"
        (Int32.ofUInt32 24) outB.backingId
    , checkEq "PASS4 handler virtual openFlags equals 0" (0 : UInt32) outV.openFlags
    , checkEq "PASS4 handler virtual backingId equals 0" (0 : Int32) outV.backingId
    , checkEq "PASS4 handler registers only the backing node"
        ([{ nodeId := nBacking, logicalId := 5, kernelBackingId := 24, refs := 1 }] :
          List Backing.Entry) snap.entries
    , checkEq "PASS4 handler backing open key 5" [5] obs.openKeys ]
  pure cases

private def pass4ErrnoCases : List CheckCase :=
  [ checkEq "PASS4.15 errnoToFuse 1 maps to perm" Fuse.Errno.perm
      (Passthrough.errnoToFuse 1)
  , checkEq "PASS4.15 errnoToFuse 2 maps to noent" Fuse.Errno.noent
      (Passthrough.errnoToFuse 2)
  , checkEq "PASS4.15 errnoToFuse 21 maps to isdir" Fuse.Errno.isdir
      (Passthrough.errnoToFuse 21)
  , checkEq "PASS4.15 errnoToFuse 22 maps to inval" Fuse.Errno.inval
      (Passthrough.errnoToFuse 22)
  , checkEq "PASS4.15 errnoToFuse 95 maps to notsupp" Fuse.Errno.notsupp
      (Passthrough.errnoToFuse 95)
  , checkEq "PASS4.15 errnoToFuse 5 maps to io" Fuse.Errno.io
      (Passthrough.errnoToFuse 5)
  , checkEq "PASS4.15 errnoToFuse 13 maps to io" Fuse.Errno.io
      (Passthrough.errnoToFuse 13)
  , checkEq "PASS4.15 errnoToFuse 16 maps to io" Fuse.Errno.io
      (Passthrough.errnoToFuse 16)
  , checkEq "PASS4.15 errnoToFuse 28 maps to io" Fuse.Errno.io
      (Passthrough.errnoToFuse 28) ]

private def captureInterruptContext : LeanIn.Task.Async (Option Pump.InterruptContext) := do
  let ctxCell ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option Pump.InterruptContext))
  let captureHandler : Pump.Handler :=
    { handle := fun _ ctx => do
        LeanIn.Task.Async.ofIO do
          ctxCell.atomically do
            let current ← get
            if current.isNone then
              set (some ctx)
        pure (.ok .empty) }
  let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 7))
  let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new (some 9))
  let pump ← LeanIn.Task.Async.ofIO
    (Pump.new {} fuseS.source stopS.source captureHandler)
  let initFrame := initRequestFrame 0x901 0 0
  let lookupFrame := Fuse.encodeRequest
    (mkRequest 0x902 1 (.lookup "x".toUTF8))
  let reads : List (Except SourceFailure (Option ByteArray)) :=
    [.ok (some initFrame), .ok (some lookupFrame), .ok none]
  let _ ← runPumpWithReads pump fuseS reads
  LeanIn.Task.Async.ofIO (ctxCell.atomically do pure (← get))

private def pass4Group : LeanIn.Task.Async CheckGroup := do
  let name := "PASS4 mixed handler replies over Fuse.Mem"
  let a ← LeanIn.Task.Async.ofIO Shim.abi
  let ctx? ← captureInterruptContext
  match ctx? with
  | none =>
    pure
      { name := name
        cases :=
          [ failCase "PASS4 obtain handler context"
              "no request reached the capturing handler" ] }
  | some ctx =>
    let mut cases : List CheckCase := []
    cases := cases ++ (← pass4Scenario1 ctx a)
    cases := cases ++ (← pass4Scenario2 ctx a)
    cases := cases ++ (← pass4Scenario3 ctx a)
    cases := cases ++ (← pass4Scenario4 ctx a)
    cases := cases ++ (← pass4Scenario5 ctx a)
    cases := cases ++ (← pass4Scenario6 ctx a)
    cases := cases ++ (← pass4Scenario7 ctx a)
    cases := cases ++ (← pass4Scenario8 ctx a)
    cases := cases ++ (← pass4Scenario9 ctx a)
    cases := cases ++ (← pass4HandlerEquivalence ctx a)
    cases := cases ++ (← pass4Scenario10 ctx a)
    cases := cases ++ (← pass4Scenario11 ctx a)
    cases := cases ++ (← pass4Scenario12 ctx a)
    cases := cases ++ (← pass4Scenario13 ctx a)
    cases := cases ++ (← pass4Scenario14 ctx a)
    cases := cases ++ pass4ErrnoCases
    pure { name := name, cases := cases }

-- PASS9/PASS10 helpers -----------------------------------------------------------------------

private def newJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def joinWaitIO (j : LeanIn.Task.Join Unit) : IO Unit := do
  let signal ← Std.Mutex.new (false : Bool)
  let cv ← Std.Condvar.new
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel
    (fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit))
  LeanIn.Task.Join.onReady j ctx (fun () _ => do
    signal.atomically do set true
    cv.notifyAll)
  let _ ← signal.atomicallyOnce cv
    (pred := do return (← get))
    (k := do return ())

private def sharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

private def getattrRequestFrame (unique nodeid fh : UInt64) : ByteArray :=
  Fuse.encodeRequest (mkRequest unique nodeid
    (.getattr { getattrFlags := 1, dummy := 2, fh := fh }))
-- PASS9: Passthrough.handlerWithStats/handler with optional BlockingRunner --------------------

private def nth? {α : Type} (xs : List α) (n : Nat) : Option α :=
  (xs.drop n).head?

private def passFrameUnique? (frame : ByteArray) : Option UInt64 :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header.unique
  | .error _ => none

private def frameUnique? (frame : ByteArray) : Option UInt64 := passFrameUnique? frame

private def passDescribeFrame (frame : ByteArray) : String :=
  match Fuse.decodeOutHeader frame with
  | .ok header =>
      s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | .error err => s!"decode-failed {repr err} size={frame.size}"

private def passUniquesOfFrames (frames : List ByteArray) : List UInt64 :=
  frames.foldl (fun acc frame =>
    match passFrameUnique? frame with
    | some u => acc ++ [u]
    | none => acc) []

private def passFramesFramingOk (frames : List ByteArray) : Bool :=
  frames.foldl (fun ok frame =>
    ok && match Fuse.decodeOutHeader frame with
      | .error _ => false
      | .ok header =>
          let payload := frame.extract Fuse.outHeaderSize frame.size
          header.len.toNat == frame.size &&
            header.len.toNat == Fuse.outHeaderSize + payload.size) true

private def passNotificationOf? (frame : ByteArray) : Option Fuse.Invalidation :=
  match Fuse.decodeNotification frame with
  | .ok invalidation => some invalidation
  | .error _ => none

private def describeAdapterResult : Except LeanInFuse.Adapter.Error Unit → String
  | .ok () => "ok ()"
  | .error e => s!"error {repr e}"

private def adapterSucceeded : Except LeanInFuse.Adapter.Error Unit → Bool
  | .ok () => true
  | .error _ => false

private def countFrameUnique (u : UInt64) (frames : List ByteArray) : Nat :=
  (passUniquesOfFrames frames).foldl (fun n x => if x == u then n + 1 else n) 0

private def notificationCount (inv : Fuse.Invalidation) (frames : List ByteArray) : Nat :=
  frames.foldl (fun n frame =>
    n + (match Fuse.decodeNotification frame with
      | .ok observed => if observed == inv then 1 else 0
      | .error _ => 0)) 0

-- PASS23: adapter notification ENOENT suppression continues later frames -----------------------

private def pass23Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PASS23 adapter notification ENOENT suppression continues later frames"
  let u0 : UInt64 := 0xC01
  let u1 : UInt64 := 0xC02
  let inv1 : Fuse.Invalidation := .inode 81 0 0
  let inv2 : Fuse.Invalidation := .entry 82 "late".toUTF8
  let eofGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let initWritten ← LeanIn.Task.Async.ofIO newJoinUnit
  let failedAttempt ← LeanIn.Task.Async.ofIO newJoinUnit
  let u1Written ← LeanIn.Task.Async.ofIO newJoinUnit
  let notif2Written ← LeanIn.Task.Async.ofIO newJoinUnit
  let enteredU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let handlerObserved ← LeanIn.Task.Async.ofIO
    (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Bool))
  let writerPush ← LeanIn.Task.Async.ofIO
    (Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit)))
  let attempts ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (ByteArray × Bool)))
  let notificationFailed ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initRequestFrame u0 0 0, getattrRequestFrame u1 10 1])
  let baseDevice := fake.toDevice
  let readCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let device : LeanInFuse.Device :=
    { readMessage := do
        let n ← readCount.atomically do
          let n ← get
          set (n + 1)
          pure n
        if n < 2 then
          baseDevice.readMessage
        else
          joinWaitIO eofGate
          pure none
      writeReady := ⟨fun k ctx => do
        writerPush.atomically do set (some ctx.resume)
        baseDevice.writeReady.step k ctx⟩
      writeReply := fun frame => do
        let isNotif := match Fuse.decodeNotification frame with
          | .ok _ => true
          | .error _ => false
        let failedNow ←
          if isNotif then
            notificationFailed.atomically do
              let already ← get
              if already then
                pure false
              else
                set true
                pure true
          else
            pure false
        if failedNow then
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, true)])
          let push ← writerPush.atomically do pure ((← get).getD sharedRoute)
          let _ ← LeanIn.Task.Join.resolveFirst failedAttempt push ()
          throw (IO.userError "IoSource.write: a write failed: ENOENT (-2)")
        else
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, false)])
          baseDevice.writeReply frame
          match passFrameUnique? frame with
          | some u =>
              if u == u0 then
                let _ ← LeanIn.Task.Join.resolveFirst initWritten sharedRoute ()
              else if u == u1 then
                let _ ← LeanIn.Task.Join.resolveFirst u1Written sharedRoute ()
              else if u == 0 then
                let _ ← LeanIn.Task.Join.resolveFirst notif2Written sharedRoute ()
              else
                pure ()
          | none =>
              pure ()
      close := baseDevice.close }
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve enteredU1 sharedRoute ()
          joinWaitIO releaseU1
          let interrupted ← ctx.interrupted
          let _ ← LeanIn.Task.Join.resolveFirst handlerObserved sharedRoute interrupted
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 4, maxQueuedReplies := 8 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin initWritten
  let _ ← awaitJoin enteredU1
  let summary1 ← LeanInFuse.Adapter.emitInvalidations adapter [inv1]
  let _ ← awaitJoin failedAttempt
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve releaseU1 sharedRoute ())
  let interrupted ← awaitJoin handlerObserved
  let summary2 ←
    if !interrupted then
      let _ ← awaitJoin u1Written
      let s2 ← LeanInFuse.Adapter.emitInvalidations adapter [inv2]
      let _ ← awaitJoin notif2Written
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve eofGate sharedRoute ())
      pure s2
    else
      let s2 ← LeanInFuse.Adapter.emitInvalidations adapter [inv2]
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve eofGate sharedRoute ())
      pure s2
  let result ← LeanIn.Task.Async.await adapterTask
  let attemptsList ← LeanIn.Task.Async.ofIO (attempts.atomically do pure (← get))
  let attemptFrames := attemptsList.map (fun p => p.1)
  let attemptFailed := attemptsList.map (fun p => p.2)
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let adapterSnap ← LeanIn.Task.Async.ofIO adapter.snapshot
  let replies := fakeSnap.replies
  let replyUniques := passUniquesOfFrames replies
  let initReply := nth? replies 0 |>.getD ByteArray.empty
  let u1Reply := nth? replies 1 |>.getD ByteArray.empty
  let notif2Reply := nth? replies 2 |>.getD ByteArray.empty
  pure
    { name := name
      cases :=
        [ checkCond "adapter returns ok after suppressed notification ENOENT and drain"
            (adapterSucceeded result) (describeAdapterResult result)
        , checkEq "wrapper attempted four writes in order" (4 : Nat) attemptFrames.length
        , checkEq "attempt order binds unique identities" [u0, 0, u1, 0]
            (passUniquesOfFrames attemptFrames)
        , checkEq "only the first notification attempt failed"
            [false, true, false, false] attemptFailed
        , checkEq "first notification attempted frame decodes to supplied invalidation"
            (some inv1) (passNotificationOf? (nth? attemptFrames 1 |>.getD ByteArray.empty))
        , checkEq "second notification attempted frame decodes to supplied invalidation"
            (some inv2) (passNotificationOf? (nth? attemptFrames 3 |>.getD ByteArray.empty))
        , checkEq "device accepted replies are INIT, U1 reply, notif2" [u0, u1, 0] replyUniques
        , checkEq "device captured exactly three accepted reply frames" (3 : Nat) replies.length
        , checkCond "INIT reply is a complete success frame bound to u0"
            (passFrameUnique? initReply == some u0 && passFramesFramingOk [initReply])
            (passDescribeFrame initReply)
        , checkCond "U1 reply is a complete success frame bound to u1"
            (passFrameUnique? u1Reply == some u1 && passFramesFramingOk [u1Reply])
            (passDescribeFrame u1Reply)
        , checkEq "second notification reply decodes to the supplied invalidation"
            (some inv2) (passNotificationOf? notif2Reply)
        , checkEq "first emission reported one emitted frame" (1 : Nat) summary1.emitted
        , checkEq "second emission reported one emitted frame" (1 : Nat) summary2.emitted
        , checkEq "handler was not signaled interrupted" false interrupted
        , checkEq "device closed exactly once" (1 : Nat) fakeSnap.closes
        , checkEq "final adapter inFlight is 0" (0 : Nat) adapterSnap.inFlight
        , checkEq "final adapter queuedReplies is 0" (0 : Nat) adapterSnap.queuedReplies
        , checkEq "final adapter pendingUniques is empty" ([] : List UInt64)
            adapterSnap.pendingUniques ] }

-- PASS24: fatal adapter write regressions drop later queued frames ----------------------------

private def pass10NonNotificationEnoent (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xC11
  let u1 : UInt64 := 0xC12
  let inv1 : Fuse.Invalidation := .inode 91 0 0
  let eofGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let initWritten ← LeanIn.Task.Async.ofIO newJoinUnit
  let failedAttempt ← LeanIn.Task.Async.ofIO newJoinUnit
  let enteredU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let releaseU1 ← LeanIn.Task.Async.ofIO newJoinUnit
  let attempts ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (ByteArray × Bool)))
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initRequestFrame u0 0 0, getattrRequestFrame u1 10 1])
  let baseDevice := fake.toDevice
  let readCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let device : LeanInFuse.Device :=
    { readMessage := do
        let n ← readCount.atomically do
          let n ← get
          set (n + 1)
          pure n
        if n < 2 then
          baseDevice.readMessage
        else
          joinWaitIO eofGate
          pure none
      writeReady := baseDevice.writeReady
      writeReply := fun frame => do
        if passFrameUnique? frame == some u1 then
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, true)])
          let _ ← LeanIn.Task.Join.resolveFirst failedAttempt sharedRoute ()
          throw (IO.userError "IoSource.write: a write failed: ENOENT (-2)")
        else
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, false)])
          baseDevice.writeReply frame
          if passFrameUnique? frame == some u0 then
            let _ ← LeanIn.Task.Join.resolveFirst initWritten sharedRoute ()
      close := baseDevice.close }
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun request _ctx => do
        if request.header.unique == u1 then
          LeanIn.Task.Join.resolve enteredU1 sharedRoute ()
          joinWaitIO releaseU1
          pure (.ok .empty)
        else
          pure (.ok .empty) }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 4, maxQueuedReplies := 8 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin initWritten
  let _ ← awaitJoin enteredU1
  let _ ← fake.closeWriteGate
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve releaseU1 sharedRoute ())
  let _ ← fake.awaitWriteParked
  let _ ← LeanInFuse.Adapter.emitInvalidations adapter [inv1]
  let midSnap ← LeanIn.Task.Async.ofIO adapter.snapshot
  let _ ← fake.openWriteGate
  let _ ← awaitJoin failedAttempt
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve eofGate sharedRoute ())
  let result ← LeanIn.Task.Async.await adapterTask
  let attemptsList ← LeanIn.Task.Async.ofIO (attempts.atomically do pure (← get))
  let attemptFrames := attemptsList.map (fun p => p.1)
  let attemptFailed := attemptsList.map (fun p => p.2)
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let adapterSnap ← LeanIn.Task.Async.ofIO adapter.snapshot
  let detailOk := match result with
    | .error (.writeFailed detail) => detail.contains "ENOENT (-2)"
    | _ => false
  pure
    [ checkCond "non-notification U1 ENOENT reply failure returns typed writeFailed"
        detailOk (describeAdapterResult result)
    , checkEq "both INIT and U1 reply were attempted" [u0, u1]
        (passUniquesOfFrames attemptFrames)
    , checkEq "only the U1 reply attempt failed" [false, true] attemptFailed
    , checkEq "failing U1 reply frame attempted exactly once" (1 : Nat)
        (countFrameUnique u1 attemptFrames)
    , checkEq "later notification frame was queued before the failing write"
        (2 : Nat) midSnap.queuedReplies
    , checkEq "later notification frame was never attempted" (0 : Nat)
        (notificationCount inv1 attemptFrames)
    , checkEq "device accepted only the INIT reply" [u0]
        (passUniquesOfFrames fakeSnap.replies)
    , checkEq "device closed exactly once" (1 : Nat) fakeSnap.closes
    , checkEq "final adapter queuedReplies is 0" (0 : Nat) adapterSnap.queuedReplies
    , checkEq "final adapter pendingUniques is empty" ([] : List UInt64)
        adapterSnap.pendingUniques ]

private def pass10NotificationFatal (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (label : String) (message : String) (expectDetail : String) :
    LeanIn.Task.Async (List CheckCase) := do
  let u0 : UInt64 := 0xC21
  let inv1 : Fuse.Invalidation := .inode 111 0 0
  let inv2 : Fuse.Invalidation := .inode 112 0 0
  let eofGate ← LeanIn.Task.Async.ofIO newJoinUnit
  let initWritten ← LeanIn.Task.Async.ofIO newJoinUnit
  let failedAttempt ← LeanIn.Task.Async.ofIO newJoinUnit
  let attempts ← LeanIn.Task.Async.ofIO (Std.Mutex.new ([] : List (ByteArray × Bool)))
  let notificationFailed ← LeanIn.Task.Async.ofIO (Std.Mutex.new (false : Bool))
  let fake ← LeanIn.Task.Async.ofIO
    (LeanInFuse.FakeDevice.new [initRequestFrame u0 0 0])
  let baseDevice := fake.toDevice
  let readCount ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let device : LeanInFuse.Device :=
    { readMessage := do
        let n ← readCount.atomically do
          let n ← get
          set (n + 1)
          pure n
        if n < 1 then
          baseDevice.readMessage
        else
          joinWaitIO eofGate
          pure none
      writeReady := baseDevice.writeReady
      writeReply := fun frame => do
        let isNotif := match Fuse.decodeNotification frame with
          | .ok _ => true
          | .error _ => false
        let failedNow ←
          if isNotif then
            notificationFailed.atomically do
              let already ← get
              if already then
                pure false
              else
                set true
                pure true
          else
            pure false
        if failedNow then
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, true)])
          let _ ← LeanIn.Task.Join.resolveFirst failedAttempt sharedRoute ()
          throw (IO.userError message)
        else
          attempts.atomically do
            let xs ← get
            set (xs ++ [(frame, false)])
          baseDevice.writeReply frame
          if passFrameUnique? frame == some u0 then
            let _ ← LeanIn.Task.Join.resolveFirst initWritten sharedRoute ()
      close := baseDevice.close }
  let handler : LeanInFuse.Adapter.Handler :=
    { handle := fun _ _ => pure (.ok .empty) }
  let adapter ← LeanIn.Task.Async.ofIO
    (LeanInFuse.Adapter.new { maxInFlight := 4, maxQueuedReplies := 8 } device handler)
  let adapterTask ← LeanIn.Task.Async.spawn
    (sharedSpawnRoute sharedRoute adapter.runAsync)
  let _ ← awaitJoin initWritten
  let _ ← fake.closeWriteGate
  let summary1 ← LeanInFuse.Adapter.emitInvalidations adapter [inv1]
  let _ ← fake.awaitWriteParked
  let summary2 ← LeanInFuse.Adapter.emitInvalidations adapter [inv2]
  let midSnap ← LeanIn.Task.Async.ofIO adapter.snapshot
  let _ ← fake.openWriteGate
  let _ ← awaitJoin failedAttempt
  LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve eofGate sharedRoute ())
  let result ← LeanIn.Task.Async.await adapterTask
  let attemptsList ← LeanIn.Task.Async.ofIO (attempts.atomically do pure (← get))
  let attemptFrames := attemptsList.map (fun p => p.1)
  let attemptFailed := attemptsList.map (fun p => p.2)
  let fakeSnap ← LeanIn.Task.Async.ofIO fake.snapshot
  let adapterSnap ← LeanIn.Task.Async.ofIO adapter.snapshot
  let detailOk := match result with
    | .error (.writeFailed detail) => detail.contains expectDetail
    | _ => false
  let attemptFrame1 := nth? attemptFrames 1 |>.getD ByteArray.empty
  pure
    [ checkCond s!"{label}: typed writeFailed with the non-ENOENT detail"
        detailOk (describeAdapterResult result)
    , checkEq s!"{label}: INIT and the failing notification were attempted" [u0, 0]
        (passUniquesOfFrames attemptFrames)
    , checkEq s!"{label}: only the first notification attempt failed" [false, true]
        attemptFailed
    , checkEq s!"{label}: failing notification decodes to supplied invalidation"
        (some inv1) (passNotificationOf? attemptFrame1)
    , checkEq s!"{label}: both notifications were queued before the failing write"
        (2 : Nat) midSnap.queuedReplies
    , checkEq s!"{label}: first emission reported one emitted frame" (1 : Nat)
        summary1.emitted
    , checkEq s!"{label}: second emission reported one emitted frame" (1 : Nat)
        summary2.emitted
    , checkEq s!"{label}: second notification was never attempted" (0 : Nat)
        (notificationCount inv2 attemptFrames)
    , checkEq s!"{label}: device accepted only the INIT reply" [u0]
        (passUniquesOfFrames fakeSnap.replies)
    , checkEq s!"{label}: device closed exactly once" (1 : Nat) fakeSnap.closes
    , checkEq s!"{label}: final adapter queuedReplies is 0" (0 : Nat)
        adapterSnap.queuedReplies ]

private def pass24Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PASS24 fatal adapter write regressions drop later queued frames"
  let mut cases : List CheckCase := []
  cases := cases ++ (← pass10NonNotificationEnoent sharedRoute)
  cases := cases ++ (← pass10NotificationFatal sharedRoute "notification EIO (-5)"
    "IoSource.write: a write failed: EIO (-5)" "EIO (-5)")
  cases := cases ++ (← pass10NotificationFatal sharedRoute "notification io disk gone"
    "disk gone" "disk gone")
  pure { name, cases }
private def uniquesOfFrames (frames : List ByteArray) : List UInt64 :=
  frames.foldl (fun acc frame =>
    match frameUnique? frame with
    | some u => acc ++ [u]
    | none => acc) []

private def containsU (u : UInt64) (us : List UInt64) : Bool :=
  us.foldl (fun b x => b || x == u) false

private def countU (u : UInt64) (us : List UInt64) : Nat :=
  us.foldl (fun n x => if x == u then n + 1 else n) 0

private def describeOutHeader (frame : ByteArray) : String :=
  match Fuse.decodeOutHeader frame with
  | .ok header =>
      s!"len={header.len.toNat} error={header.error} unique={header.unique} size={frame.size}"
  | .error e => s!"decode-failed {repr e} size={frame.size}"

private def p9FrameHeader? (frame : ByteArray) : Option Fuse.OutHeader :=
  match Fuse.decodeOutHeader frame with
  | .ok header => some header
  | .error _ => none

private def p9FramePayload (frame : ByteArray) : ByteArray :=
  frame.extract Fuse.outHeaderSize frame.size

private def p9DecodeOpen (frame : ByteArray) : Option Fuse.OpenOut :=
  match Fuse.decodeOpenOut (p9FramePayload frame) with
  | .ok out => some out
  | .error _ => none

private def p9NewJoinUnit : IO (LeanIn.Task.Join Unit) :=
  (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

private def p9AwaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def p9SharedSpawnRoute {α : Type} (sharedRoute : LeanIn.Task.Item → BaseIO Unit)
    (a : LeanIn.Task.Async α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => a.step k { ctx with resume := sharedRoute }⟩

private structure P9WriteState where
  count : Nat := 0
  waiters : List (Nat × LeanIn.Task.Join Unit) := []

private structure P9WriteWatch where
  state : Std.Mutex P9WriteState
  push : LeanIn.Task.Item → BaseIO Unit

private def P9WriteWatch.new (push : LeanIn.Task.Item → BaseIO Unit) :
    IO P9WriteWatch := do
  let state ← Std.Mutex.new ({} : P9WriteState)
  pure { state := state, push := push }

private def P9WriteWatch.note (w : P9WriteWatch) : IO Unit := do
  let resolved ← w.state.atomically do
    let st ← get
    let next := st.count + 1
    let now := st.waiters.filter (fun (target, _) => target <= next)
    let later := st.waiters.filter (fun (target, _) => !(target <= next))
    set { st with count := next, waiters := later }
    pure now
  for (_, j) in resolved do
    LeanIn.Task.Join.resolveFirst j w.push ()

private def P9WriteWatch.awaitAtLeast (w : P9WriteWatch) (n : Nat) :
    LeanIn.Task.Async Unit := do
  let join ← LeanIn.Task.Async.ofIO p9NewJoinUnit
  let registered ← LeanIn.Task.Async.ofIO do
    w.state.atomically do
      let st ← get
      if st.count >= n then
        pure false
      else
        set { st with waiters := st.waiters ++ [(n, join)] }
        pure true
  if registered then
    p9AwaitJoin join
  else
    pure ()

private def p9WrapWriteWatch (w : P9WriteWatch) (base : Source) : Source :=
  { base with
    write := fun bytes => do
      let r ← base.write bytes
      match r with
      | .ok _ => LeanIn.Task.Async.ofIO (w.note)
      | .error _ => pure ()
      pure r }

private def p9PushReadIO (s : ScriptedSource) (bytes : ByteArray) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (s.pushRead bytes)
  pure ()

private def p9PushEofIO (s : ScriptedSource) : LeanIn.Task.Async Unit := do
  let _ ← LeanIn.Task.Async.ofIO (s.pushEof)
  pure ()

private def pass9Group (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PASS9 Passthrough optional BlockingRunner offloads adapter blocking calls"
  let mut cases : List CheckCase := []
  let abi ← LeanIn.Task.Async.ofIO Shim.abi
  let ctx? ← captureInterruptContext
  match ctx? with
  | none =>
      pure { name := name,
             cases := [failCase "PASS9 obtain handler context" "no request captured context"] }
  | some ctx =>
      -- blocking := none control preserves PASS4 inline adapter behavior.
      let rigNone ← LeanIn.Task.Async.ofIO
        (sp4Rig abi sp4BaseState
          (openScript := [.ok 101])
          (closeScript := [.ok ()])
          (openIoctlScript := [.ok 21]))
      let lookupNoneRes ← sp4Lookup rigNone ctx 0x3011 1 "backing"
      let (csNone0, nNone) := sp4Take "PASS9 none lookup backing" cases lookupNoneRes
      cases := csNone0
      let openNoneRes ← sp4OpenAt rigNone ctx 0x3012 nNone
      let (csNone1, outNone) := sp4Take "PASS9 none open backing" cases openNoneRes
      cases := csNone1
      let obsNone ← LeanIn.Task.Async.ofIO (rigNone.platform.snapshot)
      let statsNone ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigNone.stats)
      let snapNone ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigNone.adapter)
      cases := cases ++
        [ checkEq "blocking=none openFlags equals abi.fopenPassthrough"
            abi.fopenPassthrough outNone.openFlags
        , checkEq "blocking=none backingId equals kernel id 21"
            (Int32.ofUInt32 21) outNone.backingId
        , checkEq "blocking=none openBacking key 5" [5] obsNone.openKeys
        , checkEq "blocking=none adapter entry binds node id and kernel id"
            ([{ nodeId := nNone, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
              List Backing.Entry) snapNone.entries
        , checkEq "blocking=none stats opensBacking = 1" (1 : Nat) statsNone.opensBacking ] ++
        checkOpenObsAt "PASS9 none" abi obsNone 0 101

      -- handler accepts optional blocking := some runner.
      let runnerH ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
      let (platformH, fpH, adapterH, _stateH, handlerH) ← LeanIn.Task.Async.ofIO do
        let (platform, fp) ← mkFakePlatform abi
          (openScript := [.ok 102])
          (closeScript := [.ok ()])
          (openIoctlScript := [.ok 22])
        let (adapter, _errors) ← newCapturingAdapter platform (negotiated := false)
        Backing.Adapter.setProtocol adapter abi.fuseInitExt abi.fusePassthroughFlags2 1
        let state ← Std.Mutex.new sp4BaseState
        let handler ← Passthrough.handler state adapter abi (some runnerH)
        pure (platform, fp, adapter, state, handler)
      let lookupHRes ← handlerH.handle (mkRequest 0x3021 1 (.lookup "backing".toUTF8)) ctx
      let (csH0, nH) := sp4Take "PASS9 handler lookup backing" cases
        (parseLookupReply lookupHRes)
      cases := csH0
      let openHRes ← handlerH.handle
        (mkRequest 0x3022 nH (.open { flags := 0, openFlags := 0 })) ctx
      let (csH1, outH) := sp4Take "PASS9 handler open backing" cases
        (parseOpenReply openHRes)
      cases := csH1
      let obsH ← LeanIn.Task.Async.ofIO (fpH.snapshot)
      let snapH ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot adapterH)
      cases := cases ++
        [ checkEq "handler blocking=some openFlags passthrough"
            abi.fopenPassthrough outH.openFlags
        , checkEq "handler blocking=some backingId equals kernel id 22"
            (Int32.ofUInt32 22) outH.backingId
        , checkEq "handler blocking=some openBacking key 5" [5] obsH.openKeys
        , checkEq "handler blocking=some adapter entry binds kernel id"
            ([{ nodeId := nH, logicalId := 5, kernelBackingId := 22, refs := 1 }] :
              List Backing.Entry) snapH.entries ] ++
        checkOpenObsAt "PASS9 handler" abi obsH 0 102
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runnerH)

      -- Main pump scenario with gated openBacking, backing-open ioctl, and close ioctl.
      let openGate ← LeanIn.Task.Async.ofIO ReleaseGate.new
      let openIoctlGate ← LeanIn.Task.Async.ofIO ReleaseGate.new
      let closeIoctlGate ← LeanIn.Task.Async.ofIO ReleaseGate.new
      let openEntered ← LeanIn.Task.Async.ofIO p9NewJoinUnit
      let openIoctlEntered ← LeanIn.Task.Async.ofIO p9NewJoinUnit
      let closeEntered ← LeanIn.Task.Async.ofIO p9NewJoinUnit
      let gates : PlatformGates :=
        { openBacking := some
            { gate := openGate, enteredJoin := some openEntered, push := some sharedRoute }
          openIoctl := some
            { gate := openIoctlGate, enteredJoin := some openIoctlEntered,
              push := some sharedRoute }
          closeIoctl := some
            { gate := closeIoctlGate, enteredJoin := some closeEntered,
              push := some sharedRoute } }
      let runner ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
      let rig ← LeanIn.Task.Async.ofIO
        (sp4Rig abi sp4BaseState
          (openScript := [.ok 101])
          (closeScript := [.ok ()])
          (openIoctlScript := [.ok 21])
          (closeIoctlScript := [.ok 0])
          (blocking := some runner)
          (gates := some gates))
      let lookupBRes ← sp4Lookup rig ctx 0x3111 1 "backing"
      let (csB0, nBacking) := sp4Take "PASS9 pump lookup backing" cases lookupBRes
      cases := csB0
      let lookupVRes ← sp4Lookup rig ctx 0x3112 1 "virtual"
      let (csB1, nVirtual) := sp4Take "PASS9 pump lookup virtual" cases lookupVRes
      cases := csB1
      let fuseS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
      let stopS ← LeanIn.Task.Async.ofIO (ScriptedSource.new)
      let watch ← LeanIn.Task.Async.ofIO (P9WriteWatch.new sharedRoute)
      let pump ← LeanIn.Task.Async.ofIO
        (Pump.new { maxInFlight := 4, maxQueuedReplies := 8 }
          (p9WrapWriteWatch watch fuseS.source) stopS.source rig.handler)
      let task ← LeanIn.Task.Async.spawn (p9SharedSpawnRoute sharedRoute pump.runAsync)
      let uInit : UInt64 := 0x3201
      let uOpenB : UInt64 := 0x3202
      let uOpenV : UInt64 := 0x3203
      let uGetV : UInt64 := 0x3204
      let uReadB : UInt64 := 0x3205
      let uRelB : UInt64 := 0x3206
      let uGetV2 : UInt64 := 0x3207

      p9PushReadIO fuseS (initRequestFrame uInit 0 0)
      LeanIn.Task.Async.ofIO fuseS.signalReadable
      let _ ← watch.awaitAtLeast 1
      p9PushReadIO fuseS
        (Fuse.encodeRequest (mkRequest uOpenB nBacking (.open { flags := 0, openFlags := 0 })))
      let _ ← p9AwaitJoin openEntered
      let _ ← fuseS.awaitReadPending
      p9PushReadIO fuseS
        (Fuse.encodeRequest (mkRequest uOpenV nVirtual (.open { flags := 0, openFlags := 0 })))
      let _ ← watch.awaitAtLeast 2
      let snapV ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameOpenV := nth? snapV.writes 1 |>.getD ByteArray.empty
      LeanIn.Task.Async.ofIO openGate.open
      let _ ← p9AwaitJoin openIoctlEntered
      let _ ← fuseS.awaitReadPending
      p9PushReadIO fuseS
        (Fuse.encodeRequest (mkRequest uGetV nVirtual
          (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })))
      let _ ← watch.awaitAtLeast 3
      let snapGetV ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameGetV := nth? snapGetV.writes 2 |>.getD ByteArray.empty
      LeanIn.Task.Async.ofIO openIoctlGate.open
      let _ ← watch.awaitAtLeast 4
      let snapOpenB ← LeanIn.Task.Async.ofIO fuseS.snapshot
      let frameOpenB := nth? snapOpenB.writes 3 |>.getD ByteArray.empty
      let outOpenB? := p9DecodeOpen frameOpenB
      let snapAdapter ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
      let obsPump ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
      let statsPump ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
      match outOpenB? with
      | none =>
          cases := cases ++ [failCase "PASS9 backing OPEN reply decodes" (describeOutHeader frameOpenB)]
      | some outB =>
          cases := cases ++
            [ checkEq "carrier progresses: virtual OPEN reply written while openBacking gated"
                (match p9FrameHeader? frameOpenV, p9DecodeOpen frameOpenV with
                  | some h, some o => h.unique == uOpenV && h.error == 0 &&
                      o.openFlags == 0 && o.backingId == 0
                  | _, _ => false) true
            , checkEq "carrier progresses: GETATTR reply written while backing-open ioctl gated"
                (match p9FrameHeader? frameGetV with
                  | some h => h.unique == uGetV && h.error == 0
                  | none => false) true
            , checkCond "backing open reply binds requester unique, passthrough flags, kernel id"
                (match p9FrameHeader? frameOpenB with
                  | some h => h.unique == uOpenB && h.error == 0 &&
                      outB.openFlags == abi.fopenPassthrough &&
                      outB.backingId == Int32.ofUInt32 21
                  | none => false) (describeOutHeader frameOpenB)
            , checkEq "adapter entry binds node id, logical id, kernel id, refs"
                ([{ nodeId := nBacking, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
                  List Backing.Entry) snapAdapter.entries
            , checkEq "adapter handle binds open fh to node/kernel binding"
                ([{ fh := outB.fh, nodeId := nBacking, logicalId := 5, kernelBackingId := 21 }] :
                  List Backing.HandleBinding) snapAdapter.handles
            , checkEq "openBacking key is 5" [5] obsPump.openKeys
            , checkEq "openBacking called once" (1 : Nat) obsPump.openCalls
            , checkEq "closeBacking closes descriptor 101" [101] obsPump.closedFds
            , checkEq "closeBacking called once" (1 : Nat) obsPump.closeCalls
            , checkEq "backing-open ioctl observed once" (1 : Nat) obsPump.openIoctls.length
            , checkEq "stats opensBacking = 1" (1 : Nat) statsPump.opensBacking
            , checkEq "stats opensVirtual = 1" (1 : Nat) statsPump.opensVirtual ] ++
            checkOpenObsAt "PASS9 pump" abi obsPump 0 101

          let _ ← fuseS.awaitReadPending
          p9PushReadIO fuseS
            (Fuse.encodeRequest (mkRequest uReadB nBacking
              (.read { fh := outB.fh, offset := 0, size := 64, readFlags := 0,
                       lockOwner := 0, flags := 0, padding := 0 })))
          let _ ← watch.awaitAtLeast 5
          let snapRead ← LeanIn.Task.Async.ofIO fuseS.snapshot
          let frameRead := nth? snapRead.writes 4 |>.getD ByteArray.empty
          cases := cases ++
            [ checkCond "backing READ stays typed ENOSYS correlated to requester"
                (match p9FrameHeader? frameRead with
                  | some h => h.unique == uReadB && h.error == Fuse.Errno.nosys.toInt32 &&
                      h.len.toNat == Fuse.outHeaderSize && frameRead.size == Fuse.outHeaderSize
                  | none => false) (describeOutHeader frameRead) ]

          let _ ← fuseS.awaitReadPending
          p9PushReadIO fuseS
            (Fuse.encodeRequest (mkRequest uRelB nBacking
              (.release { fh := outB.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })))
          let _ ← p9AwaitJoin closeEntered
          let _ ← fuseS.awaitReadPending
          p9PushReadIO fuseS
            (Fuse.encodeRequest (mkRequest uGetV2 nVirtual
              (.getattr { getattrFlags := 0, dummy := 0, fh := 0 })))
          let _ ← watch.awaitAtLeast 6
          let snapGetV2 ← LeanIn.Task.Async.ofIO fuseS.snapshot
          let frameGetV2 := nth? snapGetV2.writes 5 |>.getD ByteArray.empty
          LeanIn.Task.Async.ofIO closeIoctlGate.open
          let _ ← watch.awaitAtLeast 7
          let snapRel ← LeanIn.Task.Async.ofIO fuseS.snapshot
          let frameRel := nth? snapRel.writes 6 |>.getD ByteArray.empty
          let snapAfterRel ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
          let obsAfterRel ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
          let statsAfterRel ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
          let _ ← fuseS.awaitReadPending
          p9PushEofIO fuseS
          let result ← LeanIn.Task.Async.await task
          let fsFinal ← LeanIn.Task.Async.ofIO fuseS.snapshot
          let ssFinal ← LeanIn.Task.Async.ofIO stopS.snapshot
          LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runner)
          let uniques := uniquesOfFrames fsFinal.writes
          cases := cases ++
            [ checkEq "carrier progresses: GETATTR reply written while close ioctl gated"
                (match p9FrameHeader? frameGetV2 with
                  | some h => h.unique == uGetV2 && h.error == 0
                  | none => false) true
            , checkCond "release reply correlates to requester with success"
                (match p9FrameHeader? frameRel with
                  | some h => h.unique == uRelB && h.error == 0 &&
                      h.len.toNat == Fuse.outHeaderSize
                  | none => false) (describeOutHeader frameRel)
            , checkEq "release removes adapter entries" ([] : List Backing.Entry)
                snapAfterRel.entries
            , checkEq "release removes adapter handles" ([] : List Backing.HandleBinding)
                snapAfterRel.handles
            , checkEq "kernel close counted once" (1 : Nat) snapAfterRel.kernelCloses
            , checkEq "closeBacking called once" (1 : Nat) obsAfterRel.closeCalls
            , checkEq "backing-close ioctl observed once" (1 : Nat)
                obsAfterRel.closeIoctls.length
            , checkEq "release failure count zero" (0 : Nat) statsAfterRel.releaseFailures
            , checkEq "releases stat equals 1" (1 : Nat) statsAfterRel.releases
            , checkEq "final write order is INIT, virtual open, getattr, backing open, read, getattr, release"
                [uInit, uOpenV, uGetV, uOpenB, uReadB, uGetV2, uRelB] uniques
            , checkCond "pump returns ok after gated blocked callbacks released"
                (pumpSucceeded result) (describePumpResult result)
            , checkEq "fuse closed once" (1 : Nat) fsFinal.closeCalls
            , checkEq "stop closed once" (1 : Nat) ssFinal.closeCalls ] ++
            checkCloseObsAt "PASS9 pump" abi obsAfterRel 0 21

      -- Failing blocking job maps to .error .io with lastError describing the failure.
      let runnerFail ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
      let rigFail ← LeanIn.Task.Async.ofIO
        (sp4Rig abi sp4BaseState
          (blocking := some runnerFail)
          (throwOpenBacking := some "backing open boom"))
      let lookupFailRes ← sp4Lookup rigFail ctx 0x3301 1 "backing"
      let (csF0, nFail) := sp4Take "PASS9 failing-job lookup backing" cases lookupFailRes
      cases := csF0
      let (_, hBefore) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rigFail.state)
      let failOpen ← rigFail.handler.handle
        (mkRequest 0x3302 nFail (.open { flags := 0, openFlags := 0 })) ctx
      let (_, hAfter) ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rigFail.state)
      let statsFail ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigFail.stats)
      let obsFail ← LeanIn.Task.Async.ofIO (rigFail.platform.snapshot)
      let snapFail ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigFail.adapter)
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runnerFail)
      cases := cases ++
        [ checkEq "failed blocking job maps handler reply to typed .error .io"
            (Except.error Fuse.Errno.io : Except Fuse.Errno Fuse.Reply) failOpen
        , checkEq "failed blocking open rolls back allocated Mem handle" hBefore hAfter
        , checkEq "failed blocking open records registerFailures = 1"
            (1 : Nat) statsFail.registerFailures
        , checkCond "failed blocking open lastError describes blocking failure"
            (optionStringContains statsFail.lastError "blocking job failed" &&
              optionStringContains statsFail.lastError "backing open boom")
            s!"lastError {repr statsFail.lastError}"
        , checkEq "failed blocking open recorded one openBacking call"
            (1 : Nat) obsFail.openCalls
        , checkEq "failed blocking open leaves adapter entries empty"
            ([] : List Backing.Entry) snapFail.entries ]

      -- Release close failure preserves PASS4 typed error/statistics/lastError under blocking.
      let runnerRel ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
      let rigRel ← LeanIn.Task.Async.ofIO
        (sp4Rig abi sp4BaseState
          (openScript := [.ok 101])
          (closeScript := [.ok ()])
          (openIoctlScript := [.ok 21])
          (closeIoctlScript := [.error 5])
          (blocking := some runnerRel))
      let lookupRelRes ← sp4Lookup rigRel ctx 0x3401 1 "backing"
      let (csR0, nRel) := sp4Take "PASS9 release-failure lookup backing" cases lookupRelRes
      cases := csR0
      let openRelRes ← sp4OpenAt rigRel ctx 0x3402 nRel
      let (csR1, outRel) := sp4Take "PASS9 release-failure open backing" cases openRelRes
      cases := csR1
      let rel1 ← rigRel.handler.handle
        (mkRequest 0x3403 nRel
          (.release { fh := outRel.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
      let snapRelFail ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigRel.adapter)
      let statsRelFail ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigRel.stats)
      let obsRelFail1 ← LeanIn.Task.Async.ofIO (rigRel.platform.snapshot)
      let rel2 ← rigRel.handler.handle
        (mkRequest 0x3404 nRel
          (.release { fh := outRel.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
      let obsRelFail2 ← LeanIn.Task.Async.ofIO (rigRel.platform.snapshot)
      LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runnerRel)
      cases := cases ++
        [ checkEq "blocking release close failure replies typed .error .io"
            (Except.error Fuse.Errno.io : Except Fuse.Errno Fuse.Reply) rel1
        , checkEq "blocking release failure removes entries" ([] : List Backing.Entry)
            snapRelFail.entries
        , checkEq "blocking release failure records releaseFailures = 1"
            (1 : Nat) statsRelFail.releaseFailures
        , checkCond "blocking release failure lastError names errno 5"
            (optionStringContains statsRelFail.lastError "errno 5")
            s!"lastError {repr statsRelFail.lastError}"
        , checkEq "blocking release failure keeps closeFailures = 1"
            (1 : Nat) snapRelFail.closeFailures
        , checkEq "blocking release failure kernelCloses = 0"
            (0 : Nat) snapRelFail.kernelCloses
        , checkEq "second blocking release replies .ok .empty"
            (Except.ok .empty : Except Fuse.Errno Fuse.Reply) rel2
        , checkEq "second release issues no further closeBacking call"
            obsRelFail1.closeCalls obsRelFail2.closeCalls ]
      pure { name := name, cases := cases }

-- PASS10-PASS16: device-layer writable backing open, refusals, EPERM, and userspace path -------

private def sp10Entry (path : List String) (kind : Fuse.Projection.NodeKind)
    (mode : UInt32) (size : UInt64) (openPolicy : Fuse.Projection.OpenPolicy)
    (writable : Bool := false) (uid : UInt32 := 1000) (gid : UInt32 := 1000) :
    Fuse.Provider.Entry :=
  { path := path
    kind := kind
    attr :=
      { ino := 0
        size := size
        mode := mode
        nlink := 1
        uid := uid
        gid := gid
        mtime := 0
        mtimeNsec := 0 }
    openPolicy := openPolicy
    writable := writable }

private def sp10MemState (state : Std.Mutex Fuse.Mem.State) :
    IO Fuse.Mem.State :=
  state.atomically do pure (← get)

private def sp10OpenRaw (rig : Sp4Rig) (ctx : Pump.InterruptContext)
    (unique nodeId : UInt64) (flags : UInt32) :
    LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply) :=
  rig.handler.handle
    (mkRequest unique nodeId (.open { flags := flags, openFlags := 0 })) ctx

private def parseWriteReply : Except Fuse.Errno Fuse.Reply → Except String Fuse.WriteOut
  | .ok (.write out) => .ok out
  | .ok other => .error s!"expected write reply, observed {repr other}"
  | .error err => .error s!"write failed: {repr err}"

private def parseEntryReply : Except Fuse.Errno Fuse.Reply → Except String Fuse.EntryOut
  | .ok (.entry out) => .ok out
  | .ok other => .error s!"expected entry reply, observed {repr other}"
  | .error err => .error s!"entry request failed: {repr err}"

private def parseCreateReply : Except Fuse.Errno Fuse.Reply →
    Except String (Fuse.EntryOut × Fuse.OpenOut)
  | .ok (.create entry out) => .ok (entry, out)
  | .ok other => .error s!"expected create reply, observed {repr other}"
  | .error err => .error s!"create failed: {repr err}"

private def pass10Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name :=
    "PASS10 write-intent OPEN on writable backing registers kernel id, replies passthrough, RELEASE closes"
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp10Entry ["backing-w"] (.backing 5) 0o644 0 .allow (writable := true))
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21])
      (closeIoctlScript := [.ok 0]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x5011 1 "backing-w"
  let (cs1, nW) := sp4Take "PASS10 lookup backing-w" cases lookupRes
  cases := cs1
  let beforeInfo ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let statsAfterLookup ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let openRaw ← sp10OpenRaw rig ctx 0x5012 nW Fuse.oRDWR
  let (cs2, out) := sp4Take "PASS10 write-intent open backing-w" cases
    (parseOpenReply openRaw)
  cases := cs2
  let handlesAfterOpen ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let afterOpenInfo ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let snapAfterOpen ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let errorsAfterOpen ← LeanIn.Task.Async.ofIO (captureErrorList rig.errors)
  let obsAfterOpen ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let statsAfterOpen ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS10 OPEN reply openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough out.openFlags
    , checkEq "PASS10 OPEN reply backingId equals kernel id 21"
        (Int32.ofUInt32 21) out.backingId
    , checkEq "PASS10 OPEN reply fh is freshly allocated beforeNextFh"
        beforeInfo.1 out.fh
    , checkEq "PASS10 Mem holds one passthrough handle bound to opened fh and node"
        ([{ fh := out.fh, nodeId := nW, payload := .passthrough 5 }] :
          List Fuse.Projection.Handle) handlesAfterOpen
    , checkEq "PASS10 Mem nextFh increments by one"
        (beforeInfo.1 + 1) afterOpenInfo.1
    , checkEq "PASS10 adapter negotiated true" true snapAfterOpen.negotiated
    , checkEq "PASS10 adapter kernelOpens = 1" (1 : Nat) snapAfterOpen.kernelOpens
    , checkEq "PASS10 adapter reuses = 0" (0 : Nat) snapAfterOpen.reuses
    , checkEq "PASS10 adapter kernelCloses = 0" (0 : Nat) snapAfterOpen.kernelCloses
    , checkEq "PASS10 adapter registerFailures = 0" (0 : Nat)
        snapAfterOpen.registerFailures
    , checkEq "PASS10 adapter releases = 0" (0 : Nat) snapAfterOpen.releases
    , checkEq "PASS10 adapter activeEntries = 1" (1 : Nat) snapAfterOpen.activeEntries
    , checkEq "PASS10 adapter activeHandles = 1" (1 : Nat) snapAfterOpen.activeHandles
    , checkEq "PASS10 adapter entry binds node, logical id, kernel id, refs"
        ([{ nodeId := nW, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snapAfterOpen.entries
    , checkEq "PASS10 adapter handle binds fh, node, logical id, kernel id"
        ([{ fh := out.fh, nodeId := nW, logicalId := 5, kernelBackingId := 21 }] :
          List Backing.HandleBinding) snapAfterOpen.handles
    , checkEq "PASS10 adapter onError captures no errors"
        ([] : List Backing.Error) errorsAfterOpen
    , checkEq "PASS10 platform openCalls = 1" (1 : Nat) obsAfterOpen.openCalls
    , checkEq "PASS10 platform openKeys = [logicalIdKey 5]"
        [Backing.logicalIdKey 5] obsAfterOpen.openKeys
    , checkEq "PASS10 platform openIoctls length 1" (1 : Nat)
        obsAfterOpen.openIoctls.length
    , checkEq "PASS10 platform closeCalls = 1" (1 : Nat) obsAfterOpen.closeCalls
    , checkEq "PASS10 platform closedFds = [101]" [101] obsAfterOpen.closedFds
    , checkEq "PASS10 platform closeIoctls empty" (0 : Nat)
        obsAfterOpen.closeIoctls.length
    , checkEq "PASS10 platform ioctlCalls = 1" (1 : Nat) obsAfterOpen.ioctlCalls
    , checkEq "PASS10 stats opensBacking = 1" (1 : Nat) statsAfterOpen.opensBacking
    , checkEq "PASS10 stats deniedOpens = 0" (0 : Nat) statsAfterOpen.deniedOpens
    , checkEq "PASS10 stats readsBacking = 0" (0 : Nat) statsAfterOpen.readsBacking
    , checkEq "PASS10 stats releases = 0" (0 : Nat) statsAfterOpen.releases
    , checkEq "PASS10 OPEN adds no metadataRequests"
        statsAfterLookup.metadataRequests statsAfterOpen.metadataRequests ] ++
    checkOpenObsAt "PASS10 open" abi obsAfterOpen 0 101
  let releaseRes ← rig.handler.handle
    (mkRequest 0x5013 nW
      (.release { fh := out.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let handlesAfterRel ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let afterRelInfo ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let snapAfterRel ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsAfterRel ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let statsAfterRel ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS10 RELEASE reply is ok empty"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) releaseRes
    , checkEq "PASS10 RELEASE clears Mem handles"
        ([] : List Fuse.Projection.Handle) handlesAfterRel
    , checkEq "PASS10 RELEASE leaves Mem nextFh unchanged"
        afterOpenInfo.1 afterRelInfo.1
    , checkEq "PASS10 RELEASE clears adapter entries"
        ([] : List Backing.Entry) snapAfterRel.entries
    , checkEq "PASS10 RELEASE clears adapter handles"
        ([] : List Backing.HandleBinding) snapAfterRel.handles
    , checkEq "PASS10 RELEASE activeEntries = 0" (0 : Nat) snapAfterRel.activeEntries
    , checkEq "PASS10 RELEASE activeHandles = 0" (0 : Nat) snapAfterRel.activeHandles
    , checkEq "PASS10 RELEASE kernelOpens stays 1" (1 : Nat) snapAfterRel.kernelOpens
    , checkEq "PASS10 RELEASE kernelCloses = 1" (1 : Nat) snapAfterRel.kernelCloses
    , checkEq "PASS10 RELEASE adapter releases = 1" (1 : Nat) snapAfterRel.releases
    , checkEq "PASS10 RELEASE closeFailures = 0" (0 : Nat) snapAfterRel.closeFailures
    , checkEq "PASS10 RELEASE platform closeCalls stays 1"
        (1 : Nat) obsAfterRel.closeCalls
    , checkEq "PASS10 RELEASE platform closeIoctls length 1"
        (1 : Nat) obsAfterRel.closeIoctls.length
    , checkEq "PASS10 RELEASE platform ioctlCalls = 2"
        (2 : Nat) obsAfterRel.ioctlCalls
    , checkEq "PASS10 RELEASE stats releases = 1" (1 : Nat) statsAfterRel.releases
    , checkEq "PASS10 RELEASE stats opensBacking stays 1"
        (1 : Nat) statsAfterRel.opensBacking
    , checkEq "PASS10 RELEASE stats readsBacking stays 0"
        (0 : Nat) statsAfterRel.readsBacking
    , checkEq "PASS10 RELEASE adds no metadataRequests"
        statsAfterOpen.metadataRequests statsAfterRel.metadataRequests ] ++
    checkCloseObsAt "PASS10 release" abi obsAfterRel 0 21
  pure { name := name, cases := cases }

private def pass11Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name :=
    "PASS11 read-intent and write-intent opens on writable backing share kernel id and close on last RELEASE"
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp10Entry ["backing-w"] (.backing 5) 0o644 0 .allow (writable := true))
  let rig ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21])
      (closeIoctlScript := [.ok 0]))
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx 0x5111 1 "backing-w"
  let (cs1, nW) := sp4Take "PASS11 lookup backing-w" cases lookupRes
  cases := cs1
  let openR ← sp10OpenRaw rig ctx 0x5112 nW 0
  let (cs2, outR) := sp4Take "PASS11 read-intent open backing-w" cases
    (parseOpenReply openR)
  cases := cs2
  cases := cases ++
    [ checkEq "PASS11 read-intent openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough outR.openFlags
    , checkEq "PASS11 read-intent backingId equals kernel id 21"
        (Int32.ofUInt32 21) outR.backingId ]
  let openW ← sp10OpenRaw rig ctx 0x5113 nW Fuse.oRDWR
  let (cs3, outW) := sp4Take "PASS11 write-intent open backing-w" cases
    (parseOpenReply openW)
  cases := cs3
  let handlesAfterBoth ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let snapAfterBoth ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsAfterBoth ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let statsAfterBoth ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS11 write-intent openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough outW.openFlags
    , checkEq "PASS11 write-intent backingId equals kernel id 21"
        (Int32.ofUInt32 21) outW.backingId
    , checkCond "PASS11 both opens allocate distinct fresh fh"
        (outW.fh != outR.fh) s!"read {outR.fh}, write {outW.fh}"
    , checkEq "PASS11 Mem holds both passthrough handles"
        ([{ fh := outR.fh, nodeId := nW, payload := .passthrough 5 },
          { fh := outW.fh, nodeId := nW, payload := .passthrough 5 }] :
            List Fuse.Projection.Handle) handlesAfterBoth
    , checkEq "PASS11 adapter entry refs = 2"
        ([{ nodeId := nW, logicalId := 5, kernelBackingId := 21, refs := 2 }] :
          List Backing.Entry) snapAfterBoth.entries
    , checkEq "PASS11 adapter handles bind both fhs"
        ([{ fh := outR.fh, nodeId := nW, logicalId := 5, kernelBackingId := 21 },
          { fh := outW.fh, nodeId := nW, logicalId := 5, kernelBackingId := 21 }] :
            List Backing.HandleBinding) snapAfterBoth.handles
    , checkEq "PASS11 adapter kernelOpens = 1" (1 : Nat) snapAfterBoth.kernelOpens
    , checkEq "PASS11 adapter reuses = 1" (1 : Nat) snapAfterBoth.reuses
    , checkEq "PASS11 adapter kernelCloses = 0" (0 : Nat) snapAfterBoth.kernelCloses
    , checkEq "PASS11 adapter releases = 0" (0 : Nat) snapAfterBoth.releases
    , checkEq "PASS11 platform openCalls stays 1" (1 : Nat) obsAfterBoth.openCalls
    , checkEq "PASS11 platform openIoctls stays 1" (1 : Nat)
        obsAfterBoth.openIoctls.length
    , checkEq "PASS11 platform closeCalls stays 1" (1 : Nat) obsAfterBoth.closeCalls
    , checkEq "PASS11 platform closedFds stays [101]" [101] obsAfterBoth.closedFds
    , checkEq "PASS11 platform closeIoctls stays empty" (0 : Nat)
        obsAfterBoth.closeIoctls.length
    , checkEq "PASS11 stats opensBacking = 2" (2 : Nat) statsAfterBoth.opensBacking
    , checkEq "PASS11 stats deniedOpens = 0" (0 : Nat) statsAfterBoth.deniedOpens
    , checkEq "PASS11 stats readsBacking = 0" (0 : Nat) statsAfterBoth.readsBacking ]
  let relW ← rig.handler.handle
    (mkRequest 0x5114 nW
      (.release { fh := outW.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let snapAfterRelW ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsAfterRelW ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS11 first RELEASE reply is ok empty"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) relW
    , checkEq "PASS11 first RELEASE leaves entry with refs = 1"
        ([{ nodeId := nW, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snapAfterRelW.entries
    , checkEq "PASS11 first RELEASE leaves only read handle"
        ([{ fh := outR.fh, nodeId := nW, logicalId := 5, kernelBackingId := 21 }] :
          List Backing.HandleBinding) snapAfterRelW.handles
    , checkEq "PASS11 first RELEASE kernelCloses = 0" (0 : Nat)
        snapAfterRelW.kernelCloses
    , checkEq "PASS11 first RELEASE releases = 1" (1 : Nat) snapAfterRelW.releases
    , checkEq "PASS11 first RELEASE issues no kernel close ioctl" (0 : Nat)
        obsAfterRelW.closeIoctls.length ]
  let relR ← rig.handler.handle
    (mkRequest 0x5115 nW
      (.release { fh := outR.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let handlesAfterRelR ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let snapAfterRelR ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let obsAfterRelR ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let statsAfterRelR ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  cases := cases ++
    [ checkEq "PASS11 second RELEASE reply is ok empty"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) relR
    , checkEq "PASS11 second RELEASE clears Mem handles"
        ([] : List Fuse.Projection.Handle) handlesAfterRelR
    , checkEq "PASS11 second RELEASE clears adapter entries"
        ([] : List Backing.Entry) snapAfterRelR.entries
    , checkEq "PASS11 second RELEASE clears adapter handles"
        ([] : List Backing.HandleBinding) snapAfterRelR.handles
    , checkEq "PASS11 second RELEASE kernelOpens stays 1" (1 : Nat)
        snapAfterRelR.kernelOpens
    , checkEq "PASS11 second RELEASE kernelCloses = 1" (1 : Nat)
        snapAfterRelR.kernelCloses
    , checkEq "PASS11 second RELEASE releases = 2" (2 : Nat) snapAfterRelR.releases
    , checkEq "PASS11 second RELEASE closeFailures = 0" (0 : Nat)
        snapAfterRelR.closeFailures
    , checkEq "PASS11 second RELEASE platform closeCalls stays 1" (1 : Nat)
        obsAfterRelR.closeCalls
    , checkEq "PASS11 second RELEASE platform closeIoctls length 1" (1 : Nat)
        obsAfterRelR.closeIoctls.length
    , checkEq "PASS11 second RELEASE stats releases = 2" (2 : Nat)
        statsAfterRelR.releases
    , checkEq "PASS11 second RELEASE stats opensBacking = 2" (2 : Nat)
        statsAfterRelR.opensBacking ] ++
    checkCloseObsAt "PASS11 release" abi obsAfterRelR 0 21
  pure { name := name, cases := cases }

private def pass12RefusalCase (ctx : Pump.InterruptContext) (rig : Sp4Rig)
    (entryName : String) (uniqueLookup uniqueOpen : UInt64) (flags : UInt32)
    (expectedErrno : Fuse.Errno) (expectedDeniedDelta : Nat) :
    LeanIn.Task.Async (List CheckCase) := do
  let label := s!"PASS12 {entryName}"
  let mut cases : List CheckCase := []
  let lookupRes ← sp4Lookup rig ctx uniqueLookup 1 entryName
  let (cs, n) := sp4Take s!"{label} lookup" cases lookupRes
  cases := cs
  let beforeState ← LeanIn.Task.Async.ofIO (sp10MemState rig.state)
  let beforeStats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let beforeSnap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let beforeHandles ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let beforeInfo ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  let reply ← sp10OpenRaw rig ctx uniqueOpen n flags
  let afterState ← LeanIn.Task.Async.ofIO (sp10MemState rig.state)
  let afterStats ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rig.stats)
  let afterSnap ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rig.adapter)
  let afterObs ← LeanIn.Task.Async.ofIO (rig.platform.snapshot)
  let afterHandles ← LeanIn.Task.Async.ofIO (sp4MemHandles rig.state)
  let afterInfo ← LeanIn.Task.Async.ofIO (sp4MemHandleInfo rig.state)
  cases := cases ++
    [ checkEq s!"{label}: reply is typed {repr expectedErrno}"
        (Except.error expectedErrno : Except Fuse.Errno Fuse.Reply) reply
    , checkEq s!"{label}: Mem state unchanged" beforeState afterState
    , checkEq s!"{label}: Mem handles unchanged and zero" beforeHandles afterHandles
    , checkEq s!"{label}: Mem handles are empty"
        ([] : List Fuse.Projection.Handle) afterHandles
    , checkEq s!"{label}: Mem nextFh unchanged" beforeInfo.1 afterInfo.1
    , checkEq s!"{label}: deniedOpens delta = {expectedDeniedDelta}"
        (beforeStats.deniedOpens + expectedDeniedDelta) afterStats.deniedOpens
    , checkEq s!"{label}: platform openCalls = 0" (0 : Nat) afterObs.openCalls
    , checkEq s!"{label}: platform ioctlCalls = 0" (0 : Nat) afterObs.ioctlCalls
    , checkEq s!"{label}: platform closeCalls = 0" (0 : Nat) afterObs.closeCalls
    , checkEq s!"{label}: adapter entries stay empty"
        ([] : List Backing.Entry) afterSnap.entries
    , checkEq s!"{label}: adapter handles stay empty"
        ([] : List Backing.HandleBinding) afterSnap.handles
    , checkEq s!"{label}: adapter registerFailures stays 0" (0 : Nat)
        afterSnap.registerFailures
    , checkEq s!"{label}: adapter snapshot unchanged" beforeSnap afterSnap
    , checkEq s!"{label}: lastError unchanged none"
        (none : Option String) afterStats.lastError
    , checkEq s!"{label}: lastError equals before"
        beforeStats.lastError afterStats.lastError ]
  pure cases

private def pass12Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name := "PASS12 writable backing write-intent refusals reply exact errno without state/platform change"
  let state :=
    let s := Fuse.Mem.empty
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["b-trunc"] (.backing 6) 0o644 0 .allow (writable := true))
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["b-deny-perm"] (.backing 7) 0o644 0 (.deny .perm) (writable := true))
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["b-deny-acces"] (.backing 8) 0o644 0 (.deny .acces) (writable := true))
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["b-mode"] (.backing 9) 0o444 0 .mode (writable := true))
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["b-ro"] (.backing 10) 0o644 0 .allow (writable := false))
    s
  let rig ← LeanIn.Task.Async.ofIO (sp4Rig abi state)
  let mut cases : List CheckCase := []
  cases := cases ++ (← pass12RefusalCase ctx rig "b-trunc" 0x5211 0x5212
    (Fuse.oRDWR ||| Fuse.oTRUNC) .rofs 0)
  cases := cases ++ (← pass12RefusalCase ctx rig "b-deny-perm" 0x5213 0x5214
    Fuse.oRDWR .perm 0)
  cases := cases ++ (← pass12RefusalCase ctx rig "b-deny-acces" 0x5215 0x5216
    Fuse.oWRONLY .acces 0)
  cases := cases ++ (← pass12RefusalCase ctx rig "b-mode" 0x5217 0x5218
    Fuse.oRDWR .acces 0)
  cases := cases ++ (← pass12RefusalCase ctx rig "b-ro" 0x5219 0x521A
    Fuse.oRDWR .rofs 1)
  pure { name := name, cases := cases }

private def pass13Common (label : String) (reply : Except Fuse.Errno Fuse.Reply)
    (beforeState afterState : Fuse.Mem.State) : List CheckCase :=
  [ checkEq s!"{label}: reply is EPERM" (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.Reply)
      reply
  , checkEq s!"{label}: Mem handle list unchanged"
      beforeState.handles.handles afterState.handles.handles
  , checkEq s!"{label}: Mem nextFh monotonic +1"
      (beforeState.handles.nextFh + 1) afterState.handles.nextFh
  , checkEq s!"{label}: provider unchanged"
      beforeState.provider afterState.provider
  , checkEq s!"{label}: node bindings unchanged"
      beforeState.nodes afterState.nodes
  , checkEq s!"{label}: zero live Mem handles"
      ([] : List Fuse.Projection.Handle) afterState.handles.handles ]

private def pass13Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name :=
    "PASS13 unnegotiated and EPERM registration failures reply perm with Mem rollback and exact records"
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp10Entry ["backing-w"] (.backing 5) 0o644 0 .allow (writable := true))
  let mut cases : List CheckCase := []
  -- A: unnegotiated adapter.
  let rigA ← LeanIn.Task.Async.ofIO (sp4Rig abi state (negotiate := false))
  let lookupA ← sp4Lookup rigA ctx 0x5311 1 "backing-w"
  let (csA0, nA) := sp4Take "PASS13 A lookup backing-w" cases lookupA
  cases := csA0
  let beforeStateA ← LeanIn.Task.Async.ofIO (sp10MemState rigA.state)
  let openA ← sp10OpenRaw rigA ctx 0x5312 nA Fuse.oRDWR
  let afterStateA ← LeanIn.Task.Async.ofIO (sp10MemState rigA.state)
  let snapA ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigA.adapter)
  let obsA ← LeanIn.Task.Async.ofIO (rigA.platform.snapshot)
  let statsA ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let errorsA ← LeanIn.Task.Async.ofIO (captureErrorList rigA.errors)
  cases := cases ++ pass13Common "PASS13 A" openA beforeStateA afterStateA ++
    [ checkEq "PASS13 A platform openCalls = 0" (0 : Nat) obsA.openCalls
    , checkEq "PASS13 A platform ioctlCalls = 0" (0 : Nat) obsA.ioctlCalls
    , checkEq "PASS13 A platform closeCalls = 0" (0 : Nat) obsA.closeCalls
    , checkEq "PASS13 A adapter negotiated = false" false snapA.negotiated
    , checkEq "PASS13 A adapter registerFailures = 1" (1 : Nat) snapA.registerFailures
    , checkEq "PASS13 A adapter kernelOpens = 0" (0 : Nat) snapA.kernelOpens
    , checkEq "PASS13 A adapter kernelCloses = 0" (0 : Nat) snapA.kernelCloses
    , checkEq "PASS13 A adapter entries empty" ([] : List Backing.Entry) snapA.entries
    , checkEq "PASS13 A adapter handles empty"
        ([] : List Backing.HandleBinding) snapA.handles
    , checkEq "PASS13 A onError captured notNegotiated"
        [Backing.Error.notNegotiated] errorsA
    , checkEq "PASS13 A stats registerFailures = 1" (1 : Nat) statsA.registerFailures
    , checkEq "PASS13 A stats deniedOpens = 0" (0 : Nat) statsA.deniedOpens
    , checkEq "PASS13 A stats opensBacking = 0" (0 : Nat) statsA.opensBacking
    , checkEq "PASS13 A stats lastError exact"
        (some s!"open backing fh={beforeStateA.handles.nextFh} node={nA}: passthrough was not negotiated for this session (errno 1)")
        statsA.lastError ]
  -- B: backing-open ioctl EPERM.
  let rigB ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.error 1]))
  let lookupB ← sp4Lookup rigB ctx 0x5321 1 "backing-w"
  let (csB0, nB) := sp4Take "PASS13 B lookup backing-w" cases lookupB
  cases := csB0
  let beforeStateB ← LeanIn.Task.Async.ofIO (sp10MemState rigB.state)
  let openB ← sp10OpenRaw rigB ctx 0x5322 nB Fuse.oRDWR
  let afterStateB ← LeanIn.Task.Async.ofIO (sp10MemState rigB.state)
  let snapB ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigB.adapter)
  let obsB ← LeanIn.Task.Async.ofIO (rigB.platform.snapshot)
  let statsB ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigB.stats)
  let errorsB ← LeanIn.Task.Async.ofIO (captureErrorList rigB.errors)
  cases := cases ++ pass13Common "PASS13 B" openB beforeStateB afterStateB ++
    [ checkEq "PASS13 B platform openCalls = 1" (1 : Nat) obsB.openCalls
    , checkEq "PASS13 B platform openKeys = [5]" [5] obsB.openKeys
    , checkEq "PASS13 B platform openIoctls length 1" (1 : Nat)
        obsB.openIoctls.length
    , checkEq "PASS13 B platform closeCalls = 1" (1 : Nat) obsB.closeCalls
    , checkEq "PASS13 B platform closedFds = [101]" [101] obsB.closedFds
    , checkEq "PASS13 B platform closeIoctls empty" (0 : Nat)
        obsB.closeIoctls.length
    , checkEq "PASS13 B platform ioctlCalls = 1" (1 : Nat) obsB.ioctlCalls
    , checkEq "PASS13 B adapter registerFailures = 1" (1 : Nat) snapB.registerFailures
    , checkEq "PASS13 B adapter kernelOpens = 0" (0 : Nat) snapB.kernelOpens
    , checkEq "PASS13 B adapter kernelCloses = 0" (0 : Nat) snapB.kernelCloses
    , checkEq "PASS13 B adapter closeFailures = 0" (0 : Nat) snapB.closeFailures
    , checkEq "PASS13 B adapter entries empty" ([] : List Backing.Entry) snapB.entries
    , checkEq "PASS13 B adapter handles empty"
        ([] : List Backing.HandleBinding) snapB.handles
    , checkEq "PASS13 B onError captured registerFailed 5 1 none"
        [Backing.Error.registerFailed 5 1 none] errorsB
    , checkEq "PASS13 B stats registerFailures = 1" (1 : Nat) statsB.registerFailures
    , checkEq "PASS13 B stats deniedOpens = 0" (0 : Nat) statsB.deniedOpens
    , checkEq "PASS13 B stats opensBacking = 0" (0 : Nat) statsB.opensBacking
    , checkEq "PASS13 B stats lastError exact"
        (some s!"open backing fh={beforeStateB.handles.nextFh} node={nB}: registering backing file for logical id 5 failed: errno 1 (errno 1)")
        statsB.lastError ] ++
    checkOpenObsAt "PASS13 B" abi obsB 0 101
  -- C: backing-file open EPERM.
  let rigC ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state (openScript := [.error 1]))
  let lookupC ← sp4Lookup rigC ctx 0x5331 1 "backing-w"
  let (csC0, nC) := sp4Take "PASS13 C lookup backing-w" cases lookupC
  cases := csC0
  let beforeStateC ← LeanIn.Task.Async.ofIO (sp10MemState rigC.state)
  let openC ← sp10OpenRaw rigC ctx 0x5332 nC Fuse.oRDWR
  let afterStateC ← LeanIn.Task.Async.ofIO (sp10MemState rigC.state)
  let snapC ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigC.adapter)
  let obsC ← LeanIn.Task.Async.ofIO (rigC.platform.snapshot)
  let statsC ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigC.stats)
  let errorsC ← LeanIn.Task.Async.ofIO (captureErrorList rigC.errors)
  cases := cases ++ pass13Common "PASS13 C" openC beforeStateC afterStateC ++
    [ checkEq "PASS13 C platform openCalls = 1" (1 : Nat) obsC.openCalls
    , checkEq "PASS13 C platform openKeys = [5]" [5] obsC.openKeys
    , checkEq "PASS13 C platform openIoctls empty" (0 : Nat)
        obsC.openIoctls.length
    , checkEq "PASS13 C platform closeCalls = 0" (0 : Nat) obsC.closeCalls
    , checkEq "PASS13 C platform ioctlCalls = 0" (0 : Nat) obsC.ioctlCalls
    , checkEq "PASS13 C adapter registerFailures = 1" (1 : Nat) snapC.registerFailures
    , checkEq "PASS13 C adapter kernelOpens = 0" (0 : Nat) snapC.kernelOpens
    , checkEq "PASS13 C adapter kernelCloses = 0" (0 : Nat) snapC.kernelCloses
    , checkEq "PASS13 C adapter closeFailures = 0" (0 : Nat) snapC.closeFailures
    , checkEq "PASS13 C adapter entries empty" ([] : List Backing.Entry) snapC.entries
    , checkEq "PASS13 C adapter handles empty"
        ([] : List Backing.HandleBinding) snapC.handles
    , checkEq "PASS13 C onError captured openBackingFailed 5 1"
        [Backing.Error.openBackingFailed 5 1] errorsC
    , checkEq "PASS13 C stats registerFailures = 1" (1 : Nat) statsC.registerFailures
    , checkEq "PASS13 C stats deniedOpens = 0" (0 : Nat) statsC.deniedOpens
    , checkEq "PASS13 C stats opensBacking = 0" (0 : Nat) statsC.opensBacking
    , checkEq "PASS13 C stats lastError exact"
        (some s!"open backing fh={beforeStateC.handles.nextFh} node={nC}: opening backing file for logical id 5 failed: errno 1 (errno 1)")
        statsC.lastError ]
  pure { name := name, cases := cases }

private def sp14DeltaCheck (label : String) (before after : Passthrough.Stats) :
    CheckCase :=
  checkEq s!"{label}: metadataRequests delta 0"
    before.metadataRequests after.metadataRequests

private def pass14Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name :=
    "PASS14 writable virtual userspace delegation and backing passthrough WRITE ENOSYS"
  let mut cases : List CheckCase := []
  -- Part A: writable virtual file and directory.
  let stateA :=
    let s := Fuse.Mem.empty
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["wfile"] (.virtual { version := 1, data := "hello".toUTF8 })
        0o644 5 .allow (writable := true))
    let s := Fuse.Mem.putBaseEntry s
      (sp10Entry ["wdir"] .directory 0o755 0 .mode (writable := true))
    s
  let rigA ← LeanIn.Task.Async.ofIO (sp4Rig abi stateA)
  let lookupDir ← sp4Lookup rigA ctx 0x6011 1 "wdir"
  let (csA0, nDir) := sp4Take "PASS14 part A lookup wdir" cases lookupDir
  cases := csA0
  let lookupFile ← sp4Lookup rigA ctx 0x6012 1 "wfile"
  let (csA1, nFile) := sp4Take "PASS14 part A lookup wfile" cases lookupFile
  cases := csA1
  let openFStatsBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let openFRaw ← sp10OpenRaw rigA ctx 0x6013 nFile Fuse.oRDWR
  let openFStatsAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let (csA2, outF) := sp4Take "PASS14 part A write-intent open wfile" cases
    (parseOpenReply openFRaw)
  cases := csA2
  let handlesAfterOpenF ← LeanIn.Task.Async.ofIO (sp4MemHandles rigA.state)
  let obsAfterOpenF ← LeanIn.Task.Async.ofIO (rigA.platform.snapshot)
  let payloadOk :=
    match handlesAfterOpenF.find? (fun h => h.fh == outF.fh) with
    | some h => h.payload == Fuse.Projection.HandlePayload.writableVirtual false
    | none => false
  cases := cases ++
    [ checkEq "PASS14 part A virtual OPEN openFlags = 0" (0 : UInt32) outF.openFlags
    , checkEq "PASS14 part A virtual OPEN backingId = 0"
        (0 : Int32) outF.backingId
    , checkCond "PASS14 part A OPEN handle payload is writableVirtual false"
        payloadOk s!"handles {repr handlesAfterOpenF}"
    , checkEq "PASS14 part A opensVirtual = 1 after first OPEN"
        (1 : Nat) openFStatsAfter.opensVirtual
    , sp14DeltaCheck "PASS14 part A virtual OPEN" openFStatsBefore openFStatsAfter
    , checkEq "PASS14 part A OPEN makes no platform calls"
        (0 : Nat) (obsAfterOpenF.openCalls + obsAfterOpenF.ioctlCalls +
          obsAfterOpenF.closeCalls) ]
  -- WRITE 1: "XYZ" at offset 1 -> "hXYZo".
  let w1Before ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let w1Reply ← rigA.handler.handle
    (mkRequest 0x6014 nFile
      (.write { fh := outF.fh, offset := 1, size := 3, writeFlags := 0,
                lockOwner := 0, flags := 0, padding := 0 } "XYZ".toUTF8)) ctx
  let w1After ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkEq "PASS14 part A WRITE reply exact"
        (Except.ok (Fuse.Reply.write { size := 3, padding := 0 }) :
          Except Fuse.Errno Fuse.Reply) w1Reply
    , sp14DeltaCheck "PASS14 part A WRITE" w1Before w1After ]
  let r1Before ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let r1Res ← sp4ReadAt rigA ctx 0x6015 nFile outF.fh 0 8
  let (csA3, bytes1) := sp4Take "PASS14 part A READ after WRITE" cases r1Res
  cases := csA3
  let r1After ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkByteEq "PASS14 part A READ returns hXYZo" "hXYZo".toUTF8 bytes1
    , sp14DeltaCheck "PASS14 part A READ" r1Before r1After ]
  -- SETATTR truncate to size 2 -> "hX".
  let saBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let setattrReply ← rigA.handler.handle
    (mkRequest 0x6016 nFile
      (.setattr
        { valid := Fuse.fattrSize ||| Fuse.fattrFh
          padding := 0
          fh := outF.fh
          size := 2
          lockOwner := 0
          atime := 0
          mtime := 0
          ctime := 0
          atimensec := 0
          mtimensec := 0
          ctimensec := 0
          mode := 0
          unused4 := 0
          uid := 0
          gid := 0
          unused5 := 0 })) ctx
  let saAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let (csA4, attrOut) := sp4Take "PASS14 part A SETATTR truncate" cases
    (parseAttrReply setattrReply)
  cases := csA4
  cases := cases ++
    [ checkEq "PASS14 part A SETATTR reply attr.size = 2"
        (2 : UInt64) attrOut.attr.size
    , sp14DeltaCheck "PASS14 part A SETATTR" saBefore saAfter ]
  let r2Before ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let r2Res ← sp4ReadAt rigA ctx 0x6017 nFile outF.fh 0 8
  let (csA5, bytes2) := sp4Take "PASS14 part A READ after SETATTR" cases r2Res
  cases := csA5
  let r2After ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkByteEq "PASS14 part A READ returns hX" "hX".toUTF8 bytes2
    , sp14DeltaCheck "PASS14 part A READ after SETATTR" r2Before r2After ]
  -- CREATE new.txt on wdir.
  let crBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let createReply ← rigA.handler.handle
    (mkRequest 0x6018 nDir
      (.create { flags := Fuse.oRDWR ||| Fuse.oCREAT, mode := 0o644,
                 umask := 0, openFlags := 0 } "new.txt".toUTF8)) ctx
  let crAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let (csA6, created) := sp4Take "PASS14 part A CREATE new.txt" cases
    (parseCreateReply createReply)
  cases := csA6
  let entryOut := created.1
  let outC := created.2
  cases := cases ++
    [ checkEq "PASS14 part A CREATE entry mode bits = 0o644"
        (0o644 : UInt32) (entryOut.attr.mode &&& 0xFFF)
    , checkEq "PASS14 part A CREATE entry uid = 1000"
        (1000 : UInt32) entryOut.attr.uid
    , checkEq "PASS14 part A CREATE entry gid = 1000"
        (1000 : UInt32) entryOut.attr.gid
    , checkEq "PASS14 part A CREATE entry size = 0"
        (0 : UInt64) entryOut.attr.size
    , checkEq "PASS14 part A CREATE openFlags = 0" (0 : UInt32) outC.openFlags
    , checkEq "PASS14 part A CREATE backingId = 0" (0 : Int32) outC.backingId
    , checkCond "PASS14 part A CREATE nodeid nonzero" (entryOut.nodeid != 0)
        s!"nodeid {entryOut.nodeid}"
    , sp14DeltaCheck "PASS14 part A CREATE" crBefore crAfter
    , checkEq "PASS14 part A opensVirtual remains 1 after CREATE"
        (1 : Nat) crAfter.opensVirtual ]
  let cwBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let cwReply ← rigA.handler.handle
    (mkRequest 0x6019 entryOut.nodeid
      (.write { fh := outC.fh, offset := 0, size := 3, writeFlags := 0,
                lockOwner := 0, flags := 0, padding := 0 } "abc".toUTF8)) ctx
  let cwAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkEq "PASS14 part A CREATE WRITE reply exact"
        (Except.ok (Fuse.Reply.write { size := 3, padding := 0 }) :
          Except Fuse.Errno Fuse.Reply) cwReply
    , sp14DeltaCheck "PASS14 part A CREATE WRITE" cwBefore cwAfter ]
  let crReadBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let crReadRes ← sp4ReadAt rigA ctx 0x601A entryOut.nodeid outC.fh 0 8
  let (csA7, bytes3) := sp4Take "PASS14 part A READ created file" cases crReadRes
  cases := csA7
  let crReadAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkByteEq "PASS14 part A created READ returns abc" "abc".toUTF8 bytes3
    , sp14DeltaCheck "PASS14 part A READ created" crReadBefore crReadAfter ]
  -- MKDIR sub.
  let mdBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let mkdirReply ← rigA.handler.handle
    (mkRequest 0x601B nDir (.mkdir { mode := 0o755, umask := 0 } "sub".toUTF8)) ctx
  let mdAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let (csA8, mkdirEntry) := sp4Take "PASS14 part A MKDIR sub" cases
    (parseEntryReply mkdirReply)
  cases := csA8
  let lookupSub ← sp4Lookup rigA ctx 0x601C nDir "sub"
  let (csA9, subNode) := sp4Take "PASS14 part A lookup sub" cases lookupSub
  cases := csA9
  cases := cases ++
    [ checkCond "PASS14 part A MKDIR nodeid nonzero" (mkdirEntry.nodeid != 0)
        s!"nodeid {mkdirEntry.nodeid}"
    , checkEq "PASS14 part A lookup sub binds to MKDIR nodeid"
        mkdirEntry.nodeid subNode
    , sp14DeltaCheck "PASS14 part A MKDIR" mdBefore mdAfter ]
  -- RENAME new.txt -> renamed.txt.
  let rnBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let renameReply ← rigA.handler.handle
    (mkRequest 0x601D nDir
      (.rename { newdir := nDir } "new.txt".toUTF8 "renamed.txt".toUTF8)) ctx
  let rnAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let renameLookup ← sp4Lookup rigA ctx 0x601E nDir "renamed.txt"
  let (csA10, _renamedNode) := sp4Take "PASS14 part A lookup renamed.txt" cases
    renameLookup
  cases := csA10
  let oldLookup ← rigA.handler.handle
    (mkRequest 0x601F nDir (.lookup "new.txt".toUTF8)) ctx
  cases := cases ++
    [ checkEq "PASS14 part A RENAME reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) renameReply
    , checkEq "PASS14 part A lookup new.txt returns noent"
        (Except.error Fuse.Errno.noent : Except Fuse.Errno Fuse.Reply) oldLookup
    , sp14DeltaCheck "PASS14 part A RENAME" rnBefore rnAfter ]
  -- UNLINK renamed.txt.
  let ulBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let unlinkReply ← rigA.handler.handle
    (mkRequest 0x6020 nDir (.unlink "renamed.txt".toUTF8)) ctx
  let ulAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let goneLookup ← rigA.handler.handle
    (mkRequest 0x6021 nDir (.lookup "renamed.txt".toUTF8)) ctx
  cases := cases ++
    [ checkEq "PASS14 part A UNLINK reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) unlinkReply
    , checkEq "PASS14 part A lookup unlinked name returns noent"
        (Except.error Fuse.Errno.noent : Except Fuse.Errno Fuse.Reply) goneLookup
    , sp14DeltaCheck "PASS14 part A UNLINK" ulBefore ulAfter ]
  -- RMDIR sub.
  let rdBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let rmdirReply ← rigA.handler.handle
    (mkRequest 0x6022 nDir (.rmdir "sub".toUTF8)) ctx
  let rdAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let subGone ← rigA.handler.handle
    (mkRequest 0x6023 nDir (.lookup "sub".toUTF8)) ctx
  cases := cases ++
    [ checkEq "PASS14 part A RMDIR reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) rmdirReply
    , checkEq "PASS14 part A lookup rmdir name returns noent"
        (Except.error Fuse.Errno.noent : Except Fuse.Errno Fuse.Reply) subGone
    , sp14DeltaCheck "PASS14 part A RMDIR" rdBefore rdAfter ]
  -- FLUSH, FSYNC, RELEASE on the original handle.
  let flBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let flushReply ← rigA.handler.handle
    (mkRequest 0x6024 nFile
      (.flush { fh := outF.fh, unused := 0, padding := 0, lockOwner := 0 })) ctx
  let flAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkEq "PASS14 part A FLUSH reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) flushReply
    , sp14DeltaCheck "PASS14 part A FLUSH" flBefore flAfter ]
  let fsBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let fsyncReply ← rigA.handler.handle
    (mkRequest 0x6025 nFile
      (.fsync { fh := outF.fh, fsyncFlags := 0, padding := 0 })) ctx
  let fsAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  cases := cases ++
    [ checkEq "PASS14 part A FSYNC reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) fsyncReply
    , sp14DeltaCheck "PASS14 part A FSYNC" fsBefore fsAfter ]
  let rlBefore ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let releaseReply ← rigA.handler.handle
    (mkRequest 0x6026 nFile
      (.release { fh := outF.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let rlAfter ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigA.stats)
  let snapAEnd ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigA.adapter)
  let obsAEnd ← LeanIn.Task.Async.ofIO (rigA.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS14 part A RELEASE reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) releaseReply
    , sp14DeltaCheck "PASS14 part A RELEASE" rlBefore rlAfter
    , checkEq "PASS14 part A readsVirtual = 3" (3 : Nat) rlAfter.readsVirtual
    , checkEq "PASS14 part A opensVirtual = 1" (1 : Nat) rlAfter.opensVirtual
    , checkEq "PASS14 part A releases = 1" (1 : Nat) rlAfter.releases
    , checkEq "PASS14 part A deniedOpens = 0" (0 : Nat) rlAfter.deniedOpens
    , checkEq "PASS14 part A no platform open calls" (0 : Nat) obsAEnd.openCalls
    , checkEq "PASS14 part A no platform ioctl calls" (0 : Nat) obsAEnd.ioctlCalls
    , checkEq "PASS14 part A no platform close calls" (0 : Nat) obsAEnd.closeCalls
    , checkEq "PASS14 part A adapter entries empty"
        ([] : List Backing.Entry) snapAEnd.entries
    , checkEq "PASS14 part A adapter handles empty"
        ([] : List Backing.HandleBinding) snapAEnd.handles
    , checkEq "PASS14 part A adapter kernelOpens = 0" (0 : Nat) snapAEnd.kernelOpens
    , checkEq "PASS14 part A adapter registerFailures = 0" (0 : Nat)
        snapAEnd.registerFailures ]
  -- Part B: backing passthrough handle WRITE is ENOSYS with no fallback.
  let stateB := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp10Entry ["b-w"] (.backing 5) 0o644 0 .allow (writable := true))
  let rigB ← LeanIn.Task.Async.ofIO
    (sp4Rig abi stateB
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21])
      (closeIoctlScript := [.ok 0]))
  let lookupB ← sp4Lookup rigB ctx 0x6111 1 "b-w"
  let (csB0, nB) := sp4Take "PASS14 part B lookup b-w" cases lookupB
  cases := csB0
  let openB ← sp10OpenRaw rigB ctx 0x6112 nB Fuse.oRDWR
  let (csB1, outB) := sp4Take "PASS14 part B write-intent open b-w" cases
    (parseOpenReply openB)
  cases := csB1
  let snapAfterOpenB ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigB.adapter)
  cases := cases ++
    [ checkEq "PASS14 part B openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough outB.openFlags
    , checkEq "PASS14 part B backingId equals kernel id 21"
        (Int32.ofUInt32 21) outB.backingId
    , checkEq "PASS14 part B adapter entry binds node, logical id, kernel id, refs"
        ([{ nodeId := nB, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snapAfterOpenB.entries ]
  let stateBeforeW ← LeanIn.Task.Async.ofIO (sp10MemState rigB.state)
  let statsBeforeW ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigB.stats)
  let writeBRes ← rigB.handler.handle
    (mkRequest 0x6113 nB
      (.write { fh := outB.fh, offset := 0, size := 3, writeFlags := 0,
                lockOwner := 0, flags := 0, padding := 0 } "abc".toUTF8)) ctx
  let stateAfterW ← LeanIn.Task.Async.ofIO (sp10MemState rigB.state)
  let statsAfterW ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigB.stats)
  let snapAfterW ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigB.adapter)
  let obsAfterW ← LeanIn.Task.Async.ofIO (rigB.platform.snapshot)
  cases := cases ++
    [ checkEq "PASS14 part B WRITE on passthrough handle returns ENOSYS"
        (Except.error Fuse.Errno.nosys : Except Fuse.Errno Fuse.Reply) writeBRes
    , checkEq "PASS14 part B WRITE leaves Mem state unchanged"
        stateBeforeW stateAfterW
    , checkEq "PASS14 part B WRITE adds no metadataRequests"
        statsBeforeW.metadataRequests statsAfterW.metadataRequests
    , checkEq "PASS14 part B stats opensBacking = 1"
        (1 : Nat) statsAfterW.opensBacking
    , checkEq "PASS14 part B stats deniedOpens = 0"
        (0 : Nat) statsAfterW.deniedOpens
    , checkEq "PASS14 part B stats readsBacking = 0"
        (0 : Nat) statsAfterW.readsBacking
    , checkEq "PASS14 part B platform openCalls = 1"
        (1 : Nat) obsAfterW.openCalls
    , checkEq "PASS14 part B platform openIoctls length 1"
        (1 : Nat) obsAfterW.openIoctls.length
    , checkEq "PASS14 part B platform closeCalls = 1"
        (1 : Nat) obsAfterW.closeCalls
    , checkEq "PASS14 part B platform closedFds = [101]"
        [101] obsAfterW.closedFds
    , checkEq "PASS14 part B platform closeIoctls empty"
        (0 : Nat) obsAfterW.closeIoctls.length
    , checkEq "PASS14 part B platform ioctlCalls = 1"
        (1 : Nat) obsAfterW.ioctlCalls
    , checkEq "PASS14 part B adapter entry still bound"
        ([{ nodeId := nB, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snapAfterW.entries
    , checkEq "PASS14 part B adapter handle still bound"
        ([{ fh := outB.fh, nodeId := nB, logicalId := 5, kernelBackingId := 21 }] :
          List Backing.HandleBinding) snapAfterW.handles
    , checkEq "PASS14 part B adapter kernelOpens = 1"
        (1 : Nat) snapAfterW.kernelOpens
    , checkEq "PASS14 part B adapter kernelCloses = 0"
        (0 : Nat) snapAfterW.kernelCloses
    , checkEq "PASS14 part B adapter registerFailures = 0"
        (0 : Nat) snapAfterW.registerFailures ]
  pure { name := name, cases := cases }

private def pass15Group (ctx : Pump.InterruptContext) (abi : Shim.Abi) :
    LeanIn.Task.Async CheckGroup := do
  let name :=
    "PASS15 blocking runner preserves writable backing grant and EPERM rollback records"
  let state := Fuse.Mem.putBaseEntry Fuse.Mem.empty
    (sp10Entry ["backing-w"] (.backing 5) 0o644 0 .allow (writable := true))
  let mut cases : List CheckCase := []
  let runner ← LeanIn.Task.Async.ofIO (Pump.BlockingRunner.new 1)
  -- Success rig.
  let rigOk ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.ok 21])
      (closeIoctlScript := [.ok 0])
      (blocking := some runner))
  let lookupOk ← sp4Lookup rigOk ctx 0x6211 1 "backing-w"
  let (csOk0, nOk) := sp4Take "PASS15 success lookup backing-w" cases lookupOk
  cases := csOk0
  let openOkRaw ← sp10OpenRaw rigOk ctx 0x6212 nOk Fuse.oRDWR
  let (csOk1, outOk) := sp4Take "PASS15 success open backing-w" cases
    (parseOpenReply openOkRaw)
  cases := csOk1
  let handlesOk ← LeanIn.Task.Async.ofIO (sp4MemHandles rigOk.state)
  let snapOk ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigOk.adapter)
  let obsOk ← LeanIn.Task.Async.ofIO (rigOk.platform.snapshot)
  let statsOk ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigOk.stats)
  cases := cases ++
    [ checkEq "PASS15 success openFlags equals abi.fopenPassthrough"
        abi.fopenPassthrough outOk.openFlags
    , checkEq "PASS15 success backingId equals kernel id 21"
        (Int32.ofUInt32 21) outOk.backingId
    , checkEq "PASS15 success Mem handle bound to fh, node, passthrough 5"
        ([{ fh := outOk.fh, nodeId := nOk, payload := .passthrough 5 }] :
          List Fuse.Projection.Handle) handlesOk
    , checkEq "PASS15 success adapter entry binds node, logical id, kernel id, refs"
        ([{ nodeId := nOk, logicalId := 5, kernelBackingId := 21, refs := 1 }] :
          List Backing.Entry) snapOk.entries
    , checkEq "PASS15 success adapter handle binds fh"
        ([{ fh := outOk.fh, nodeId := nOk, logicalId := 5, kernelBackingId := 21 }] :
          List Backing.HandleBinding) snapOk.handles
    , checkEq "PASS15 success adapter kernelOpens = 1" (1 : Nat) snapOk.kernelOpens
    , checkEq "PASS15 success adapter registerFailures = 0" (0 : Nat)
        snapOk.registerFailures
    , checkEq "PASS15 success platform openCalls = 1" (1 : Nat) obsOk.openCalls
    , checkEq "PASS15 success platform openKeys = [5]" [5] obsOk.openKeys
    , checkEq "PASS15 success platform openIoctls length 1" (1 : Nat)
        obsOk.openIoctls.length
    , checkEq "PASS15 success platform closeCalls = 1" (1 : Nat) obsOk.closeCalls
    , checkEq "PASS15 success platform closedFds = [101]" [101] obsOk.closedFds
    , checkEq "PASS15 success stats opensBacking = 1" (1 : Nat) statsOk.opensBacking
    , checkEq "PASS15 success stats deniedOpens = 0" (0 : Nat) statsOk.deniedOpens
    , checkEq "PASS15 success stats readsBacking = 0" (0 : Nat) statsOk.readsBacking ] ++
    checkOpenObsAt "PASS15 success" abi obsOk 0 101
  let relOk ← rigOk.handler.handle
    (mkRequest 0x6213 nOk
      (.release { fh := outOk.fh, flags := 0, releaseFlags := 0, lockOwner := 0 })) ctx
  let snapOkRel ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigOk.adapter)
  let obsOkRel ← LeanIn.Task.Async.ofIO (rigOk.platform.snapshot)
  let statsOkRel ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigOk.stats)
  cases := cases ++
    [ checkEq "PASS15 success RELEASE reply exact"
        (Except.ok Fuse.Reply.empty : Except Fuse.Errno Fuse.Reply) relOk
    , checkEq "PASS15 success RELEASE clears adapter entries"
        ([] : List Backing.Entry) snapOkRel.entries
    , checkEq "PASS15 success RELEASE clears adapter handles"
        ([] : List Backing.HandleBinding) snapOkRel.handles
    , checkEq "PASS15 success RELEASE kernelCloses = 1" (1 : Nat)
        snapOkRel.kernelCloses
    , checkEq "PASS15 success RELEASE releases = 1" (1 : Nat)
        snapOkRel.releases
    , checkEq "PASS15 success RELEASE closeIoctls length 1" (1 : Nat)
        obsOkRel.closeIoctls.length
    , checkEq "PASS15 success RELEASE stats releases = 1" (1 : Nat)
        statsOkRel.releases ] ++
    checkCloseObsAt "PASS15 success release" abi obsOkRel 0 21
  -- EPERM rig.
  let rigErr ← LeanIn.Task.Async.ofIO
    (sp4Rig abi state
      (openScript := [.ok 101])
      (closeScript := [.ok ()])
      (openIoctlScript := [.error 1])
      (blocking := some runner))
  let lookupErr ← sp4Lookup rigErr ctx 0x6221 1 "backing-w"
  let (csErr0, nErr) := sp4Take "PASS15 EPERM lookup backing-w" cases lookupErr
  cases := csErr0
  let beforeHandlesErr ← LeanIn.Task.Async.ofIO (sp4MemHandles rigErr.state)
  let beforeStateErr ← LeanIn.Task.Async.ofIO (sp10MemState rigErr.state)
  let openErr ← sp10OpenRaw rigErr ctx 0x6222 nErr Fuse.oRDWR
  let handlesAfterErr ← LeanIn.Task.Async.ofIO (sp4MemHandles rigErr.state)
  let afterStateErr ← LeanIn.Task.Async.ofIO (sp10MemState rigErr.state)
  let snapErr ← LeanIn.Task.Async.ofIO (Backing.Adapter.snapshot rigErr.adapter)
  let obsErr ← LeanIn.Task.Async.ofIO (rigErr.platform.snapshot)
  let statsErr ← LeanIn.Task.Async.ofIO (Passthrough.StatsCell.snapshot rigErr.stats)
  let errorsErr ← LeanIn.Task.Async.ofIO (captureErrorList rigErr.errors)
  LeanIn.Task.Async.ofIO (Pump.BlockingRunner.shutdown runner)
  cases := cases ++
    [ checkEq "PASS15 EPERM reply is perm"
        (Except.error Fuse.Errno.perm : Except Fuse.Errno Fuse.Reply) openErr
    , checkEq "PASS15 EPERM Mem handle list unchanged"
        beforeHandlesErr handlesAfterErr
    , checkEq "PASS15 EPERM Mem nextFh monotonic +1"
        (beforeStateErr.handles.nextFh + 1) afterStateErr.handles.nextFh
    , checkEq "PASS15 EPERM adapter registerFailures = 1" (1 : Nat)
        snapErr.registerFailures
    , checkEq "PASS15 EPERM adapter kernelOpens = 0" (0 : Nat) snapErr.kernelOpens
    , checkEq "PASS15 EPERM adapter kernelCloses = 0" (0 : Nat)
        snapErr.kernelCloses
    , checkEq "PASS15 EPERM adapter entries empty"
        ([] : List Backing.Entry) snapErr.entries
    , checkEq "PASS15 EPERM adapter handles empty"
        ([] : List Backing.HandleBinding) snapErr.handles
    , checkEq "PASS15 EPERM onError captured registerFailed 5 1 none"
        [Backing.Error.registerFailed 5 1 none] errorsErr
    , checkEq "PASS15 EPERM platform openCalls = 1" (1 : Nat) obsErr.openCalls
    , checkEq "PASS15 EPERM platform openKeys = [5]" [5] obsErr.openKeys
    , checkEq "PASS15 EPERM platform openIoctls length 1" (1 : Nat)
        obsErr.openIoctls.length
    , checkEq "PASS15 EPERM platform closeCalls = 1" (1 : Nat) obsErr.closeCalls
    , checkEq "PASS15 EPERM platform closedFds = [101]" [101] obsErr.closedFds
    , checkEq "PASS15 EPERM platform closeIoctls empty" (0 : Nat)
        obsErr.closeIoctls.length
    , checkEq "PASS15 EPERM stats registerFailures = 1" (1 : Nat)
        statsErr.registerFailures
    , checkEq "PASS15 EPERM stats deniedOpens = 0" (0 : Nat) statsErr.deniedOpens
    , checkEq "PASS15 EPERM stats opensBacking = 0" (0 : Nat) statsErr.opensBacking
    , checkEq "PASS15 EPERM stats lastError exact"
        (some s!"open backing fh={beforeStateErr.handles.nextFh} node={nErr}: registering backing file for logical id 5 failed: errno 1 (errno 1)")
        statsErr.lastError ] ++
    checkOpenObsAt "PASS15 EPERM" abi obsErr 0 101
  pure { name := name, cases := cases }

private def pass16ReadSource? (paths : List String) : IO (Option String) := do
  let rec go : List String → IO (Option String)
    | [] => pure none
    | path :: rest => do
      try
        pure (some (← IO.FS.readFile path))
      catch _ => go rest
  go paths

private def pass16TokenCase (label token text : String) : CheckCase :=
  if text.contains token then
    okCase label
  else
    failCase label s!"literal token {repr token} not found"

private def pass16GroupIO : IO CheckGroup := do
  let name :=
    "PASS16 additive writable-path Stats fields declared with zero defaults and incremented"
  match ← pass16ReadSource? ["LeanInFuseDevice/Passthrough.lean",
                              "packages/leanin-fuse-device/LeanInFuseDevice/Passthrough.lean"] with
  | none =>
      pure { name := name,
             cases := [failCase "PASS16 read Passthrough.lean"
               "source file not found at either path"] }
  | some source =>
      let declTokens : List String :=
        [ "opensBackingWritable : Nat := 0"
        , "writeRequests : Nat := 0"
        , "userspaceWrites : Nat := 0"
        , "backingWriteRefusals : Nat := 0" ]
      let useTokens : List String :=
        [ "opensBackingWritable :="
        , "writeRequests :="
        , "userspaceWrites :="
        , "backingWriteRefusals :=" ]
      let preservedTokens : List String :=
        [ "opensBacking : Nat := 0"
        , "readsBacking : Nat := 0"
        , "metadataRequests : Nat := 0"
        , "deniedOpens : Nat := 0"
        , "structure Stats" ]
      let control := String.intercalate "\n" (declTokens ++ useTokens ++ preservedTokens)
      let mut cases : List CheckCase := []
      for tok in declTokens do
        cases := cases ++
          [ pass16TokenCase s!"PASS16 final source declares {tok}" tok source
          , pass16TokenCase s!"PASS16 control string matches {tok}" tok control ]
      for tok in useTokens do
        cases := cases ++
          [ pass16TokenCase s!"PASS16 final source updates {tok}" tok source
          , pass16TokenCase s!"PASS16 control string matches {tok}" tok control ]
      for tok in preservedTokens do
        cases := cases ++
          [ pass16TokenCase s!"PASS16 final source preserves {tok}" tok source ]
      pure { name := name, cases := cases }

private def pass10To16Groups : LeanIn.Task.Async (List CheckGroup) := do
  let a ← LeanIn.Task.Async.ofIO Shim.abi
  let ctx? ← captureInterruptContext
  let g16 ← LeanIn.Task.Async.ofIO pass16GroupIO
  match ctx? with
  | none =>
      let missing (label : String) : CheckGroup :=
        { name := label,
          cases := [failCase s!"{label} obtain handler context"
            "no request reached the capturing handler"] }
      pure
        [ missing "PASS10 write-intent OPEN on writable backing registers kernel id, replies passthrough, RELEASE closes"
        , missing "PASS11 read-intent and write-intent opens on writable backing share kernel id and close on last RELEASE"
        , missing "PASS12 writable backing write-intent refusals reply exact errno without state/platform change"
        , missing "PASS13 unnegotiated and EPERM registration failures reply perm with Mem rollback and exact records"
        , missing "PASS14 writable virtual userspace delegation and backing passthrough WRITE ENOSYS"
        , missing "PASS15 blocking runner preserves writable backing grant and EPERM rollback records"
        , g16 ]
  | some ctx =>
      let g10 ← pass10Group ctx a
      let g11 ← pass11Group ctx a
      let g12 ← pass12Group ctx a
      let g13 ← pass13Group ctx a
      let g14 ← pass14Group ctx a
      let g15 ← pass15Group ctx a
      pure [g10, g11, g12, g13, g14, g15, g16]

-- Main ----------------------------------------------------------------------------------------

private def allGroups (sharedRoute : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async (List CheckGroup) := do
  let pass3 ← LeanIn.Task.Async.ofIO pass3GroupIO
  let pass8 ← pass8Group
  let pass1 ← LeanIn.Task.Async.ofIO pass1GroupIO
  let pass2 ← LeanIn.Task.Async.ofIO pass2GroupIO
  let pass4 ← pass4Group
  let pass9 ← pass9Group sharedRoute
  let pass23 ← pass23Group sharedRoute
  let pass24 ← pass24Group sharedRoute
  let c4 ← pass10To16Groups
  pure ([pass3, pass8, pass1, pass2, pass4, pass9] ++ c4 ++ [pass23, pass24])

def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let outcome : Except String (List CheckGroup) ←
    try
      let sharedRoute := LeanIn.Runtime.sharedPush e
      let (_, groups) ← LeanIn.Runtime.runCarriersWait e 3 (allGroups sharedRoute)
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
