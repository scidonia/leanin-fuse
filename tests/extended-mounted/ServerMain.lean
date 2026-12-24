import ExtendedMounted

private def projectionUsage : String :=
  "usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>"

private def passthroughUsage : String :=
  "usage: leanin-fuse-extended-mounted passthrough <mountpoint> <backing-path> <report-path>"

def main (args : List String) : IO UInt32 :=
  match args with
  | ["projection", mountpoint, stateRoot, reportPath] =>
    ExtendedMounted.ProjectionServer.run mountpoint stateRoot reportPath
  | ["passthrough", mountpoint, backingPath, reportPath] =>
    ExtendedMounted.PassthroughServer.run mountpoint backingPath reportPath
  | "passthrough" :: _ => do
    IO.eprintln passthroughUsage
    pure 2
  | _ => do
    IO.eprintln projectionUsage
    pure 2
