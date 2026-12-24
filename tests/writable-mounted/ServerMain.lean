import WritableMounted

def main (args : List String) : IO UInt32 :=
  match args with
  | ["projection", mountpoint, stateRoot, controlFile, reportPath] =>
    WritableMounted.ProjectionServer.run mountpoint stateRoot controlFile reportPath
  | ["passthrough", mountpoint, backingPath, reportPath] =>
    WritableMounted.PassthroughServer.run mountpoint backingPath reportPath
  | _ => do
    IO.eprintln
      "usage: leanin-fuse-writable-mounted projection <mountpoint> <state-root> <control-file> <report-path>"
    pure 2
