import Std

/-!
# `ExtendedMounted.Report`

Append-only machine-readable report writer shared by the extended-mounted server hooks, plus the
`/proc/self/mountinfo` mountpoint absence check used after teardown. Every report line is printed
to stdout and appended to the configured report file; an empty report path prints to stdout only.
No thread or executor is created.
-/

namespace ExtendedMounted

/-- Append-only report writer shared by server hooks; serializes stdout and report-file appends so
concurrently emitted lines stay whole. An empty report path prints to stdout only. -/
structure Reporter where
  path : String
  lock : Std.Mutex Unit

namespace Reporter

/-- Create a reporter writing stdout and the named report file. -/
def new (path : String) : IO Reporter := do
  let lock ← Std.Mutex.new (() : Unit)
  pure { path, lock }

/-- Emit one complete line to stdout and (when configured) append it to the report file. -/
def emit (reporter : Reporter) (line : String) : IO Unit :=
  reporter.lock.atomically do
    IO.println line
    if reporter.path != "" then
      let previous ←
        try IO.FS.readFile reporter.path
        catch _ => pure ""
      IO.FS.writeFile reporter.path (previous ++ line ++ "\n")

end Reporter

/-- Whether `path` is currently listed as a mountpoint in `/proc/self/mountinfo`. -/
def mountpointListed (path : String) : IO (Except String Bool) := do
  try
    let text ← IO.FS.readFile "/proc/self/mountinfo"
    let listed := (text.splitOn "\n").any fun line =>
      match line.splitOn " " with
      | _ :: _ :: _ :: _ :: mountPoint :: _ => mountPoint == path
      | _ => false
    pure (.ok listed)
  catch err =>
    pure (.error s!"reading /proc/self/mountinfo: {err}")

end ExtendedMounted
