import ExtendedMounted

def main (args : List String) : IO UInt32 :=
  match args with
  | ["projection", mountpoint, stateRoot, reportPath] =>
    ExtendedMounted.ProjectionServer.run mountpoint stateRoot reportPath
  | _ => do
    IO.eprintln
      "usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>"
    pure 2
