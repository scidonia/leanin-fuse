import Fuse.Provider

/-!
# `DynamicMounted.Control`

The mounted dynamic server control channel: the control lookup prefix and the command grammar
read from the control file. The control lookup handler runs asynchronously on the pump runtime
and awaits `Refresher.refresh` directly, with no separate executor or carrier set.

Commands (one line):

* `refresh-basic` — refresh the primary scope against the changed fixture profile through the
  live `Refresher`, reporting `REFRESH ...`.
* `cache-fill <observedGeneration> <path> <version>` — generation-checked `StateCell.fillCache`
  fill, reporting `CACHE action=fill ...`.
* `cache-observe <path>` — observe the primary snapshot's cache entry for `<path>`, reporting
  `CACHE action=observe ...`.
* `observe` — observe generation, node bindings, retired count, and per-scope metadata versions,
  reporting `STATE ...`.

Every accepted command also emits `CONTROL seq=<n> status=ok detail=<name>`; parse/apply errors
emit `CONTROL seq=<n> status=error detail=<token>`. The control lookup always replies `ENOENT`.
-/

namespace DynamicMounted

open Fuse
open Fuse.Provider

namespace Control

def lookupPrefix : String := ".control-apply-"

/-- A parsed control command. -/
inductive Command where
  | refreshBasic
  | cacheFill (observedGeneration : UInt64) (path : Provider.Path) (version : UInt64)
  | cacheObserve (path : Provider.Path)
  | observe

/-- The command name used in `CONTROL ... detail=<name>`. -/
def Command.name : Command → String
  | .refreshBasic => "refresh-basic"
  | .cacheFill _ _ _ => "cache-fill"
  | .cacheObserve _ => "cache-observe"
  | .observe => "observe"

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

/-- Render a provider path as a single token (`/` for the root). -/
def pathToken : Provider.Path → String
  | [] => "/"
  | parts => String.intercalate "/" parts

/-- Parse one control command line. -/
def parseCommand (line : String) : Except String Command :=
  let trimmed := trimToken line
  if trimmed.isEmpty then
    .error "empty-command"
  else
    let tokens := (trimmed.splitOn " ").filter (fun token => !token.isEmpty)
    match tokens with
    | ["refresh-basic"] => .ok .refreshBasic
    | ["observe"] => .ok .observe
    | ["cache-observe", pathToken] =>
      match parsePath? pathToken with
      | some path => .ok (.cacheObserve path)
      | none => .error "bad-path"
    | ["cache-fill", observedToken, pathToken, versionToken] =>
      match parseU64? observedToken, parsePath? pathToken, parseU64? versionToken with
      | some observed, some path, some version => .ok (.cacheFill observed path version)
      | none, _, _ => .error "bad-argument"
      | _, none, _ => .error "bad-path"
      | _, _, none => .error "bad-argument"
    | [] => .error "empty-command"
    | commandToken :: _ =>
      match commandToken with
      | "refresh-basic" | "observe" | "cache-observe" | "cache-fill" => .error "wrong-arity"
      | _ => .error "unknown-command"

end Control

end DynamicMounted
