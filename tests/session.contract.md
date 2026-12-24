# FUSE operation and session protocol behavior scenarios

### FS1 — request codecs round-trip and unknown opcode

- **Actor:** a FUSE adapter building and decoding kernel request frames.
- **Boundary:** public `Fuse.Op.encodeRequest` and `Fuse.Op.decodeRequest` over `Fuse.Request`, `Fuse.RequestBody`, and `Fuse.Wire.InHeader`.
- **Given:** typed requests covering every read-only body (`init`, `lookup` with a non-empty name, `getattr`, `open`, `access` with an `AccessIn` mask and padding, `read`, `release`, `opendir`, `readdir`, `releasedir`, `statfs`, `forget`, `batchForget` with two `ForgetOne` items, `interrupt`, `destroy`) and a request whose body is `.unknown 99`, each carrying distinct header unique, nodeid, uid, gid, and pid.
- **When:** encode each request with `encodeRequest`, then decode the resulting bytes with `decodeRequest`; also decode a valid header frame for opcode 99.
- **Then:** for every supported request the decoded `Request` equals the original in both `decoded.header` and `decoded.body`, the encoded header's `len` equals `40 + body size` and its `opcode` equals the opcode the body names, the `access` request round-trips to the same `.access` body carrying both its mask and padding, encodes opcode 34 with an 8-byte body, and its canonical header carries `len = 40 + 8 = 48` and `opcode = 34`, lookup's decoded name excludes the terminating NUL, and the unknown opcode decodes as `.unknown 99` with no body.
- **Why:** so a request frame survives canonical encoding and decoding with its typed body intact and unimplemented opcodes remain decodable for an `ENOSYS` reply.

### FS2 — reply encoder framing and errno mapping

- **Actor:** a FUSE adapter encoding a reply for one requesting kernel unique.
- **Boundary:** public `Fuse.Op.encodeReply`, `Fuse.Op.Errno.toInt32`, and the public out-header decode `Fuse.Wire.decodeOutHeader`.
- **Given:** a fixed requesting unique and success replies (`empty`, `data` with known bytes, `init`, `statfs`, `attr`, `open`, `entry`, `directory`) plus error results for `errno` values including `perm`, `noent`, `again`, `inval`, `nosys`, and `proto`.
- **When:** encode each reply with `encodeReply unique`, decode its out-header with `decodeOutHeader`, and inspect the remaining payload bytes.
- **Then:** for success the decoded header carries `unique` equal to the requested unique, `error = 0`, and `len = 16 + payload.size`, with payload bytes equal to the encoded reply body; for failure the decoded header carries the same `unique`, `error` equal to the negative Linux code (`Errno.toInt32 e`; in particular `noent = -2`, `again = -11`, `inval = -22`, `nosys = -38`, `proto = -71`), and `len = 16` with no payload bytes. The relational fields bind the header's `unique` to the requesting unique and `len` to the actual payload length.
- **Why:** so every reply frame names the requesting unique with the correct signed error and payload length.

### FS3 — malformed request framing is refused with typed `DecodeError`

- **Actor:** a FUSE adapter decoding an untrusted kernel frame.
- **Boundary:** public `Fuse.Op.decodeRequest` returning `Except Fuse.DecodeError Request`.
- **Given:** hand-built byte frames: a header whose declared `len` differs from `bytes.size`; a fixed-opcode body shorter than required; a lookup body with no terminating NUL; a lookup body whose name is empty; a lookup body with bytes after its first NUL; a `batchForget` whose `count` does not match the supplied entry bytes.
- **When:** call `decodeRequest` on each frame.
- **Then:** every frame yields `.error` with the typed `DecodeError` variant matching the defect (`malformed` for count/name/length mismatch; `truncated` with `needed` equal to the required end offset and `available` equal to the buffer size for short framing), never `.ok`; the short-body `truncated` relation binds both reported offsets to the frame's actual length arithmetic.
- **Why:** so malformed kernel bytes are rejected with a typed refusal rather than misread as a valid request.

### FS4 — `INIT` negotiation returns the configured intersection and initializes the session

- **Actor:** a fake kernel harness sending one `INIT` request to a fresh session.
- **Boundary:** public `Fuse.Session.init`, `Session.onMessage`, `Session.phase`, and the `Action` stream of the returned `StepResult`.
- **Given:** a fresh `Session.init cfg` with an explicit non-default `Config` (distinct `maxWrite`, `maxReadahead`, `maxPages`, `maxBackground`, `congestionThreshold`, `timeGran`, `supportedFlags`, `supportedFlags2`), and an encoded `INIT` request with header unique `U`, kernel major 7, minor 50, `maxReadahead` above the config value, and offered flags/flags2 containing both supported and unsupported bits.
- **When:** call `Session.onMessage state initBytes`.
- **Then:** the actions are exactly one `reply U (.ok (.init out))` whose `out` binds each field to its rule — `major = 7`, `minor = min(kernel minor, 45)`, `maxReadahead = min(kernel maxReadahead, config.maxReadahead)`, limits equal to the configured values, `flags = kernel.flags &&& config.supportedFlags`, `flags2 = kernel.flags2 &&& config.supportedFlags2`, remaining tail fields zero — and `Session.phase next` is `.initialized` with no pending uniques; there is no `dispatch`, `forget`, `interrupt`, or `close` action.
- **Why:** so a session negotiates conservative limits and capabilities exactly within both sides and accepts requests only after initialization.

### FS5 — unsupported `INIT` major replies `EPROTO` and stays uninitialized

- **Actor:** a fake kernel harness negotiating with an unsupported protocol major.
- **Boundary:** public `Session.onMessage`, `Session.phase`.
- **Given:** a fresh uninitialized session and an encoded `INIT` request with unique `U` and kernel major different from 7.
- **When:** call `Session.onMessage state initBytes`.
- **Then:** the actions are exactly one `reply U (.error .proto)`; the phase remains `.uninitialized`; pending uniques stay empty; no `dispatch` or `close` is emitted.
- **Why:** so an incompatible protocol major is refused without initializing the session.

### FS6 — a non-`INIT` message before initialization is refused and leaves the phase uninitialized

- **Actor:** a fake kernel harness sending a request before initialization.
- **Boundary:** public `Session.onMessage`, `Session.phase`, `Session.pendingUniques`.
- **Given:** a fresh uninitialized session and an encoded supported request (for example `GETATTR`) with a valid header unique `U`.
- **When:** call `Session.onMessage state bytes`.
- **Then:** the actions are exactly one `reply U (.error .io)`; the phase remains `.uninitialized`; pending uniques remain empty; no `dispatch` is emitted.
- **Why:** so the session refuses request traffic until `INIT` has negotiated the protocol.

### FS7 — a second `INIT` after initialization is denied and leaves the session initialized

- **Actor:** a fake kernel harness sending a duplicate `INIT` to an initialized session.
- **Boundary:** public `Session.onMessage`, `Session.phase`, `Session.pendingUniques`.
- **Given:** a session already initialized by a prior valid `INIT` under a fresh setup in this scenario, then a second encoded `INIT` request with unique `U2`.
- **When:** call `Session.onMessage initializedState secondInitBytes`.
- **Then:** the actions are exactly one `reply U2 (.error .io)`; the phase remains `.initialized`; pending uniques unchanged; no `dispatch` is emitted and the negotiated configuration is not replaced.
- **Why:** so initialization happens exactly once and a duplicate `INIT` cannot renegotiate the session.

### FS8 — supported initialized operations dispatch once and record their unique

- **Actor:** a fake kernel harness sending supported operations to an initialized session.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, and `Action.dispatch`.
- **Given:** an initialized session and encoded requests for every dispatchable read-only operation (`lookup`, `getattr`, `open`, `access`, `read`, `release`, `opendir`, `readdir`, `releasedir`, `statfs`) with distinct uniques and distinct header/body values.
- **When:** call `Session.onMessage` for each request in sequence.
- **Then:** each step emits exactly one `dispatch request` whose `header` and `body` equal the decoded request, and `Session.pendingUniques` after each step equals the prior list followed by that request's unique in dispatch order; the `access` step dispatches its decoded `.access` request once and appends its unique to pending in dispatch order with no reply; no `reply` is emitted by these steps.
- **Why:** so each supported operation reaches the adapter once with its decoded request and remains correlated until answered.

### FS9 — a duplicate pending unique is refused with `EINVAL`

- **Actor:** a fake kernel harness reusing an in-flight request unique.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Action.reply`.
- **Given:** an initialized session with a dispatched supported request pending at unique `U`, then a second encoded supported request using the same header unique `U`.
- **When:** call `Session.onMessage` with the second request.
- **Then:** the actions are exactly one `reply U (.error .inval)`; no second `dispatch` is emitted; `Session.pendingUniques` still contains exactly one occurrence of `U` in its prior order.
- **Why:** so an in-flight unique cannot be overwritten by a second request while its reply is still owed.

### FS10 — `onReply` correlates only still-pending uniques and clears them

- **Actor:** a fake kernel harness returning an adapter outcome to an initialized session.
- **Boundary:** public `Session.onReply`, `Session.onMessage`, `Session.pendingUniques`, and `Action.reply`.
- **Given:** an initialized session with a dispatched pending request at unique `U`; separately in the same scenario's own state setup, an unknown unique `U_unknown` and a unique `U_settled` whose reply was already delivered.
- **When:** call `Session.onReply` for `U` with a typed success result, then call `Session.onReply` for the already-settled `U` and for `U_unknown`.
- **Then:** the first call emits exactly one `reply U result` carrying the supplied typed result and removes `U` from `Session.pendingUniques`; each of the later calls emits an empty action list and leaves the phase and pending uniques unchanged.
- **Why:** so every dispatched request is answered exactly once and stray or duplicate adapter outcomes emit nothing.

### FS11 — an unknown opcode after initialization replies `ENOSYS` without dispatch

- **Actor:** a fake kernel harness sending an unimplemented opcode to an initialized session.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Action.reply`.
- **Given:** an initialized session and an encoded frame with a valid header unique `U` and an opcode outside the read-only subset (for example 99), with no body.
- **When:** call `Session.onMessage state bytes`.
- **Then:** the actions are exactly one `reply U (.error .nosys)`; no `dispatch` is emitted; the phase remains `.initialized`; pending uniques are unchanged.
- **Why:** so an unimplemented operation is refused with `ENOSYS` instead of reaching the adapter.

### FS12 — a malformed body behind a valid header replies `EINVAL` without dispatch

- **Actor:** a fake kernel harness sending a structurally invalid request body with a valid header.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Action.reply`.
- **Given:** an initialized session and a frame with a valid header unique `U` for a supported opcode (for example lookup missing its name terminator, or a fixed-size opcode with a wrong body length) that `decodeRequest` rejects.
- **When:** call `Session.onMessage state bytes`.
- **Then:** the actions are exactly one `reply U (.error .inval)`; no `dispatch` is emitted; the phase remains `.initialized`; pending uniques are unchanged.
- **Why:** so a structurally invalid request behind a readable header is refused with `EINVAL` to the caller's unique.

### FS13 — a frame shorter than a header emits no action and changes no state

- **Actor:** a fake kernel harness sending a truncated header frame.
- **Boundary:** public `Session.onMessage`, `Session.phase`, `Session.pendingUniques`.
- **Given:** a fresh initialized session (from its own setup) and a byte buffer shorter than 40 bytes that cannot carry a request unique.
- **When:** call `Session.onMessage state shortBytes`.
- **Then:** the action list is empty; the phase and pending uniques are unchanged; no reply or dispatch is emitted.
- **Why:** so a frame too short to identify a requester is discarded without inventing a reply target.

### FS14 — `FORGET` emits one forget action and no reply

- **Actor:** a fake kernel harness sending a `FORGET` request to an initialized session.
- **Boundary:** public `Session.onMessage` and `Action.forget`.
- **Given:** an initialized session and an encoded `FORGET` frame with distinct header `nodeid` and body `nlookup` values and header unique `U`.
- **When:** call `Session.onMessage state bytes`.
- **Then:** the actions are exactly one `forget nodeid nlookup` binding the emitted nodeid to the frame's header nodeid and the emitted nlookup to the decoded body nlookup; no `reply` action is present for unique `U`; pending uniques and phase are unchanged.
- **Why:** so lookup-count releases reach the adapter without producing a kernel reply.

### FS15 — `BATCH_FORGET` emits one batch action with all decoded items and no reply

- **Actor:** a fake kernel harness sending a `BATCH_FORGET` request to an initialized session.
- **Boundary:** public `Session.onMessage` and `Action.batchForget`.
- **Given:** an initialized session and an encoded `BATCH_FORGET` frame containing two distinct `ForgetOne` items with header unique `U`.
- **When:** call `Session.onMessage state bytes`.
- **Then:** the actions are exactly one `batchForget items` whose decoded list equals both items in order with each nodeid/nlookup bound to the encoded entries; no `reply` action is present for unique `U`; pending uniques and phase are unchanged.
- **Why:** so batched lookup-count releases reach the adapter as one ordered action without a kernel reply.

### FS16 — interrupting a pending request emits `interrupt target` and no reply

- **Actor:** a fake kernel harness sending `INTERRUPT` for a pending request.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Action.interrupt`, `Action.reply`.
- **Given:** an initialized session with a dispatched pending request at unique `T`, and an encoded `INTERRUPT` frame whose header unique is `I` and whose body target is `T`.
- **When:** call `Session.onMessage state interruptBytes`.
- **Then:** the actions are exactly one `interrupt T` with the target bound to the interrupt body's target; no immediate `reply` action is emitted for `I` or `T`; `T` remains in `Session.pendingUniques` and the phase stays `.initialized`.
- **Why:** so an interrupt for an in-flight request reaches the adapter while the original request stays pending for its normal reply.

### FS17 — interrupting an absent or settled unique replies `EAGAIN` to the interrupt requester

- **Actor:** a fake kernel harness sending `INTERRUPT` for a non-pending request.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Action.reply`.
- **Given:** an initialized session and an encoded `INTERRUPT` frame with header unique `I` whose body target is a never-dispatched unique; separately in the same scenario setup, a target unique that was dispatched and then settled via `Session.onReply` before the interrupt.
- **When:** call `Session.onMessage state interruptBytes` for each case.
- **Then:** each step emits exactly one `reply I (.error .again)` binding the replied unique to the interrupt request's header unique; no `interrupt` action is emitted; pending uniques and phase are unchanged.
- **Why:** so an interrupt that cannot match an in-flight request is told `EAGAIN` to the interrupt request itself.

### FS18 — `DESTROY` replies success empty, emits `close`, clears pending requests, and destroys

- **Actor:** a fake kernel harness sending `DESTROY` to an initialized session with pending work.
- **Boundary:** public `Session.onMessage`, `Session.phase`, `Session.pendingUniques`, and the `Action` stream.
- **Given:** an initialized session with at least two pending dispatched uniques, and an encoded `DESTROY` frame with header unique `U`.
- **When:** call `Session.onMessage state destroyBytes`.
- **Then:** the actions are exactly `[reply U (.ok .empty), close]` with the reply unique bound to the destroy frame's header unique; no reply is emitted for the previously pending uniques; `Session.pendingUniques next` is empty; `Session.phase next` is `.destroyed`.
- **Why:** so unmounting cleanly releases pending correlation and closes the session in one terminal step.

### FS19 — a destroyed session emits no action for later messages or replies

- **Actor:** a fake kernel harness sending messages and adapter replies after `DESTROY`.
- **Boundary:** public `Session.onMessage` and `Session.onReply`.
- **Given:** a session transitioned to `.destroyed` by a `DESTROY` step in this scenario's own setup, then a fresh valid encoded request with unique `U_msg` and a call to `Session.onReply` with a previously pending or arbitrary unique.
- **When:** call `Session.onMessage destroyedState msgBytes` and `Session.onReply destroyedState U result`.
- **Then:** each call returns an empty action list; the phase remains `.destroyed`; pending uniques remain empty.
- **Why:** so a destroyed session never emits further replies, dispatches, or close actions.

### FS20 — `ACCESS` dispatches once with a pending unique and replies empty

- **Actor:** a fake kernel harness sending an `ACCESS` request to an initialized session and returning an empty success reply.
- **Boundary:** public `Session.onMessage`, `Session.onReply`, `Session.pendingUniques`, `Session.phase`, `Action`, `Fuse.Op.encodeRequest`, `Fuse.Op.decodeRequest`, `Fuse.Op.encodeReply`, and `Fuse.Wire.decodeOutHeader`.
- **Given:** an initialized session and an encoded `ACCESS` request with unique `U`, nodeid `N`, and an `AccessIn` carrying a fixed mask and padding; a duplicate `ACCESS` frame reusing unique `U` with a distinct nodeid and body; and an `onReply` result `(.ok .empty)` for `U`.
- **When:** call `Session.onMessage` for the first `ACCESS` frame and then for the duplicate frame, call `Session.onReply U (.ok .empty)`, and call `encodeReply U (.ok .empty)`.
- **Then:** the first `onMessage` emits exactly one `Action.dispatch` whose request header and `.access` body equal the decoded request with both mask and padding bound to the supplied sample, sets `Session.pendingUniques` to `[U]`, keeps phase `.initialized`, and emits no reply; the duplicate emits exactly `Action.reply U (.error .inval)`, emits no second dispatch, keeps pending `[U]` and phase `.initialized`; `onReply` emits exactly `Action.reply U (.ok .empty)` binding the unique to `U` and the result to `.ok .empty`, clears `U` from pending to `[]`, and keeps phase `.initialized`; `encodeReply U (.ok .empty)` has length `16`, its decoded out header equals `{ len := 16, error := 0, unique := U }`, and its payload slice from offset 16 is empty.
- **Why:** so an ACCESS request reaches the adapter once, a duplicate in-flight unique is refused with `EINVAL`, and the empty success reply correlates to the requesting unique.

### FS21 — `INIT` negotiates the configured `flags2` intersection and `maxStackDepth`

- **Actor:** a fake kernel harness negotiating `INIT` against sessions with configured `supportedFlags2` and `maxStackDepth`.
- **Boundary:** public `Session.Config` (`supportedFlags2`, `maxStackDepth`), `Session.init`, `Session.onMessage`, `Action.reply`, `Reply.init`, `Fuse.Wire.passthroughFlags2`, `Fuse.Wire.InitIn`, and `Fuse.Wire.InitOut`.
- **Given:** a session configured with `supportedFlags2 := passthroughFlags2 ||| 0x4` (equal to `0x24`) and `maxStackDepth := 8`, and an encoded `INIT` request with unique `U`, kernel major 7, minor 50, `maxReadahead = 8192`, `flags = 0x7`, and kernel `flags2 = 0x34` (passthrough bit `32`, unsupported bit `16`, and supported bit `4`); separately a session with default `Config {}` and an encoded `INIT` request whose kernel `flags2` contains the passthrough bit `32` with unique `U2`.
- **When:** call `Session.onMessage` on each fresh session with its encoded `INIT` request.
- **Then:** the configured session emits exactly one `reply U (.ok (.init out))` whose `out.flags2` equals `kernel.flags2 &&& cfg.supportedFlags2 = 0x24` (the passthrough bit `32` is preserved and the unsupported bit `16` is cleared) and whose `out.maxStackDepth` equals `cfg.maxStackDepth = 8`; the default session emits exactly one `reply U2 (.ok (.init out))` whose `out.flags2` is `0` and whose `out.maxStackDepth` is `0`; in both cases the phase is `.initialized`, pending uniques are empty, and no other action is emitted.
- **Why:** so passthrough capability is negotiated strictly as the intersection of offered and supported `flags2` bits, the configured stack depth is carried in the reply, and default negotiation stays conservative with a zero tail.

### FS22 — `ACCESS` requires an exact 8-byte body and refuses short or overlong bodies with `EINVAL`

- **Actor:** a fake kernel harness sending short and overlong `ACCESS` request bodies behind valid headers.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, `Fuse.Op.decodeRequest`, `Fuse.Op.opcodeAccess`, and `Fuse.Wire.accessInSize`.
- **Given:** an initialized session and two frames with valid matching header lengths: one with unique `U_short`, opcode 34, and a 7-byte body (frame size 47), and one with unique `U_long`, opcode 34, and a 9-byte body (frame size 49).
- **When:** call `decodeRequest` on each frame and call `Session.onMessage` on the initialized session with each frame.
- **Then:** `decodeRequest` on the short frame yields `.error (.truncated 48 47)` binding the needed end `inHeaderSize + accessInSize = 48` to the required frame length and the available `47` to the frame size; `decodeRequest` on the overlong frame yields `.error (.malformed _)` and never `.ok` or `.truncated`; `Session.onMessage` on each frame emits exactly `Action.reply U_short (.error .inval)` or `Action.reply U_long (.error .inval)` respectively, emits no dispatch, keeps phase `.initialized`, and leaves pending uniques unchanged.
- **Why:** so an `ACCESS` body must be exactly 8 bytes and a short or overlong body behind a readable header is refused with `EINVAL` without reaching the adapter.

### FS23 — `ACCESS`/`OPEN`/`INIT` wire layout and constants match the active kernel header

- **Actor:** a FUSE adapter checking wire layouts and protocol constants against the active `<linux/fuse.h>` fixture.
- **Boundary:** the compiled `tests/abi/fuse_abi.c` output (`size.fuse_access_in`, `offset.fuse_access_in.mask`, `offset.fuse_access_in.padding`, `hex.fuse_access_in`, `const.FUSE_ACCESS`, `const.FUSE_PASSTHROUGH_FLAGS2`, and the existing `offset.fuse_open_out.backing_id`, `offset.fuse_init_out.flags2`, `offset.fuse_init_out.max_stack_depth`, and `offset.fuse_init_in.flags2` keys), public `Fuse.Wire` (`accessInSize`, `AccessIn`, `encodeAccessIn`, `decodeAccessIn`, `passthroughFlags2`, `OpenOut`, `InitOut`, `InitIn`), and `Fuse.Op.opcodeAccess`.
- **Given:** the ABI fixture compiled against the active `<linux/fuse.h>` with a `fuse_access_in` sample carrying mask `0x11223344` and padding `0x55667788`, constant lines derived from `FUSE_ACCESS` and `FUSE_PASSTHROUGH >> 32`, and the existing `OpenOut`, `InitOut`, and `InitIn` size/offset/sample lines.
- **When:** compile and run the fixture, parse its printed keys, decode and re-encode the `fuse_access_in` sample bytes with `Fuse.Wire`, and compare fixture sizes, offsets, and constants with the public `Fuse.Wire`/`Fuse.Op` values.
- **Then:** fixture `size.fuse_access_in` equals `accessInSize = 8`; fixture offsets equal `offset.fuse_access_in.mask = 0`, `offset.fuse_access_in.padding = 4`, `offset.fuse_open_out.backing_id = 12`, `offset.fuse_init_out.flags2 = 32`, `offset.fuse_init_out.max_stack_depth = 36`, and `offset.fuse_init_in.flags2 = 16`; `decodeAccessIn` of `hex.fuse_access_in` at offset 0 equals `AccessIn { mask := 0x11223344, padding := 0x55667788 }` binding both fields, and `encodeAccessIn` of that sample equals the fixture `hex.fuse_access_in` bytes; fixture `const.FUSE_ACCESS` equals `opcodeAccess` (both 34); fixture `const.FUSE_PASSTHROUGH_FLAGS2` equals `passthroughFlags2` (both 32); existing `OpenOut.backingId`, `InitOut.maxStackDepth`, `InitIn` 16-byte compat, and all other wire samples and ABI sizes remain green.
- **Why:** so the wire layouts and protocol constants the codecs expose match the active kernel header, and existing carries stay pinned.

### WS1 — initialized session dispatches every write operation once with decoded request and pending order

- **Actor:** a fake kernel harness driving session state through the public session API.
- **Boundary:** public `Fuse.Session.init`, `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, and the emitted `Action` list.
- **Given:** a fresh initialized session and ten canonical request frames in order: SETATTR (opcode 4, the 88-byte `SetattrIn` sample), WRITE (opcode 16, the 40-byte `WriteIn` sample with `size = 5` followed by 5 data bytes), CREATE (opcode 35, the 16-byte `CreateIn` sample followed by `"hello"` and one NUL), MKDIR (opcode 9, the 8-byte `MkdirIn` sample followed by `"dir"` and one NUL), UNLINK (opcode 10, `"a"` and one NUL), RMDIR (opcode 11, `"a"` and one NUL), RENAME (opcode 12, the 8-byte `RenameIn` sample followed by `"old"` NUL `"new"` NUL), RENAME2 (opcode 45, the 16-byte `Rename2In` sample followed by `"old"` NUL `"new"` NUL), FLUSH (opcode 25, the 24-byte `FlushIn` sample), and FSYNC (opcode 20, the 16-byte `FsyncIn` sample), carrying distinct uniques `3101` through `3110`, distinct nodeids `401` through `410`, `uid = 1000`, `gid = 1001`, and `pid = 1002`.
- **When:** call `Session.onMessage` once for each frame in that order, carrying the resulting state forward.
- **Then:** each call emits exactly one `dispatch request` and no `reply`, `forget`, `interrupt`, or `close` action; the dispatched `request` equals `decodeRequest` of the same frame in both `header` and `body`, its header equals the frame's decoded header, and its body is not `.unknown`; the dispatched body equals the corresponding typed sample (`.setattr` with the `SetattrIn` sample fields, `.write` with the `WriteIn` sample fields and data bytes, `.create` with the `CreateIn` sample and the name, `.mkdir` with the `MkdirIn` sample and the name, `.unlink` with `"a"`, `.rmdir` with `"a"`, `.rename` with the `RenameIn` sample and both names, `.rename2` with the `Rename2In` sample and both names, `.flush` with the `FlushIn` sample, `.fsync` with the `FsyncIn` sample); after step `k` the pending list equals the uniques of steps `1..k` in dispatch order, ending `[3101, 3102, 3103, 3104, 3105, 3106, 3107, 3108, 3109, 3110]`; the phase remains `.initialized`.
- **Why:** so every write operation reaches the adapter exactly once with its decoded request and stays correlated until answered, in arrival order.

### WS2 — a duplicate pending unique for a write operation replies `EINVAL` without dispatch

- **Actor:** a fake kernel harness reusing an in-flight request unique.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, and `Action.reply`.
- **Given:** an initialized session with a pending GETATTR request at unique `3201`, established by sending a canonical GETATTR frame (opcode 3, 16-byte `GetattrIn` body) and observing its dispatch and pending list; then for each of the ten write opcode frames from WS1 a frame reusing unique `3201` with a distinct nodeid and canonical body.
- **When:** call `Session.onMessage` for each duplicate-unique write frame; also dispatch a new WRITE frame at unique `3202` and then send a SETATTR frame reusing unique `3202`.
- **Then:** each duplicate-unique write frame emits exactly one `reply 3201 (.error .inval)`, emits no `dispatch`, leaves `Session.pendingUniques` equal to `[3201]`, and keeps the phase `.initialized`; the WRITE frame at `3202` dispatches and records `[3202]`, and the following SETATTR frame reusing `3202` emits exactly `reply 3202 (.error .inval)` with no dispatch and pending `[3202]`.
- **Why:** so a new write operation cannot overwrite an in-flight unique that still owes a reply.

### WS3 — a malformed WRITE body behind a readable header replies `EINVAL` without dispatch

- **Actor:** a fake kernel harness sending structurally invalid WRITE bodies behind valid headers.
- **Boundary:** public `Fuse.Op.decodeRequest`, `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, and `Action.reply`.
- **Given:** an initialized session and three opcode-16 frames whose header `len` equals the frame size: unique `3301` with a 39-byte zero body (frame size 79); unique `3302` with the 40-byte `WriteIn` sample declaring `size = 5` followed by only 2 data bytes (body 42, frame size 82); and unique `3303` with a `WriteIn` declaring `size = 2` followed by 5 data bytes (body 45, frame size 85).
- **When:** call `decodeRequest` and `Session.onMessage` for each frame.
- **Then:** the first frame decodes to `.error (.truncated 80 79)` binding the needed 40 + 40-byte fixed body to the frame size 79; the second and third decode to `.error (.malformed _)` and never `.ok`; each `onMessage` emits exactly `reply U (.error .inval)` for its own unique, emits no dispatch, leaves pending unchanged, and keeps the phase `.initialized`; malformed GETATTR frames (15-byte body, frame size 55; 17-byte body, frame size 57) and a LOOKUP frame missing its NUL terminator also decode to `.error` and reply `EINVAL` with no dispatch.
- **Why:** so malformed write framing is refused with a typed decode error and `EINVAL` without reaching the adapter.

### WS4 — `onReply` correlates write-operation results to existing reply variants and settles only pending uniques

- **Actor:** a fake kernel harness returning adapter outcomes for in-flight write requests.
- **Boundary:** public `Session.onMessage`, `Session.onReply`, `Session.pendingUniques`, `Session.phase`, `Action.reply`, `Fuse.Op.encodeReply`, `Fuse.Wire.decodeOutHeader`, and payload slices.
- **Given:** an initialized session that dispatches canonical SETATTR `3401`, MKDIR `3402`, UNLINK `3403`, RMDIR `3404`, RENAME `3405`, RENAME2 `3406`, FLUSH `3407`, and FSYNC `3408` frames with distinct nodeids; separately a canonical FLUSH frame at unique `3409`; and reply values `.ok (.entry sampleEntryOut)`, `.ok (.attr sampleAttrOut)`, `.ok .empty`, and `.error .rofs`.
- **When:** call `Session.onReply` out of dispatch order: `3402` with `.ok (.entry ...)`, `3401` with `.ok (.attr ...)`, then `3403` through `3408` with `.ok .empty`; separately send `3409` and settle it with `.error .rofs`; call `onReply` again for settled `3402` and for unknown `3499`; encode each of the four reply variants with `encodeReply` and decode the out-header and payload.
- **Then:** each of the eight dispatch steps emits exactly one `dispatch` with its decoded request and leaves pending equal to the prefix `[3401, …, U]` in order with phase `.initialized`; `onReply 3402` emits exactly `reply 3402 (.ok (.entry sampleEntryOut))` and removes only `3402`, leaving pending `[3401, 3403, 3404, 3405, 3406, 3407, 3408]`; `onReply 3401` emits exactly `reply 3401 (.ok (.attr sampleAttrOut))` and removes only `3401`; each later empty reply emits exactly `reply U (.ok .empty)` and removes only its unique, ending pending `[]` and phase `.initialized`; `onReply 3409 (.error .rofs)` emits exactly `reply 3409 (.error .rofs)` and clears pending; duplicate `3402` and unknown `3499` emit `[]` and leave pending and phase unchanged; `encodeReply 3401 (.ok (.attr sampleAttrOut))` has length `outHeaderSize + attrOutSize = 120`, header `{ len := 120, error := 0, unique := 3401 }`, and payload equal to `encodeAttrOut sampleAttrOut`; `encodeReply 3402 (.ok (.entry sampleEntryOut))` has length `16 + entryOutSize = 144`, header `{ len := 144, error := 0, unique := 3402 }`, and payload equal to `encodeEntryOut sampleEntryOut`; `encodeReply 3403 (.ok .empty)` has length 16, header `{ len := 16, error := 0, unique := 3403 }`, and empty payload; `encodeReply 3409 (.error .rofs)` has length 16, header `{ len := 16, error := -30, unique := 3409 }`, and empty payload.
- **Why:** so results for write operations answer the requesting unique exactly once with the existing attr, entry, empty, and error reply variants, and stray or duplicate outcomes emit nothing.

### WS5 — `onReply` and reply framing for WRITE and CREATE reply variants

- **Actor:** a fake kernel harness returning WRITE and CREATE adapter outcomes.
- **Boundary:** public `Session.onMessage`, `Session.onReply`, `Session.pendingUniques`, `Session.phase`, `Action.reply`, `Fuse.Op.encodeReply`, `Fuse.Wire.decodeOutHeader`, `decodeWriteOut`, `encodeWriteOut`, `decodeEntryOut`, `decodeOpenOut`, `encodeEntryOut`, and `encodeOpenOut`.
- **Given:** an initialized session; a canonical WRITE frame at unique `3501` with `WriteIn` `{ size = 5 }` and data `[0x10, 0x20, 0x30, 0x40, 0x55]`; a canonical CREATE frame at unique `3502` with the 16-byte `CreateIn` sample and name `"hello"`; the reply payloads `WriteOut { size := 0x11223344, padding := 0x55667788 }`, `EntryOut` sample, and `OpenOut` sample.
- **When:** dispatch both frames, call `Session.onReply 3501 (.ok (.write wsWriteOut))`, call `onReply 3501` again, call `Session.onReply 3502 (.ok (.create sampleEntryOut sampleOpenOut))`, call `onReply 3599` for an unknown unique, and encode both success replies with `encodeReply` and decode their out-headers and payloads.
- **Then:** each dispatch emits exactly one `dispatch` with its decoded request and pending reaches `[3501, 3502]`; `onReply 3501 (.ok (.write wsWriteOut))` emits exactly `reply 3501 (.ok (.write wsWriteOut))`, removes only `3501`, and leaves pending `[3502]`; duplicate `3501` emits `[]` with pending `[3502]`; `onReply 3502 (.ok (.create sampleEntryOut sampleOpenOut))` emits exactly `reply 3502 (.ok (.create sampleEntryOut sampleOpenOut))` and leaves pending `[]` and phase `.initialized`; unknown `3599` emits nothing; `encodeReply 3501 (.ok (.write wsWriteOut))` has length `outHeaderSize + writeOutSize = 24`, header `{ len := 24, error := 0, unique := 3501 }`, and an 8-byte payload equal to `encodeWriteOut wsWriteOut` that decodes with `decodeWriteOut` at offset 0 to exactly `wsWriteOut`; `encodeReply 3502 (.ok (.create sampleEntryOut sampleOpenOut))` has length `outHeaderSize + entryOutSize + openOutSize = 160`, header `{ len := 160, error := 0, unique := 3502 }`, and a 144-byte payload equal to `encodeEntryOut sampleEntryOut ++ encodeOpenOut sampleOpenOut` whose first 128 bytes decode with `decodeEntryOut` at offset 0 to `sampleEntryOut` and whose bytes from offset `entryOutSize = 128` decode with `decodeOpenOut` to `sampleOpenOut`.
- **Why:** so WRITE and CREATE replies correlate to their requesting unique and carry their write-out and entry-plus-open payloads with exact framing.

### WS6 — `INIT`, `FORGET`, `INTERRUPT`, `DESTROY`, and phase behavior are preserved around pending write uniques

- **Actor:** a fake kernel harness exercising session lifecycle operations while a write request is pending.
- **Boundary:** public `Session.init`, `Session.onMessage`, `Session.onReply`, `Session.pendingUniques`, `Session.phase`, and the emitted `Action` list.
- **Given:** a fresh uninitialized session and an initialized session; a canonical WRITE frame at unique `3600`; a canonical WRITE frame at unique `3601`; an INTERRUPT frame at unique `3602` with body target `3601`; a FORGET frame at unique `3603` with header nodeid `3604` and body `nlookup = 7`; a second INIT frame at unique `3605`; a DESTROY frame at unique `3606`; and a post-DESTROY WRITE frame at unique `3607`.
- **When:** send the WRITE frame `3600` to the fresh session; send the WRITE frame `3601`, the INTERRUPT frame, the FORGET frame, the second INIT frame, and the DESTROY frame to the initialized session in that order; then send the WRITE frame `3607` and call `Session.onReply 3601 (.ok .empty)` on the destroyed session.
- **Then:** the fresh session emits exactly `reply 3600 (.error .io)` with no dispatch, phase `.uninitialized`, and pending `[]`; the initialized session dispatches `3601` with its decoded WRITE request and pending `[3601]`; INTERRUPT emits exactly `interrupt 3601` with pending `[3601]`; FORGET emits exactly `forget 3604 7` with pending `[3601]`; the second INIT emits exactly `reply 3605 (.error .io)` with no dispatch, pending `[3601]`, phase `.initialized`, and unchanged configuration; DESTROY emits exactly `[reply 3606 (.ok .empty), close]`, clears pending to `[]`, and sets phase `.destroyed`; the post-DESTROY message and reply each emit `[]` with pending `[]` and phase `.destroyed`.
- **Why:** so write operations integrate with the existing initialization, interrupt, forget, destroy, and phase gating without changing their behavior.

### WS7 — remaining out-of-scope opcodes reply `ENOSYS` without dispatch, paired with a recognized extended dispatch

- **Actor:** a fake kernel harness sending remaining out-of-scope opcodes and a recognized extended request to an initialized session.
- **Boundary:** public `Fuse.Op.decodeRequest`, `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, `Action`, and raw request frames.
- **Given:** an initialized session; raw frames with valid headers whose `len` equals the frame size for remaining out-of-scope opcodes `31`, `32`, `33`, `37`, `39`, `40`, `48`, `49`, `50`, and `51`, with uniques `3701` through `3710` and body bytes `[0x78, 0x00]`; and a paired canonical LINK frame at unique `3711` (opcode `13`) whose body is an 8-byte `fuse_link_in` followed by the non-empty name `l` and one NUL byte.
- **When:** call `decodeRequest` and `Session.onMessage` for each remaining out-of-scope frame, then call `decodeRequest` and `Session.onMessage` for the paired LINK frame.
- **Then:** each remaining out-of-scope frame decodes to `.ok request` whose body equals `RequestBody.unknown opcode`, and `onMessage` emits exactly `reply unique (.error .nosys)` with no dispatch, unchanged pending, and phase `.initialized`; the paired LINK frame decodes to `.ok request` whose header binds unique `3711` and opcode `13` and whose body is not `.unknown`, and `onMessage` emits exactly `[dispatch request]` for that decoded request, records pending `[3711]`, emits no reply, and keeps phase `.initialized`.
- **Why:** so opcodes outside the supported operation set remain refused session-level with `ENOSYS` while the recognized LINK operation dispatches normally.

### XS1 — initialized session dispatches every extended operation, correlates replies, and preserves unknown-opcode `ENOSYS`

- **Actor:** a fake kernel harness driving the pure session state machine through raw request frames.
- **Boundary:** public `Session.init`, `Session.onMessage`, `Session.onReply`, `Session.pendingUniques`, `Session.phase`, `Action`, `Fuse.Request`, and `Fuse.RequestBody`; raw frames built with `Fuse.Wire.encodeInHeader` and fixed kernel-layout body bytes.
- **Given:** an initialized session that negotiated `Fuse.setxattrExt` (both `supportedFlags` and the INIT flags carry bit 29) and raw frames for all 14 extended opcodes in order — READLINK (`5`, empty body), SYMLINK (`6`, name `a` and target `b` each NUL-terminated), MKNOD (`8`, 16-byte `MknodIn` plus name `n` and NUL), LINK (`13`, 8-byte `LinkIn` plus name `l` and NUL), SETXATTR (`21`, 16-byte extended `SetxattrIn` with declared size `1` plus name `a` and value byte `0x55`), GETXATTR (`22`, 8-byte `GetxattrIn` plus name `a` and NUL), LISTXATTR (`23`, 8-byte `GetxattrIn`), REMOVEXATTR (`24`, name `a` and NUL), FSYNCDIR (`30`, 16-byte `FsyncIn`), FALLOCATE (`43`, 32-byte `FallocateIn`), READDIRPLUS (`44`, 40-byte `ReadIn`), LSEEK (`46`, 24-byte `LseekIn`), COPY_FILE_RANGE (`47`, 56-byte `CopyFileRangeIn`), and STATX (`52`, 24-byte `StatxIn`) — with uniques `5101` through `5114` and nodeids `601` through `614`, each header `len` equal to the frame size; an `onReply` result `(.ok .empty)` for unique `5107`; and an unknown-opcode frame at unique `5199` with opcode `99` and body bytes `[0x78, 0x00]`.
- **When:** call `Session.onMessage` once for each extended frame in that order carrying the state forward, call `Session.onReply 5107 (Except.ok Reply.empty)`, and call `Session.onMessage` with the unknown-opcode frame.
- **Then:** each extended frame emits exactly one `Action.dispatch request` and no reply, forget, interrupt, or close action, with `request.header.unique`, `request.header.opcode`, and `request.header.nodeid` bound to the frame values and `request.body` not `.unknown _`, and `Session.pendingUniques` equals the dispatch-order prefix; after the sequence pending equals `[5101, …, 5114]` in arrival order; `Session.onReply 5107 (.ok .empty)` emits exactly `reply 5107 (.ok .empty)` and removes only `5107`, leaving `[5101, …, 5106, 5108, …, 5114]`; the unknown-opcode frame emits exactly `reply 5199 (.error .nosys)` with no dispatch, unchanged pending, and `Session.phase` `.initialized`.
- **Why:** so every extended operation reaches the adapter once with its decoded request and correlated unique, and unknown opcodes still receive `ENOSYS`.

### XS2 — malformed extended request bodies reply `EINVAL` without dispatch

- **Actor:** a fake kernel harness sending structurally invalid extended request bodies behind readable headers.
- **Boundary:** public `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, `Fuse.Op.decodeRequest`, `Action`, and raw request frames.
- **Given:** an initialized session with no `FUSE_SETXATTR_EXT` flag negotiated and raw frames with valid headers whose `len` equals the frame size and malformed bodies for the extended opcodes: short fixed prefixes — 7-byte `LinkIn` at `13`, 23-byte `LseekIn` at `46`, 55-byte `CopyFileRangeIn` at `47`, 31-byte `FallocateIn` at `43`, 15-byte `FsyncIn` at `30`, 39-byte `ReadIn` at `44`, 7-byte `GetxattrIn` at `22`, 15-byte `MknodIn` at `8`, 7-byte `GetxattrIn` at `23`, 23-byte `StatxIn` at `52`, and a 7-byte SETXATTR body at `21` (checked against the 8-byte compat prefix); structural defects — missing, empty, or trailing names for MKNOD (`8`), LINK (`13`), SYMLINK (`6`), GETXATTR (`22`), and REMOVEXATTR (`24`), wrong declared xattr value size or trailing bytes after the value for SETXATTR (`21`) in the 8-byte compatibility layout, a non-empty READLINK (`5`) body, and overlong fixed bodies for LISTXATTR (`23`), FSYNCDIR (`30`), FALLOCATE (`43`), READDIRPLUS (`44`), LSEEK (`46`), COPY_FILE_RANGE (`47`), and STATX (`52`); each frame carries its own distinct unique.
- **When:** call `decodeRequest` and `Session.onMessage` on the initialized session for each malformed frame.
- **Then:** for each short fixed prefix `decodeRequest` returns `.error (.truncated needed available)` binding `needed` to the exact required end offset of the checked fixed prefix (`48` for a 7-byte body, `56` for a 15-byte body, `64` for a 23-byte body, `72` for a 31-byte body, `80` for a 39-byte body, and `96` for a 55-byte body) and `available` to the frame size; for each structural defect `decodeRequest` returns `.error (.malformed _)` and never `.ok`; and for every frame `Session.onMessage` emits exactly `reply unique (.error .inval)` for that frame's unique, emits no dispatch, leaves `Session.pendingUniques` unchanged, and keeps `Session.phase` `.initialized`.
- **Why:** so a malformed extended request body behind a readable header is refused with `EINVAL` without reaching the adapter.

### XS3 — an unnegotiated session dispatches a legacy 8-byte SETXATTR with a >=8-byte name exactly

- **Actor:** a fake kernel harness driving `Fuse.Session` and `Fuse.Mem` through raw request frames.
- **Boundary:** public `Fuse.Session.init`, `Session.onMessage`, `Session.pendingUniques`, `Session.phase`, `Action.dispatch`/`Action.reply`, `Fuse.Op.encodeRequest` for INIT frames, `Fuse.Wire.encodeInHeader`, `Fuse.Op.encodeGetxattrIn`/`encodeSetxattrIn` for frame bodies, and `Fuse.Mem.handleRequest` over `Fuse.Mem.empty`/`putBaseEntry`; public `RequestBody.setxattr` and `SetxattrIn`.
- **Given:** a session initialized with `supportedFlags := 0` and an INIT frame carrying no `FUSE_SETXATTR_EXT` bit; a raw legacy 8-byte SETXATTR frame (opcode `21`) whose compat header is `{ size = 3, flags = 0 }` followed by NUL-terminated name `user.smoke` (10 bytes) and value bytes `[0x76, 0x61, 0x6c]`; a writable root `Fuse.Mem` entry bound to nodeid `1`; and, in the same group, a negotiated control session (supported and offered `FUSE_SETXATTR_EXT`) receiving the 16-byte extended frame with the same name and value, and an unnegotiated session receiving a legacy compat frame with short name `u`.
- **When:** call `Session.onMessage` with the legacy frame, apply the dispatched request to the Mem state with `Fuse.Mem.handleRequest`, then send a `GETXATTR` request for `user.smoke` with size `3`; separately send the extended frame to the negotiated session and the short-name frame to the unnegotiated session.
- **Then:** the unnegotiated session emits exactly one `Action.dispatch` and no reply, pending `[6001]`, phase `.initialized`, with dispatched body `.setxattr { size := 3, flags := 0, setxattrFlags := 0, padding := 0 } "user.smoke" [0x76, 0x61, 0x6c]` binding the fields, exact name, and exact value; applying that request to Mem returns `.ok .empty` and the `GETXATTR` follow-up returns `.ok (.data [0x76, 0x61, 0x6c])`; the negotiated extended control dispatches the exact 16-byte `.setxattr` body with `"user.smoke"` and value; the short-name compat control dispatches the exact compat body with name `u` and value.
- **Why:** so a legacy 8-byte SETXATTR frame whose name is eight or more bytes decodes and applies without the extended layout truncating the name.

### XS4 — negotiated flags select one SETXATTR layout and refuse a mismatched frame

- **Actor:** a fake kernel harness driving `Fuse.Session` through raw INIT and SETXATTR frames.
- **Boundary:** public `Fuse.Session.init`, `Session.onMessage`, `Config.supportedFlags`, `Action.reply`/`Action.dispatch`, `Fuse.Op.encodeRequest` for INIT frames, `Fuse.Wire.encodeInHeader`, `Fuse.Op.encodeGetxattrIn`/`encodeSetxattrIn`, and observable INIT reply flags from `InitOut`.
- **Given:** INIT negotiation configurations pairing `supportedFlags := 536870912` or `0` with kernel INIT flags offering or omitting bit `29`; an initialized session that negotiated the bit and receives both a 16-byte extended SETXATTR control and a legacy 8-byte compat frame with name `user.smo` (exactly 8 bytes; names longer than 8 bytes are structurally valid 16-byte extended bodies under the negotiated layout); and an unnegotiated initialized session that receives a canonical 16-byte extended frame with name `user.smoke` and a legacy short-name compat frame `u`. The negotiated-extension legacy mismatch frame uses the exactly-8-byte name `user.smo`, because names longer than 8 bytes are structurally valid 16-byte extended bodies under the negotiated layout.
- **When:** send each INIT frame and inspect the reply `InitOut.flags`, then send each SETXATTR frame to its matching session and inspect the emitted actions and pending list.
- **Then:** the INIT reply flags equal `kernel.flags &&& supportedFlags` — `0` when the bit is unoffered, `536870912` when supported and offered, and `0` when unsupported; the negotiated extended control emits one dispatch with the exact extended `.setxattr` fields, name, and value; the negotiated session receiving the legacy 8-byte frame with name `user.smo` emits exactly `reply 6112 (.error .inval)` with no dispatch and unchanged pending `[]`; the unnegotiated session receiving the extended frame emits exactly `reply 6113 (.error .inval)` with no dispatch and unchanged pending `[]`; and the unnegotiated short-name compat control dispatches the exact compat body with name `u` and value.
- **Why:** so the session's negotiated INIT flags select exactly one SETXATTR layout and refuse structurally mismatched frames without dispatching them.

### XS5 — session state records the negotiated INIT flags for request layout selection

- **Actor:** a fake kernel harness inspecting `Fuse.Session.State` after INIT negotiation.
- **Boundary:** public `Fuse.Session.init`, `Session.onMessage`, `Session.State.negotiatedFlags`, `Config.supportedFlags`, `Fuse.setxattrExt`, and `InitOut.flags` in the reply.
- **Given:** a fresh uninitialized `Session.init {}` state; and INIT negotiated with `supportedFlags := Fuse.setxattrExt` and INIT flags either `0` or `Fuse.setxattrExt`, plus `supportedFlags := 0` with INIT flags `Fuse.setxattrExt`.
- **When:** inspect `State.negotiatedFlags` before INIT and after each INIT step, and compare it with the negotiated reply `InitOut.flags`.
- **Then:** `State.negotiatedFlags` is `0` before INIT, is `0` when the kernel does not offer the bit or the session does not support it, equals `Fuse.setxattrExt` (`536870912`, bit 29) when both sides negotiate it, and agrees with the INIT reply `flags` on the offered-and-supported case.
- **Why:** so an initialized session retains the negotiated init flags that strictly choose the request layouts it decodes.
