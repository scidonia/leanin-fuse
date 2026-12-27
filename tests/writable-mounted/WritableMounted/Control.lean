import Fuse.Provider
import LeanIn.Task.Error
import LeanInFuseDevice.Pump
import WritableProjection
import WritableMounted.Fixture

/-!
# `WritableMounted.Control`

The asynchronous server control channel. A client writes one command line to the control file
named on the server command line and then issues a `lookup` of a unique magic name
`.control-apply-<seq>` in the mount root; the thin request handler intercepts that lookup, reads
the control file on the `Pump.BlockingRunner` blocking pool, applies exactly one command through
the public `WritableProjection.Service` setup operations awaited on the pump runtime, emits
`CONTROL seq=<n> status=ok|error detail=<token>` to the report, and replies `ENOENT`.

Commands run as `LeanIn.Task.Async` computations awaited by the mounted handler on the pump
runtime; no separate executor or carrier set is created. Fixture metadata record writes run on
the injected blocking runner.

## Control file grammar

One non-empty line per control file, tokens separated by spaces. `<path>` is a component path
with `/` separators; the root path is written `/`. The triggering lookup request's header supplies
the `UserScope` for scope-dependent commands.

* `policy-allow <path>` — `Service.putPolicy <path> .allow`.
* `policy-deny <path> <errno>` — `Service.putPolicy <path> (.deny <errno>)`, where `<errno>` is
  one of `perm`, `noent`, `io`, `badf`, `again`, `nomem`, `acces`, `exist`, `notdir`, `isdir`,
  `inval`, `rofs`, `nametoolong`, `nosys`, `notempty`, `notsupp`, `overflow`, `proto`, `busy`,
  `xdev`, `fbig`, `nospc`, `dquot`, `nodata`, `range`, `loop`.
* `policy-mode <path>` — `Service.putPolicy <path> .mode`.
* `entry-perm <path> <mode> <uid> <gid>` — replace the fixture base entry at `<path>` through
  `Service.putBaseEntry`, preserving its kind and content with the decimal `<mode>`, owner uid,
  and group gid.
* `metadata <dir> <version>` — write the fixture metadata record at decimal `<version>` for the
  triggering scope and call `Service.putMetadata` with the derived metadata.
* `invalidate <path>` — `Service.invalidate` for the triggering scope and `<path>`.
* `invalidate-scope` — `Service.invalidateScope` for the triggering scope.
* `fault <op> <errno>` — set the fixture fault for `<op>` in `fetch`, `put`, `delete`, `move`,
  `metadata`.
* `fault-clear <op>` — clear the fixture fault for `<op>`.
* `counters` — emit a `COUNTERS seq=<n> ...` report snapshot of the handler and service
  counters. This applies no setup operation and does not increment `controlApplied`.

The `CONTROL` report line carries a single-token `detail`: the command name on success, or a
single-token failure reason (`empty-command`, `unknown-command`, `bad-path`, `bad-argument`,
`wrong-arity`, `entry-unsupported`, `metadata-write-failed`, `fixture-error-<errno>`,
`control-file-unreadable`, `control-file-empty`, `control-file-multiple-commands`,
`service-error-<errno>`) on error.
-/

namespace WritableMounted

open Fuse
open Fuse.Provider
open LeanInFuseDevice

namespace Control

/-- The unique lookup name prefix that triggers the control channel at the mount root. -/
def lookupPrefix : String := ".control-apply-"

/-- A parsed control command. -/
inductive Command where
  | policyAllow (path : Provider.Path)
  | policyDeny (path : Provider.Path) (errno : Fuse.Errno)
  | policyMode (path : Provider.Path)
  | entryPerm (path : Provider.Path) (mode uid gid : UInt32)
  | metadataUpdate (dir : Provider.Path) (version : UInt64)
  | invalidate (path : Provider.Path)
  | invalidateScope
  | fault (op : Fixture.FaultOp) (errno : Fuse.Errno)
  | faultClear (op : Fixture.FaultOp)
  | counters

/-- The command name used in the `CONTROL ... detail=<name>` success token. -/
def Command.name : Command → String
  | .policyAllow _ => "policy-allow"
  | .policyDeny _ _ => "policy-deny"
  | .policyMode _ => "policy-mode"
  | .entryPerm _ _ _ _ => "entry-perm"
  | .metadataUpdate _ _ => "metadata"
  | .invalidate _ => "invalidate"
  | .invalidateScope => "invalidate-scope"
  | .fault _ _ => "fault"
  | .faultClear _ => "fault-clear"
  | .counters => "counters"

private def trimToken (s : String) : String :=
  let isSpace (c : Char) : Bool := c == ' ' || c == '\n' || c == '\r' || c == '\t'
  let cs := s.toList.dropWhile isSpace
  let cs := cs.reverse.dropWhile isSpace |>.reverse
  String.ofList cs

private def parseNatDigits (s : String) : Option Nat :=
  if s.isEmpty then
    none
  else if s.toList.all (fun c => c >= '0' && c <= '9') then
    some (s.toList.foldl (fun acc c => acc * 10 + (c.toNat - 48)) 0)
  else
    none

private def parseU32? (s : String) : Option UInt32 :=
  match parseNatDigits s with
  | some n => if n <= 4294967295 then some (UInt32.ofNat n) else none
  | none => none

private def parseU64? (s : String) : Option UInt64 :=
  match parseNatDigits s with
  | some n => if n < 18446744073709551616 then some (UInt64.ofNat n) else none
  | none => none

private def parsePath? (s : String) : Option Provider.Path :=
  if s == "/" then
    some []
  else
    let parts := s.splitOn "/"
    if parts.any (fun part => part.isEmpty || part == "." || part == "..") then
      none
    else
      some parts

private def parseErrno? : String → Option Fuse.Errno
  | "perm" => some .perm
  | "noent" => some .noent
  | "io" => some .io
  | "badf" => some .badf
  | "again" => some .again
  | "nomem" => some .nomem
  | "acces" => some .acces
  | "exist" => some .exist
  | "notdir" => some .notdir
  | "isdir" => some .isdir
  | "inval" => some .inval
  | "rofs" => some .rofs
  | "nametoolong" => some .nametoolong
  | "nosys" => some .nosys
  | "notempty" => some .notempty
  | "notsupp" => some .notsupp
  | "overflow" => some .overflow
  | "proto" => some .proto
  | "busy" => some .busy
  | "xdev" => some .xdev
  | "fbig" => some .fbig
  | "nospc" => some .nospc
  | "dquot" => some .dquot
  | "nodata" => some .nodata
  | "range" => some .range
  | "loop" => some .loop
  | _ => none

/-- The single-token errno name used in `service-error-<name>` and `fixture-error-<name>`
control details. -/
def errnoToken : Fuse.Errno → String
  | .perm => "perm"
  | .noent => "noent"
  | .io => "io"
  | .badf => "badf"
  | .again => "again"
  | .nomem => "nomem"
  | .acces => "acces"
  | .exist => "exist"
  | .notdir => "notdir"
  | .isdir => "isdir"
  | .inval => "inval"
  | .rofs => "rofs"
  | .nametoolong => "nametoolong"
  | .nosys => "nosys"
  | .notempty => "notempty"
  | .notsupp => "notsupp"
  | .overflow => "overflow"
  | .proto => "proto"
  | .busy => "busy"
  | .xdev => "xdev"
  | .fbig => "fbig"
  | .nospc => "nospc"
  | .dquot => "dquot"
  | .nodata => "nodata"
  | .range => "range"
  | .loop => "loop"

private def parseFaultOp? : String → Option Fixture.FaultOp
  | "fetch" => some .fetchOp
  | "put" => some .putOp
  | "delete" => some .deleteOp
  | "move" => some .moveOp
  | "metadata" => some .metadataOp
  | _ => none

/-- Parse one control command line (already trimmed of surrounding whitespace). Every error is a
single token suitable for the `CONTROL ... detail=<token>` report line. -/
def parseCommand (line : String) : Except String Command :=
  let trimmed := trimToken line
  if trimmed.isEmpty then
    .error "empty-command"
  else
    let tokens := (trimmed.splitOn " ").filter (fun token => !token.isEmpty)
    match tokens with
    | ["policy-allow", pathToken] =>
      match parsePath? pathToken with
      | some path => .ok (.policyAllow path)
      | none => .error "bad-path"
    | ["policy-deny", pathToken, errnoToken] =>
      match parsePath? pathToken, parseErrno? errnoToken with
      | some path, some errno => .ok (.policyDeny path errno)
      | none, _ => .error "bad-path"
      | _, none => .error "bad-argument"
    | ["policy-mode", pathToken] =>
      match parsePath? pathToken with
      | some path => .ok (.policyMode path)
      | none => .error "bad-path"
    | ["entry-perm", pathToken, modeToken, uidToken, gidToken] =>
      match parsePath? pathToken, parseU32? modeToken, parseU32? uidToken, parseU32? gidToken with
      | some path, some mode, some uid, some gid =>
        .ok (.entryPerm path mode uid gid)
      | none, _, _, _ => .error "bad-path"
      | _, none, _, _ => .error "bad-argument"
      | _, _, none, _ => .error "bad-argument"
      | _, _, _, none => .error "bad-argument"
    | ["metadata", dirToken, versionToken] =>
      match parsePath? dirToken, parseU64? versionToken with
      | some dir, some version => .ok (.metadataUpdate dir version)
      | none, _ => .error "bad-path"
      | _, none => .error "bad-argument"
    | ["invalidate", pathToken] =>
      match parsePath? pathToken with
      | some path => .ok (.invalidate path)
      | none => .error "bad-path"
    | ["invalidate-scope"] => .ok .invalidateScope
    | ["fault", opToken, errnoToken] =>
      match parseFaultOp? opToken, parseErrno? errnoToken with
      | some op, some errno => .ok (.fault op errno)
      | none, _ => .error "bad-argument"
      | _, none => .error "bad-argument"
    | ["fault-clear", opToken] =>
      match parseFaultOp? opToken with
      | some op => .ok (.faultClear op)
      | none => .error "bad-argument"
    | ["counters"] => .ok .counters
    | [] => .error "empty-command"
    | commandToken :: _ =>
      match commandToken with
      | "policy-allow" | "policy-deny" | "policy-mode" | "entry-perm" | "metadata"
      | "invalidate" | "invalidate-scope" | "fault" | "fault-clear" | "counters" =>
        .error "wrong-arity"
      | _ => .error "unknown-command"

private def submitUnit (task : LeanIn.Task.Async (Except Fuse.Errno Unit)) :
    LeanIn.Task.Async (Except String Unit) := do
  match ← task with
  | .ok () => pure (.ok ())
  | .error errno => pure (.error s!"service-error-{errnoToken errno}")

/-- Apply one parsed command through the public `Service` setup operations and fixture controls
awaited on the pump runtime. Errors are single tokens. -/
def applyCommand (store : Fixture.Store) (blocking : Pump.BlockingRunner)
    (service : WritableProjection.Service) (scope : UserScope) :
    Command → LeanIn.Task.Async (Except String Unit)
  | .policyAllow path =>
    submitUnit (WritableProjection.Service.putPolicy service path .allow)
  | .policyDeny path errno =>
    submitUnit (WritableProjection.Service.putPolicy service path (.deny errno))
  | .policyMode path =>
    submitUnit (WritableProjection.Service.putPolicy service path .mode)
  | .entryPerm path mode uid gid =>
    match Fixture.entryWithPerm? path mode uid gid with
    | none => pure (.error "entry-unsupported")
    | some baseEntry => do
      let record ← Pump.runBlocking blocking.pool blocking.hooks
        (Fixture.readRemoteRecord? store scope path)
      match record with
      | .error _ => pure (.error "fixture-error-io")
      | .ok (.error errno) => pure (.error s!"fixture-error-{errnoToken errno}")
      | .ok (.ok content?) =>
        let entry :=
          match baseEntry.kind, content? with
          | .virtual content, some bytes =>
            { baseEntry with
              kind := .virtual { content with data := bytes }
              attr := { baseEntry.attr with size := UInt64.ofNat bytes.size } }
          | _, _ => baseEntry
        submitUnit (WritableProjection.Service.putBaseEntry service entry)
  | .metadataUpdate dir version => do
    let written ← Pump.runBlocking blocking.pool blocking.hooks
      (Fixture.writeMetadataVersion store scope dir version)
    match written with
    | .error _ => pure (.error "metadata-write-failed")
    | .ok (.error errno) => pure (.error s!"fixture-error-{errnoToken errno}")
    | .ok (.ok ()) =>
      submitUnit
        (WritableProjection.Service.putMetadata service scope dir
          (Fixture.metadataFor scope dir version))
  | .invalidate path =>
    submitUnit (WritableProjection.Service.invalidate service scope path)
  | .invalidateScope =>
    submitUnit (WritableProjection.Service.invalidateScope service scope)
  | .fault op errno => do
    let _ ← LeanIn.Task.Async.ofIO (Fixture.Store.setFault store op errno)
    pure (.ok ())
  | .faultClear op => do
    let _ ← LeanIn.Task.Async.ofIO (Fixture.Store.clearFault store op)
    pure (.ok ())
  | .counters =>
    pure (.ok ())

/-- Parse and apply one control file line on the pump runtime; on success returns the command
name in `detail`. -/
def applyLine (store : Fixture.Store) (blocking : Pump.BlockingRunner)
    (service : WritableProjection.Service) (scope : UserScope)
    (line : String) : LeanIn.Task.Async (Except String String) := do
  match parseCommand line with
  | .error detail => pure (.error detail)
  | .ok command =>
    match ← applyCommand store blocking service scope command with
    | .ok () => pure (.ok command.name)
    | .error detail => pure (.error detail)

end Control

end WritableMounted
