# Combined integration behavior contracts

Behavior of the combined dynamic and write-support tree at the public `Fuse`,
`LeanInFuse`, and `LeanInFuseDevice` boundaries and at the repository's static pin and
documentation boundary. Each scenario names its actor, the public boundary it crosses, the
observable outcome, and why it matters.

## IN1 — Combined Provider/Mem/Projection snapshot-pinned reads versus live writable writes

- **Actor:** an integrator or CI job exercising the public pure `Fuse.Provider`, `Fuse.Mem`,
  and `Fuse.Projection` models of the combined tree.
- **Boundary:** stdout and exit status of the `leanin-fuse-integration-check` executable
  built and run by `tests/integration/run.sh`; cases call `Fuse.Mem.handleRequest`,
  `Fuse.Mem.installSnapshot`, `Fuse.Mem.refreshSnapshot`, `Fuse.Mem.isRetiredNodeId`,
  `Fuse.Mem.nodeId?`, `Fuse.Provider.Snapshot.resolve`/`cacheEntry?`/`list`, and
  `Fuse.Projection.HandleTable` and `VirtualContent` operations on in-memory state.
- **Given:** a scope `{ uid := 1000, gid := 2000 }`, a writable directory `/dir`, a writable
  virtual file `/dir/note` with content `[1,2,3]`, a non-writable virtual sibling `/dir/plain`
  with content `[9,9]`, per-scope cache entries for both files, and an installed per-scope
  generation-1 snapshot.
- **When:** run the combined integration check executable; for each case observe
  `ok   IN1 (10 cases)` / `FAIL IN1/...` and exit status. The cases exercise:
  `read-handle-pins-pre-write-content`, `live-write-mutates-provider-not-snapshot`,
  `refresh-report-changed-path-and-generation`, `retired-id-and-fresh-id-after-write`,
  `unchanged-sibling-pinned-id-and-cache`, `unlink-refresh-removed-noent`,
  `resolve-propagates-writable`, `synthetic-metadata-not-writable`,
  `refused-write-state-unchanged`, and `retired-ids-not-reused`.
- **Then:**
  1. a read-intent `OPEN` + `READ` of `/dir/note` opened before a write continues to return
     the pre-write bytes `[1,2,3]` after a write-intent `OPEN` + `WRITE` of `[7,7,7]` through a
     writable handle mutates the live provider state;
  2. the installed snapshot still resolves `/dir/note` to its pre-write content and generation
     `1`, while the live provider resolves the written content;
  3. an explicit `Fuse.Mem.refreshSnapshot` after the write returns a report whose `changed`
     and `invalidatedCache` both name `["dir","note"]` and whose generation increments once
     to `2`;
  4. the old `/dir/note` node id is retired, its binding is removed, and a later resolution
     allocates a fresh non-retired id bound to the path;
  5. the unchanged sibling `/dir/plain` keeps its node id and its cache entry across the
     refresh;
  6. after `UNLINK` of `/dir/note` and refresh, the removed path names `["dir","note"]`, the
     old node id is retired, and a new lookup returns `ENOENT`;
  7. resolution propagates `writable` as `true` for `/dir/note` and `false` for `/dir/plain`;
  8. the synthetic `.metadata.json` target resolves with its rendered metadata content and
     `writable = false`;
  9. a write-intent `OPEN` of non-writable `/dir/plain` replies `EROFS` and leaves the whole
     `Mem.State` unchanged;
  10. a second content change and refresh retires the previously allocated id and never reuses
      any retired id.
- **Why:** so snapshot-pinned reads remain isolated from live writes, while explicit refresh,
  cache invalidation, node-id retirement, and writable propagation behave consistently in the
  combined model.

## IN2 — Combined Wire/Op/Session write protocol and notification framing

- **Actor:** an integrator or CI job exercising the public `Fuse.Wire`, `Fuse.Op`, and
  `Fuse.Session` codecs and state machine of the combined tree.
- **Boundary:** stdout and exit status of `leanin-fuse-integration-check`; cases call
  `Fuse.Op.encodeRequest`/`decodeRequest`/`encodeReply`, `Fuse.Op.encodeNotification`/
  `decodeNotification`/`validateInvalidation`, `Fuse.Session.init`/`onMessage`/`onReply`/
  `notificationFrame`/`notificationsNegotiated`, and `Fuse.Wire` out-header and payload
  codecs on fixed byte arrays and typed records.
- **Given:** an initialized session negotiated at minor `34`, fixed `WriteIn` fields and
  data bytes `[0x10,0x20,0x30,0x40,0x55]`, a fixed `WriteOut`, fixed write-operation request
  bodies (`WRITE`, `SETATTR`, `CREATE`, `MKDIR`, `UNLINK`, `RMDIR`, `RENAME`, `RENAME2`,
  `FLUSH`, `FSYNC`), and entry/inode invalidation values.
- **When:** run the combined integration check executable; for each case observe
  `ok   IN2 (10 cases)` / `FAIL IN2/...` and exit status. The cases exercise:
  `write-request-roundtrip-fields-and-bytes`, `session-dispatch-write-pending`,
  `duplicate-unique-write-inval`, `write-reply-frame`, `write-bodies-roundtrip`,
  `entry-notification-trailing-nul`, `inode-notification-frame`,
  `invalid-notification-refused`, `notification-unavailable-and-minor11`, and
  `write-and-notification-coexist`.
- **Then:**
  1. the encoded `WRITE` request decodes to `RequestBody.write writeIn data`, binding every
     header field and every data byte;
  2. `Session.onMessage` emits exactly `.dispatch request` and records the unique as pending;
  3. a duplicate unique for a write request replies `EINVAL` without adding a pending entry;
  4. `Session.onReply unique (.ok (.write writeOut))` emits `.reply unique (.ok (.write
     writeOut))`, and `Fuse.Op.encodeReply` produces a frame whose out-header binds `unique`,
     `error = 0`, and `len = 16 + 8` and whose payload decodes to `WriteOut`;
  5. every write-operation request body round-trips through the canonical request encoder and
     checked decoder unchanged;
  6. an entry notification frame has out-header `len = 16 + 16 + namelen + 1`, `error =
     notifyInvalEntry`, `unique = 0`, payload `parent`, `namelen`, `flags = 0`, the exact name
     bytes, one trailing NUL byte at the final position, and decodes back to the typed
     invalidation;
  7. an inode notification frame has out-header `len = 16 + 24`, `error = notifyInvalInode`,
     `unique = 0`, payload `ino`/`off`/`len`, and decodes back to the typed invalidation;
  8. invalid entry and inode invalidations are refused with their exact typed
     `InvalidationError` values and produce no frame;
  9. notification emission is refused with `unavailable` when uninitialized or destroyed,
     `protocolUnsupported` at minor 11, and accepted at minor 12 or higher;
  10. a pending write reply and valid entry/inode notification frames coexist in one
      initialized session, with notification encoding leaving session phase and pending
      state unchanged.
- **Why:** so write requests and replies use the same complete codecs as read operations while
  notification framing keeps the kernel ABI's trailing-NUL entry payload and session gating.

## IN3 — Combined async Pump, dynamic emission, and ENOENT notification-write suppression

- **Actor:** an integrator or CI job exercising the combined `LeanInFuseDevice.Pump` async
  handler, dynamic `Hooks.onPump`/sink emission, and ordered-writer ENOENT behavior over
  deterministic scripted sources.
- **Boundary:** stdout and exit status of `leanin-fuse-integration-check`; cases construct
  `Pump.new`, `Pump.Hooks`, a `LeanInFuseDevice.ScriptedSource` pair, and
  `Pump.Handler.ofIO`, run `Pump.runAsync` on the LeanIn runtime, invoke
  `Pump.emitInvalidations`/`Pump.toSink`, and inspect scripted write captures,
  `Dynamic.EmissionSummary`, and returned `Pump.Error` values.
- **Given:** deterministic in-memory scripted fuse and stop sources, fixed `INIT` and
  `GETATTR` request frames, fixed entry/inode invalidations, scripted write outcomes carrying
  `ENOENT`, `EIO`, or a short accepted count, and a synchronous handler wrapped by
  `Pump.Handler.ofIO`.
- **When:** run the combined integration check executable; for each case observe
  `ok   IN3 (9 cases)` / `FAIL IN3/...` and exit status. The cases exercise:
  `async-handler-ofio-and-onstart-order`, `dynamic-emission-from-onpump-sink`,
  `ordered-writer-reply-then-notification`,
  `notification-enoent-suppressed-later-frames-continue`, `aborted-request-enoent-dropped`,
  `notification-non-enoent-fatal`, `notification-short-write-fatal`,
  `emission-summary-and-suppression-reasons`, and `shutdown-drains-emitter-and-sources`.
- **Then:**
  1. one pump run accepts a `Handler.ofIO` handler and records the lifecycle hooks once each
     (`onFuseSource`, `onPump`, `onStart`, `onShutdown`), serves a request, writes its complete
     reply frame, and closes both sources once;
  2. `Hooks.onPump` captures the live pump and `Pump.toSink` accepts a valid entry
     invalidation, reporting `emitted = 1` with no suppressions and writing a complete
     unique-0 notification frame decoding to that invalidation;
  3. a handler reply frame and a later notification frame are written in input order through
     the single ordered writer;
  4. a scripted `ENOENT` write failure on a notification frame suppresses only that head
     frame; the following queued notification and later reply are still written and the pump
     returns ok;
  5. a scripted `ENOENT` failure on a reply frame, as for a request that was aborted, drops only
     that reply; the reply to the next request is still written and the pump returns ok;
  6. a scripted non-`ENOENT` (`EIO (-5)`) failure on a notification frame returns typed
     `Pump.Error.writeFailed` naming `EIO (-5)` and drops later frames;
  7. a scripted short write on a notification frame returns typed
     `Pump.Error.shortWrite` with the exact frame length and accepted count `7`, dropping
     later frames;
  8. emission from an uninitialized pump suppresses entries as `unavailable`, invalid entries
     are suppressed with their typed validation reasons while a valid entry is emitted, and a
     minor-11 pump suppresses entries as `protocolUnsupported`;
  9. shutdown drains the emitter and reply queue, closes both sources once, reports final
     `inFlight = 0`, `queuedReplies = 0`, and empty `pendingUniques`, and an emission after
     shutdown is suppressed as `unavailable` with no additional write.
- **Why:** so the combined async handler, dynamic notification emission, and ordered writer
  preserve complete frames, typed errors, and the benign notification ENOENT suppression rule.

## IN4 — Combined read and writable passthrough, EPERM mapping/rollback, and userspace writes

- **Actor:** an integrator or CI job exercising the combined `LeanInFuseDevice.Passthrough`
  mixed backing/virtual handler and `Backing`/`Shim` write surface over deterministic fake
  backing platforms.
- **Boundary:** stdout and exit status of `leanin-fuse-integration-check`; cases build
  `Backing.Adapter` over an injected `Backing.Platform` with deterministic `ioctl`,
  `openBacking`, and `closeBacking` closures and header-derived `Shim.Abi` values, create a
  `Fuse.Mem.State` with read-only backing, writable backing, and writable virtual entries,
  then call `Passthrough.handlerWithStats` and inspect replies, `StatsCell.snapshot`,
  `Backing.Adapter.snapshot`, and platform observations.
- **Given:** a fake platform scripting backing descriptor `101`, kernel backing id `21`, close
  success, `EPERM = 1` backing-open failure, or no platform contact; a `Mem.State` with
  read-only backing, writable backing, and writable virtual entries; and an in-memory
  `Std.Mutex Fuse.Mem.State`.
- **When:** run the combined integration check executable; for each case observe
  `ok   IN4 (9 cases)` / `FAIL IN4/...` and exit status. The cases exercise:
  `read-passthrough-open-and-stats`, `writable-backing-open-and-stats`,
  `write-intent-refusals-no-platform-contact`, `eperm-registration-perm-rollback`,
  `userspace-virtual-write-continues`, `unnegotiated-passthrough-perm`,
  `release-closes-kernel-id`, `backing-read-enosys-stats`, and `errno-mapping`.
- **Then:**
  1. a read-intent `OPEN` of a read-only backing entry registers kernel id `21` through the
     fake platform and replies `openFlags = abi.fopenPassthrough` with `backingId = 21`,
     incrementing `opensBacking` and not `opensBackingWritable`, with the adapter recording
     one entry and the platform recording one open, one backing-open ioctl, one close of
     descriptor `101`, and no close ioctl;
  2. a write-intent `OPEN` of a writable backing entry is intercepted, replies
     `FOPEN_PASSTHROUGH` with kernel id `21`, increments both `opensBacking` and
     `opensBackingWritable`, and binds the node in the adapter and platform;
  3. write-intent `OPEN` refusals on writable backing entries reply their exact errno
     (`O_TRUNC` -> `EROFS`, `.deny .perm` -> `EPERM`, `.deny .acces`/`.mode` -> `EACCES`),
     increment `backingWriteRefusals` per request, make zero platform calls, and leave every
     `Mem.State` unchanged with no handles;
  4. a backing-open ioctl `EPERM` failure replies `EPERM`, rolls back the allocated Mem handle
     while keeping the monotonic `nextFh` increment, records one adapter and handler register
     failure with no adapter entry, and shows the platform's one open, one ioctl, and one
     descriptor close;
  5. a write-intent `OPEN` of a writable virtual file opens userspace (`openFlags = 0`,
     `backingId = 0`), two `WRITE` requests and subsequent `READ`s return the byte-exact
     mutated content `hXYZo` then `hXYZo!`, and the handler counts `opensVirtual = 1`,
     `writeRequests = 2`, and `userspaceWrites = 2` with zero platform contact;
  6. an unnegotiated adapter refuses a write-intent backing `OPEN` with `EPERM` and records
     the refusal with zero platform calls;
  7. `RELEASE` of a read-passthrough handle closes the kernel backing id with the
     header-derived close ioctl value `21`, increments `releases` and `kernelCloses`, clears
     adapter entries and handles, and replies `.ok .empty`;
  8. a `READ` on a backing passthrough handle replies `ENOSYS`, increments `readsBacking` and
     not `readsVirtual`, leaves `Mem.State` unchanged, and makes no additional platform calls;
  9. `Passthrough.errnoToFuse` maps `1` -> `perm`, `2` -> `noent`, `21` -> `isdir`,
     `22` -> `inval`, `95` -> `notsupp`, and other errnos (including `5` and `0`) -> `io`.
- **Why:** so the combined device layer keeps read passthrough intact, authorizes and rolls
  back writable backing opens before or at platform contact, and delegates writable virtual
  writes to userspace with exact statistics.

## IN5 — Combined LeanIn `v0.35.0` pin census across manifests, audits, contracts, and docs

- **Actor:** an integrator or CI job running the static pin audit phase of
  `tests/integration/run.sh`.
- **Boundary:** stdout and exit status of the static `IN5` phase of
  `tests/integration/run.sh`, reading tracked worktree files: every LeanIn-dependent
  `lakefile.lean` and `lake-manifest.json`, owned audit scripts and their pin assertions,
  contract expectations, and owned documentation.
- **Given:** the combined worktree with nine LeanIn-dependent directories
  (`packages/leanin-fuse`, `packages/leanin-fuse-device`, `examples/cached-projection`,
  `examples/writable-projection`, `examples/dynamic-projection`, `tests/dynamic`,
  `tests/mounted`, `tests/writable-mounted`, `tests/extended-mounted`) and temporary
  detector-control fixtures under `mktemp -d` outside the repository.
- **When:** run `tests/integration/run.sh`; observe its static phase printing
  `ok IN5/<label>` lines, a final `ok IN5 (5 checks)` line, and exit status. The checks are
  `manifests-exist-and-pin-v0.35.0`, `no-stale-pin-in-pins-audits-contracts-docs`,
  `audit-pin-assertions-target-v0.35.0`, `stale-pin-detector-affirmative-control`, and
  `final-tree-zero-stale-pins`.
- **Then:**
  1. all nine directories, including `tests/extended-mounted`, contain a `lakefile.lean` with
     the exact line
     `require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"` and a
     `lake-manifest.json` with `"rev": "919801f4aae2acb81992d727fce05d5dc84fe33e"` and
     `"inputRev": "v0.35.0"`;
  2. no stale LeanIn pin tag or revision appears in those lakefiles/manifests, in owned
     contract expectations, or in owned documentation;
  3. every owned audit script with pin assertions targets `v0.35.0` and its revision and
     keeps no affirmative old-pin assertion;
  4. the same stale-pin detector (including the just-superseded old pin tag and old revision
     tokens and every earlier pin tag and revision) matches a temporary fixture containing a
     stale tag or revision and matches nothing in a temporary clean fixture naming `v0.35.0`;
     the stale-pin scan exempts only the fenced JSON manifest block in `ROADMAP.md` section 12
     and scans every other file and region;
  5. the final tracked tree contains zero stale pin tags or revisions outside shell detector
     scripts.
- **Why:** so every LeanIn-dependent package, example, and test materializes the single final
  pin consistently and no stale pin assertion or documentation line survives.

## IN6 — Combined documentation, counts, commands, and audit consistency

- **Actor:** an integrator or CI job running the static documentation, counts, and audits
  phase of `tests/integration/run.sh`.
- **Boundary:** stdout and exit status of the static `IN6` phase of
  `tests/integration/run.sh`, which runs the owned static audit scripts and reads owned docs
  and contract files with grep and coreutils; temporary detector-control fixtures live under
  `mktemp -d` outside the repository.
- **Given:** the combined worktree with owned static audits
  (`tests/device/docs_audit.sh`, `tests/example/audit.sh`,
  `tests/writable-example/audit.sh`, `tests/dynamic-example/audit.sh`,
  `tests/passthrough/PassthroughScopeCheck.sh`, `tests/mounted/scope_audit.sh`,
  `tests/writable-mounted/scope_audit.sh`, and `tests/extended-mounted/scope_audit.sh`),
  root documents (`README.md`, `AGENTS.md`, `ROADMAP.md`), the extended suite documentation
  (`tests/extended-mounted/README.md`), and temporary detector-control fixtures.
- **When:** run `tests/integration/run.sh`; observe its static phase printing
  `ok IN6/<label>` lines, a final `ok IN6 (8 checks)` line, and exit status. The checks are
  `owned-static-audits-pass`, `combined-docs-name-dynamic-and-writable-surfaces`,
  `no-contradictory-read-only-or-duplicate-status-claim`,
  `pin-and-rev-stated-in-readme-agents-roadmap`,
  `integration-and-combined-commands-documented`,
  `contract-counts-match-final-checks`, `docs-detector-affirmative-control`, and
  `final-tree-docs-consistent`.
- **Then:**
  1. each owned static audit script exits `0` and prints no `FAIL` line, with its detectors,
     affirmative controls, and negative controls intact;
  2. `README.md`, `AGENTS.md`, and `ROADMAP.md` each name both a dynamic surface
     (`examples/dynamic-projection`, `tests/dynamic`, or `Fuse.Provider`) and a write-support
     surface (`examples/writable-projection`, `tests/writable-mounted`, and a writable/mount
     operation or write-intent claim), and each names the extended surface
     `tests/extended-mounted` and an extended-operation or `setAliasGroup` claim;
  3. owned documents contain no contradictory read-only claim such as `This remains a
     read-only filesystem; no write-support path is included.`, `(read-only; no write
     support)`, or `includes no write-support path`;
  4. `README.md`, `AGENTS.md`, and `ROADMAP.md` each state the current LeanIn pin `v0.35.0`
     and revision `919801f4aae2acb81992d727fce05d5dc84fe33e`;
  5. `README.md` and `AGENTS.md` document the combined commands
     `tests/integration/run.sh`, `tests/device/run.sh`, `tests/passthrough/run.sh`,
     `tests/mounted/run.sh`, `tests/writable-mounted/run.sh`, `tests/dynamic/run.sh`, and
     `tests/extended-mounted/run.sh`;
  6. the owned count/claim assertions in `tests/device/docs_audit.sh` and the example and
     mounted audits agree with the final checks, owned docs/contracts (including
     `tests/extended-mounted/README.md`) contain no stale count claim, and the device
     documentation audit reports `ok DOCS (14 checks)`;
  7. the same stale-claim detector matches a temporary fixture containing a stale read-only
     sentence or a stale count such as `560 cases`, `1108 cases`, `PUMP1–PUMP24`, or
     `all contract checks passed (1108 cases)` and matches nothing in a temporary clean
     combined fixture naming `v0.35.0`;
  8. the final tree's owned docs are consistent: all root documents carry both surfaces, the
     extended surface, the current pin and revision, and the combined commands, with no
     forbidden read-only claim and with all owned static audits passing.
- **Why:** so the combined tree's documentation, advertised commands, and counts match the
  delivered and verified dynamic plus write-support capabilities without stale or
  contradictory claims.
