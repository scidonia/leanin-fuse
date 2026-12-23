import CachedProjection.Service
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Task.Error

/-!
# `CachedProjection.Bridge`

A mounted-handler bridge over a `CachedProjection.Service`: a LeanIn task executor, its started
carriers, and the off-carrier runtime handle used to submit each request. `Bridge.handle` has the
exact `Fuse.Request → IO (Except Fuse.Errno Fuse.Reply)` shape a mounted pump handler wraps, and
blocking file work still runs on the service's `BlockingPool` through the service.

Each submission gets a fresh per-submission stop task (`Task.Task.mk` over a fresh `Task.Join` and
`Task.Cancel`), runs `Service.handleRequestAsync` through `Runtime.Handle.submit`, and blocks the
calling thread until the task settles. An `IO.Error` from submission or a stopped runtime is
flattened to `EIO`; the typed reply or errno is returned unchanged. `Bridge.close` stops and joins
the started carriers idempotently and never closes the supplied `Service`. Requests handled after
`close` return `EIO` without submitting to the stopped executor.
-/

namespace CachedProjection

open Fuse

/-- A mounted-handler bridge: the wrapped service, a LeanIn task executor handle, the carriers
started for that executor, and a short mutex guarding the closed flag. -/
structure Bridge where
  private service : Service
  private taskHandle : LeanIn.Runtime.Handle LeanIn.Task.Item 256
  private carriers : LeanIn.Runtime.Carriers 256
  private closed : Std.Mutex Bool

namespace Bridge

/-- The task executor capacity used by every bridge. -/
private def capacity : Nat := 256

/-- Create a bridge over a service with the given positive carrier count. Refuses a zero carrier
count with a typed `IO.Error.userError` before creating the executor or starting any carrier. -/
def new (service : Service) (workers : Nat := 2) : IO Bridge := do
  if workers == 0 then
    throw (ServiceError.invalidConfig
      s!"bridge workers must be positive (got {workers})").toIOError
  let executor ← LeanIn.Sched.Executor.new LeanIn.Task.Item capacity workers
  let carriers ← LeanIn.Runtime.startCarriers executor workers
  let taskHandle : LeanIn.Runtime.Handle LeanIn.Task.Item capacity :=
    LeanIn.Runtime.handle executor
  let closed ← Std.Mutex.new false
  pure
    { service := service
      taskHandle := taskHandle
      carriers := carriers
      closed := closed }

/-- Handle one request through the bridge. After `close`, returns `EIO` without submitting to the
stopped executor. Otherwise a fresh per-submission stop task is submitted to the executor and the
calling thread waits for the settled result: a typed reply or errno passes through, and any
`IO.Error` from submission or cancellation is flattened to `EIO`. -/
def handle (bridge : Bridge) (request : Fuse.Request) :
    IO (Except Fuse.Errno Fuse.Reply) := do
  let isClosed ← bridge.closed.atomically do
    pure (← get)
  if isClosed then
    pure (.error .io)
  else
    let stop : LeanIn.Task.Task Unit :=
      LeanIn.Task.Task.mk (← LeanIn.Task.Join.new) (← LeanIn.Task.Cancel.new)
    let submission : LeanIn.Task.EAsync IO.Error (Except Fuse.Errno Fuse.Reply) :=
      LeanIn.Task.EAsync.ofAsync (Service.handleRequestAsync bridge.service request)
    let result ←
      try
        LeanIn.Runtime.Handle.submit bridge.taskHandle stop submission
      catch error =>
        pure (.error error)
    pure <|
      match result with
      | .ok (.ok reply) => .ok reply
      | .ok (.error errno) => .error errno
      | .error _ => .error .io

/-- Stop and join the bridge's carriers idempotently. The first call stops admission on the
executor and waits for every carrier to exit; later calls are no-ops. The supplied `Service` is not
closed. -/
def close (bridge : Bridge) : IO Unit := do
  let shouldClose ← bridge.closed.atomically do
    let closed ← get
    if closed then
      pure false
    else
      set true
      pure true
  if shouldClose then
    LeanIn.Runtime.Carriers.stop bridge.carriers
    LeanIn.Runtime.Carriers.join bridge.carriers

end Bridge

end CachedProjection
