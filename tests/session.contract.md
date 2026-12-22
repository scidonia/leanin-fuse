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
