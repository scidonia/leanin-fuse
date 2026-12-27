import CachedProjection
import Fuse.Provider
import LeanIn.Task.Error
import MountedProjection.Fixture

/-!
# `MountedProjection.Control`

The asynchronous server test-control channel. A client writes one command line to the control
file named on the server command line and then issues a `lookup` of a unique magic name
`.control-apply-<seq>` in the mount root; the thin handler intercepts that lookup, reads the
control file on its blocking pool, applies exactly one command through the public
`CachedProjection.Service` setup operations awaited on the pump runtime, emits
`CONTROL seq=<n> status=ok|error detail=<token>` to the report, and replies `ENOENT`.

Control commands run as `LeanIn.Task.Async` computations awaited by the mounted handler on the
pump runtime; no separate executor or carrier set is created.

## Control file grammar

One non-empty line per control file, tokens separated by spaces. `<path>` is a component path
with `/` separators; the root path is written `/`. Every command applies a single public
`CachedProjection.Service` setup operation:

* `policy-allow <path>` — `Service.putPolicy <path> .allow`.
* `policy-deny <path> <errno>` — `Service.putPolicy <path> (.deny <errno>)`, where `<errno>` is
  one of `perm`, `noent`, `io`, `badf`, `again`, `nomem`, `acces`, `exist`, `notdir`, `isdir`,
  `inval`, `rofs`, `nametoolong`, `nosys`, `notempty`, `notsupp`, `overflow`, `proto`.
* `policy-mode <path>` — `Service.putPolicy <path> .mode`.
* `shadow-perm <path> a` / `shadow-perm <path> b` — install a virtual shadow entry for a fixture
  virtual path with preset `a` (mode `0o400` = `256`, uid `1000`, gid `100`) or preset `b` (mode
  `0o444` = `292`, uid `2000`, gid `200`).
* `shadow-perm <path> <mode> <uid> <gid>` — install a virtual shadow entry for a fixture virtual
  path with the decimal mode, owner uid, and group gid.
* `metadata <uid> <gid> <dir> <version>` — `Service.putMetadata {uid,gid} <dir>` with the
  deterministic per-scope metadata record at the decimal `<version>`.
* `invalidate <uid> <gid> <path>` — `Service.invalidate {uid,gid} <path>`.
* `invalidate-scope <uid> <gid>` — `Service.invalidateScope {uid,gid}`.
* `counters` — emit a `COUNTERS seq=<n> ...` report snapshot of the handler, per-scope adapter,
  and service counters. This applies no setup operation and does not increment `controlApplied`.

The `shadow-perm` path must be one of the fixture's virtual paths (`virtual.txt`,
`docs/readme.txt`, `shadowed.txt`, `perm.txt`); attributes are replaced while the fixture virtual
content is preserved. `metadata` and `invalidate` paths are logical/storage paths in the fixture's
model (`/` is the root path).

The `CONTROL` report line carries a single-token `detail`: the command name on success, or a
single-token failure reason (`parse-error`, `unknown-command`, `bad-path`, `bad-argument`,
`wrong-arity`, `shadow-path-unsupported`, `control-file-...`, `service-error-<errno>`) on error.
-/

namespace MountedProjection

open Fuse
open Fuse.Provider

namespace Control

/-- The unique lookup name prefix that triggers the control channel at the mount root. -/
def lookupPrefix : String := ".control-apply-"

/-- A parsed control command. -/
inductive Command where
  | policyAllow (path : Provider.Path)
  | policyDeny (path : Provider.Path) (errno : Fuse.Errno)
  | policyMode (path : Provider.Path)
  | shadowPerm (path : Provider.Path) (mode uid gid : UInt32)
  | metadataUpdate (scope : UserScope) (dir : Provider.Path) (version : UInt64)
  | invalidate (scope : UserScope) (path : Provider.Path)
  | invalidateScope (scope : UserScope)
  | counters

/-- The command name used in the `CONTROL ... detail=<name>` success token. -/
def Command.name : Command → String
  | .policyAllow _ => "policy-allow"
  | .policyDeny _ _ => "policy-deny"
  | .policyMode _ => "policy-mode"
  | .shadowPerm _ _ _ _ => "shadow-perm"
  | .metadataUpdate _ _ _ => "metadata"
  | .invalidate _ _ => "invalidate"
  | .invalidateScope _ => "invalidate-scope"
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

/-- The single-token errno name used in `service-error-<name>` control details. -/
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

private def parseScope (uidToken gidToken : String) : Option UserScope :=
  match parseU32? uidToken, parseU32? gidToken with
  | some uid, some gid => some { uid := uid, gid := gid }
  | _, _ => none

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
    | ["shadow-perm", pathToken, "a"] =>
      match parsePath? pathToken with
      | some path =>
        .ok (.shadowPerm path Fixture.permBaseMode Fixture.permBaseUid Fixture.permBaseGid)
      | none => .error "bad-path"
    | ["shadow-perm", pathToken, "b"] =>
      match parsePath? pathToken with
      | some path =>
        .ok (.shadowPerm path Fixture.permPresetBMode Fixture.permPresetBUid
          Fixture.permPresetBGid)
      | none => .error "bad-path"
    | ["shadow-perm", pathToken, modeToken, uidToken, gidToken] =>
      match parsePath? pathToken, parseU32? modeToken, parseU32? uidToken, parseU32? gidToken with
      | some path, some mode, some uid, some gid =>
        .ok (.shadowPerm path mode uid gid)
      | none, _, _, _ => .error "bad-path"
      | _, none, _, _ => .error "bad-argument"
      | _, _, none, _ => .error "bad-argument"
      | _, _, _, none => .error "bad-argument"
    | ["metadata", uidToken, gidToken, dirToken, versionToken] =>
      match parseScope uidToken gidToken, parsePath? dirToken, parseU64? versionToken with
      | some scope, some dir, some version => .ok (.metadataUpdate scope dir version)
      | none, _, _ => .error "bad-argument"
      | _, none, _ => .error "bad-path"
      | _, _, none => .error "bad-argument"
    | ["invalidate", uidToken, gidToken, pathToken] =>
      match parseScope uidToken gidToken, parsePath? pathToken with
      | some scope, some path => .ok (.invalidate scope path)
      | none, _ => .error "bad-argument"
      | _, none => .error "bad-path"
    | ["invalidate-scope", uidToken, gidToken] =>
      match parseScope uidToken gidToken with
      | some scope => .ok (.invalidateScope scope)
      | none => .error "bad-argument"
    | ["counters"] => .ok .counters
    | [] => .error "empty-command"
    | commandToken :: _ =>
      match commandToken with
      | "policy-allow" | "policy-deny" | "policy-mode" | "shadow-perm" | "metadata"
      | "invalidate" | "invalidate-scope" | "counters" => .error "wrong-arity"
      | _ => .error "unknown-command"

private def submitUnit (task : LeanIn.Task.Async (Except Fuse.Errno Unit)) :
    LeanIn.Task.Async (Except String Unit) := do
  match ← task with
  | .ok () => pure (.ok ())
  | .error errno => pure (.error s!"service-error-{errnoToken errno}")

/-- Apply one parsed command through the public `Service` setup operations awaited on the pump
runtime. Errors are single tokens. -/
def applyCommand (store : Fixture.MetadataStore) (service : CachedProjection.Service) :
    Command → LeanIn.Task.Async (Except String Unit)
  | .policyAllow path =>
    submitUnit (CachedProjection.Service.putPolicy service path .allow)
  | .policyDeny path errno =>
    submitUnit (CachedProjection.Service.putPolicy service path (.deny errno))
  | .policyMode path =>
    submitUnit (CachedProjection.Service.putPolicy service path .mode)
  | .shadowPerm path mode uid gid =>
    match Fixture.virtualContentFor? path with
    | none => pure (.error "shadow-path-unsupported")
    | some bytes =>
      let entry := Fixture.virtualEntry path bytes mode uid gid
      submitUnit (CachedProjection.Service.putShadowEntry service entry)
  | .metadataUpdate scope dir version => do
    let _ ← LeanIn.Task.Async.ofIO (Fixture.MetadataStore.setVersion store scope dir version)
    submitUnit
      (CachedProjection.Service.putMetadata service scope dir
        (Fixture.metadataFor scope dir version))
  | .invalidate scope path =>
    submitUnit (CachedProjection.Service.invalidate service scope path)
  | .invalidateScope scope =>
    submitUnit (CachedProjection.Service.invalidateScope service scope)
  | .counters =>
    pure (.ok ())

/-- Parse and apply one control file line on the pump runtime; on success returns the command
name in `detail`. -/
def applyLine (store : Fixture.MetadataStore) (service : CachedProjection.Service)
    (line : String) : LeanIn.Task.Async (Except String String) := do
  match parseCommand line with
  | .error detail => pure (.error detail)
  | .ok command =>
    match ← applyCommand store service command with
    | .ok () => pure (.ok command.name)
    | .error detail => pure (.error detail)

end Control

end MountedProjection
