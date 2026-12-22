# LeanIn adapter message-device behavior scenarios

### ADP1 — FakeDevice reads whole scripted frames in order, stops/EOFs, and refuses enqueue after stop/close

- **Actor:** a fake-kernel/device harness reading messages through the transport-neutral device boundary.
- **Boundary:** public `LeanInFuse.FakeDevice.new`, `enqueue`, `readMessage`, `stopInput`, `snapshot`, and the `toDevice` `Device.readMessage` view.
- **Given:** a fresh fake device scripted with two distinct fixed frames `[frameA, frameB]`, a second device created with `inputStopped := true`, and a third device stopped explicitly after one of two scripted frames. Distinct fixed bytes mark each frame so no concatenation or splitting can pass.
- **When:** `readMessage` is called repeatedly until `none` (including once through `toDevice.readMessage`); `stopInput` is called on the stopped-after-one device before its second read; `enqueue` is attempted on a stopped device and on a closed device; `snapshot` is taken after each phase.
- **Then:** frames are returned byte-identically in scripted order (`some frameA`, then `some frameB`, then `none`); each `readMessage` increments `snapshot.reads` (including `none` calls); exhaustion/stop leaves `inputStopped = true` and unread scripted frames remain in `inputRemaining` (the stopped-after-one device returns `none` without consuming its second frame); the `toDevice` view delegates to the same state; `enqueue` before stop succeeds (appending at the end), while `enqueue` after stop or after close throws an IO error and leaves the queue unchanged. The relational fields bind returned bytes to the exact scripted frame values and `inputRemaining` to the unread frame count.
- **Why:** so a device exchange returns one whole request per read, preserves message boundaries, and refusing to append input after stop/close is observable.

### ADP2 — FakeDevice captures complete reply frames in order, counts writes/closes, and refuses writes after close

- **Actor:** an adapter-side harness writing complete reply frames to a fake device.
- **Boundary:** public `LeanInFuse.FakeDevice.new`, `writeReply`, `close`, `snapshot`, and the `toDevice` `Device.writeReply`/`Device.close` views.
- **Given:** a fresh fake device and two distinct fixed complete reply frames `[replyA, replyB]` (for example encoded with distinct requesting uniques), plus a third distinct frame `replyC` written through the `Device` view.
- **When:** `writeReply` is called for each frame in order (one through `toDevice.writeReply`), `snapshot` is inspected, `close` is called twice (one through `toDevice.close`), `snapshot` is inspected again, and `writeReply` is attempted after close.
- **Then:** `snapshot.replies` equals the written frames byte-identically in write order (`[replyA, replyB, replyC]`), `snapshot.writes` equals the accepted write count, `snapshot.closes` counts each `close` call (2 after the two calls) and `snapshot.closed = true`; `writeReply` after close throws an IO error and leaves `replies`/`writes` unchanged; `toDevice` writes/closes reach the same state. The relational assertions bind captured frame bytes and order to the supplied frames and `writes`/`closes` to the observed calls; no partial write is represented.
- **Why:** so each write moves exactly one complete reply frame unchanged, close accounting is observable, and a closed device refuses further replies.

### ADP3 — FakeDevice cooperative write gate parks and resumes a `writeReady` task without blocking a carrier

- **Actor:** a check harness running LeanIn tasks on a multi-carrier LeanIn runtime with a fake device.
- **Boundary:** public `LeanInFuse.FakeDevice.closeWriteGate`, `writeReady`, `awaitWriteParked`, `openWriteGate`, `close`, `toDevice.writeReady`, and `snapshot` (`writeGateOpen`, `blockedWriters`).
- **Given:** a fresh fake device with the default open gate; a second fake device whose gate is closed with `closeWriteGate`; and a third fake device whose gate was closed and then `close`d. A writer task awaits `device.toDevice.writeReady` and signals completion through a LeanIn `Join`, while a controller task uses `awaitWriteParked` as the rendezvous.
- **When:** on the open-gate device `writeReady` is awaited directly and completes immediately; on the closed-gate device the writer task is spawned, the controller awaits `awaitWriteParked`, takes a snapshot, then calls `openWriteGate` and awaits the writer's completion Join; on the closed-device case `writeReady` is awaited directly even though the gate had been closed; snapshots are taken before/after each transition.
- **Then:** default open gate returns immediately with `writeGateOpen = true` and `blockedWriters = 0`; while the closed gate is parked, `awaitWriteParked` returns, `snapshot.writeGateOpen = false`, `snapshot.blockedWriters ≥ 1` (the waiting writer is counted) and the writer completion Join is not resolved; after `openWriteGate`, the writer Join resolves, `snapshot.writeGateOpen = true`, and `snapshot.blockedWriters = 0`; a closed device's `writeReady` returns immediately rather than parking; all waiting is cooperative LeanIn task suspension (no sleep/timeout, no carrier OS thread blocked). The relational fields bind gate state transitions to the parked waiter count and resume only after `openWriteGate`.
- **Why:** so the deterministic write gate can provide S3 reply-queue back-pressure by suspending the adapter's writer task cooperatively, and no carrier thread is blocked while the gate is closed.
