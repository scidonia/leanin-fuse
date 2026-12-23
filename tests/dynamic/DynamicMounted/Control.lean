import LeanIn
import Fuse.Provider

/-!
# `DynamicMounted.Control`

The mounted dynamic server control channel: a dedicated LeanIn executor for submitting the
asynchronous `Refresher.refresh` action from the synchronous control lookup handler, and the
command grammar read from the control file.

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

/-- Dedicated LeanIn task executor for synchronous control commands. -/
structure Executor where
  taskHandle : LeanIn.Runtime.Handle LeanIn.Task.Item 256
  carriers : LeanIn.Runtime.Carriers 256
  closed : Std.Mutex Bool

namespace Executor

private def capacity : Nat := 256

def new (workers : Nat := 2) : IO Executor := do
  if workers == 0 then
    throw (IO.userError "DynamicMounted.Control.Executor.new: workers must be positive")
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item capacity workers
  let carriers ← LeanIn.Runtime.startCarriers executor workers
  let taskHandle : LeanIn.Runtime.Handle LeanIn.Task.Item capacity :=
    LeanIn.Runtime.handle executor
  let closed ← Std.Mutex.new false
  pure { taskHandle, carriers, closed }

def submit {α : Type} (exec : Executor) (task : LeanIn.Task.Async (Except Fuse.Errno α)) :
    IO (Except Fuse.Errno α) := do
  let isClosed ← exec.closed.atomically do
    pure (← get)
  if isClosed then
    pure (.error .io)
  else
    let stop : LeanIn.Task.Task Unit :=
      LeanIn.Task.Task.mk (← LeanIn.Task.Join.new) (← LeanIn.Task.Cancel.new)
    let submission : LeanIn.Task.EAsync IO.Error (Except Fuse.Errno α) :=
      LeanIn.Task.EAsync.ofAsync task
    let result ←
      try
        LeanIn.Runtime.Handle.submit exec.taskHandle stop submission
      catch error =>
        pure (.error error)
    pure <|
      match result with
      | .ok (.ok value) => .ok value
      | .ok (.error errno) => .error errno
      | .error _ => .error .io

def close (exec : Executor) : IO Unit := do
  let shouldClose ← exec.closed.atomically do
    let closed ← get
    if closed then
      pure false
    else
      set true
      pure true
  if shouldClose then
    LeanIn.Runtime.Carriers.stop exec.carriers
    LeanIn.Runtime.Carriers.join exec.carriers

end Executor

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
