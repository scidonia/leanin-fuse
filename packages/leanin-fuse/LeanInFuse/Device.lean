import LeanIn.Task.Basic

/-!
# `LeanInFuse.Device`

The transport-neutral message boundary between the adapter and a FUSE device.

A device exchanges whole frames: `readMessage` returns one complete encoded request frame (the bytes
`Fuse.Session.onMessage` consumes) or `none` on stop/EOF, `writeReply` accepts one complete encoded
reply frame (`Fuse.Op.encodeReply unique result`), and `close` releases the device. `writeReady` is an
optional cooperative readiness hook: the adapter's reply-writer task awaits it before each
`writeReply`, so a deterministic fake device can suspend the writer as a LeanIn task rather than
blocking a carrier thread; a simple or real device keeps the default `pure ()` or supplies its own
readiness await.

There is no byte-stream API, no FUSE device-node access, no filesystem attachment implementation,
and no descriptor or thread creation here; a native device and the deterministic in-memory fake
implement the same operations.
-/

namespace LeanInFuse

/-- A message-level FUSE device. Each operation moves one complete encoded frame, never a stream
chunk or a partial write. -/
structure Device where
  /-- Read one complete encoded request frame, or `none` on stop/EOF. -/
  readMessage : IO (Option ByteArray)
  /-- Cooperative write readiness. The adapter awaits this before each `writeReply`; the default is
  immediately ready. -/
  writeReady : LeanIn.Task.Async Unit := pure ()
  /-- Write one complete encoded reply frame. -/
  writeReply : ByteArray → IO Unit
  /-- Release or close the device. -/
  close : IO Unit

end LeanInFuse
