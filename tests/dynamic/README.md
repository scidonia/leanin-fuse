# Dynamic snapshot and refresh verification

This directory verifies the read-only dynamic projection path added for v0.2.0: immutable
per-scope provider snapshots, stable and retired node identifiers, pinned open and directory
handles, per-path cache invalidation with generation-checked fills, versioned `.metadata.json`
virtual files, and kernel invalidation notifications with a zero-validity staleness bound. The
root `fuse` package remains pure and FFI-free; the dynamic runtime integration lives in
`packages/leanin-fuse` (`LeanInFuse.Dynamic`) and `packages/leanin-fuse-device` (`Pump`). The
application-shaped reference composition of these primitives is `examples/dynamic-projection/`,
with deterministic checks and a read-only audit in `tests/dynamic-example/`; the integration
patterns section below gives the downstream-facing guidance.

## Dynamic snapshot and refresh API

### Pure provider snapshots (`Fuse.Provider.Snapshot`)

- A `Snapshot` is an immutable per-`UserScope` view of the effective provider state with a
  monotone `generation`. `Snapshot.ofState` builds one; `refresh` computes a new snapshot and a
  `RefreshReport` (`generation`, `changed`, `removed`, `rebuiltDirectories`, `copiedEntries`,
  `invalidatedCache`).
- Each directory is indexed as a sorted child array, so `lookup`, `resolve`, and `list` binary
  search one directory at a time and report bounded traversal work through `WorkStats`; they
  match the static provider operations and always include the synthetic `.metadata.json` entry.
- An unchanged refresh returns the same snapshot value and generation with zero rebuilt
  directories and copies. A changed path rebuilds only its ancestor directory chain and shares
  untouched subtrees; the no-op, add-only, changed, removed, and multi-path cases are checked.
- A content-version or metadata-version change marks the affected path (including a directory's
  synthetic `.metadata.json`) as changed and drops only that path's cache entry in the refreshed
  scope. Unchanged cache entries and other scopes are retained.
- Snapshot refresh also observes extended entry state: symbolic-link targets, pinned
  `READDIRPLUS`/`READDIR` directory streams, `LSEEK` snapshot versus live sizes, xattr and ctime
  changes from `SETXATTR`/`REMOVEXATTR`, and content mutations from `FALLOCATE`/`COPY_FILE_RANGE`
  (`DYN12`–`DYN17`), where a changed path's binding is dropped and permanently retired while old
  snapshots and pinned handles keep their prior content and attributes. Hard-link and alias-group
  membership and propagated `nlink` are covered with snapshot derivation and refresh in the
  `ALIAS` groups of `tests/mem.contract.md` and `tests/dynamic.contract.md`
  (`Fuse.Provider.setAliasGroup`, `linkGroup`, and `Snapshot.ofState`/`Snapshot.refresh`).
- `Snapshot.fillCache` accepts a fill only when its observed generation equals the snapshot's
  generation; a stale or no-snapshot fill is rejected unchanged. An accepted entry records the
  path, version, and generation for later version- and generation-checked hits.

### Runtime state cell and refresher (`LeanInFuse.Dynamic`)

- `StateCell.ofMutex` wraps the same `Std.Mutex Fuse.Mem.State` the request handler uses.
  `StateCell.refresh` captures the old and new state in one critical section, delegates to
  `Fuse.Mem.refreshSnapshot`, installs the result atomically, and returns a `RefreshOutcome`
  carrying the provider `RefreshReport` and the derived invalidation list.
- `StateCell.fillCache` performs the generation-checked fill through the installed snapshot;
  `StateCell.snapshotFor?`, `state`, and `nodeId?` observe the current cell.
- `deriveInvalidations` is deterministic and deduplicated from the old and new logical node
  bindings: entry invalidations are sorted by `(parentId, name)`, inode invalidations are sorted
  ascending, and entries precede inodes. Added paths had no old binding and produce no
  invalidation; a no-op refresh preserves generation and derives `[]`, while an add-only refresh
  advances generation once but still derives `[]` invalidations.
- `Refresher.new`/`ofPool` owns or borrows a LeanIn `BlockingPool` and serializes refreshes.
  `Refresher.refresh` runs the state-cell refresh and install off the carrier loop through
  `spawnBlockingE`, emits the derived invalidations once through a `Sink`, and returns the report
  with the `EmissionSummary`; `close` shuts down an owned pool. A blocking-pool failure maps to
  `RefreshError.blockingFailed`.

### Invalidation codec and session gating

- `Fuse.Op.validateInvalidation` rejects entry invalidations with parent `0`, an empty name, a
  name longer than 255 bytes, or a name containing NUL or `/`; it rejects inode invalidations
  with inode `0` or negative offset/length. `encodeNotification`/`encodeValidatedNotification`
  emit complete unique-0 frames: `FUSE_NOTIFY_INVAL_ENTRY` (code 3) with the
  `fuse_notify_inval_entry_out` struct, raw name bytes, and one trailing NUL, and
  `FUSE_NOTIFY_INVAL_INODE` (code 2) with `fuse_notify_inval_inode_out`. `decodeNotification`
  decodes both forms and rejects malformed bytes.
- `Fuse.Session.notificationFrame` refuses emission with typed `NotificationError`:
  `unavailable` before `INIT` or after `DESTROY`, `protocolUnsupported` when the negotiated
  protocol minor is below `notificationMinMinor = 12`, and `invalid` carrying the validation
  error. It never mutates session phase or pending request correlation.

### Adapter and pump emission

- `LeanInFuse.Adapter.emitInvalidations` and `LeanInFuseDevice.Pump.emitInvalidations` validate
  each request through the session, enqueue accepted frames into the bounded ordered complete-frame
  reply queue in input order, and return an `EmissionSummary` (`emitted`, `suppressed`). Each
  `Suppression` carries the request and a typed `SuppressionReason` (`unavailable`,
  `protocolUnsupported`, or `invalid`).
- `Adapter.toSink` and `Pump.toSink` expose the emitter as a `Sink`. `Pump.Hooks.onPump` runs
  once after configuration validation and `onFuseSource`, receiving the live pump handle so a
  mounted server can wire a `Refresher` over `Pump.toSink`; invalid configuration invokes no hook
  or source operation.
- Emissions serialize so one list's frames stay contiguous. Shutdown drains admitted emitters
  and flushes their frames before closing sources/device once; post-close emissions are
  suppressed as `unavailable` and write nothing. Writes use the same complete-frame ordered path
  as ordinary replies, and a short write still aborts without a remainder.
- A valid kernel notification frame (unique `0`, accepted by `Fuse.decodeNotification`) whose
  ordered write fails with libuv `ENOENT` (errno `2`, typed as `SourceFailure.ioErrno 2 _` and
  recognized by `SourceFailure.enoent?` from the terminal libuv status report, never from
  arbitrary message text) is a benign suppression: `LeanInFuse.Adapter` and
  `LeanInFuseDevice.Pump` drop just that frame, release its capacity permit, leave the
  connection un-aborted, and continue with later queued replies and
  notifications in FIFO order. Non-notification replies (including `ENOENT`), notification
  failures with any other errno or unclassified `.io` failure, short or over-accepted writes,
  malformed or non-notification framing, and protocol errors remain fatal and abort with later
  queued frames dropped. `SourceFailure` carries `ioErrno (errno : Int32) (message : String)` for
  the libuv errno parsed from a LeanIn `IoSource` OS-failure report. The device pump contract
  verifies this in PUMP23/PUMP24 (14 + 39 cases), with PUMP25/PUMP26 covering zero-validity
  READDIRPLUS/STATX replies and extended request dispatch, PUMP27 covering the shared-runtime
  `Device` async entries and current contract, and the adapter in PASS23/PASS24
  (18 + 32 cases), with PASS25 covering extended-operation statistics and mixed-tree behavior.
- The pump encodes `EntryOut` and `AttrOut` replies with `Fuse.Session.zeroValidityPolicy`,
  setting `entryValid`, `entryValidNsec`, `attrValid`, and `attrValidNsec` to `0` while
  preserving all other fields. This is the kernel-visible staleness bound: even when a
  notification is unsupported, rejected, or lost, cached entries and attributes cannot outlive
  the zero-validity reply, and notifications only shorten how long an entry or attribute is
  visible.

## Integration patterns for a dynamic cached projection

The shipped reference is `examples/dynamic-projection/` (DP1–DP8, 577 cases, plus audit A1–A7;
see `examples/dynamic-projection/README.md` and `tests/dynamic-example/`). It composes only
public `Fuse`, `LeanInFuse.Dynamic`, `LeanInFuseDevice`, and LeanIn primitives and adds no `Fuse`
or adapter API. Three patterns are implemented and checked in the example; two further
consumer-side guidelines (refresh concurrency across channels and cache-root scope) follow them
and are not exercised by the example checks:

### Sharing one request-handler mutex with `StateCell.ofMutex`

- Create one `Std.Mutex Fuse.Mem.State` for a mount or projector, and wrap that exact mutex with
  `LeanInFuse.Dynamic.StateCell.ofMutex`. Pass the same mutex to the static request handler
  (`LeanInFuseDevice.Pump.memHandler` or the application handler) and to the `Refresher`.
- `StateCell.refresh` captures the old and new `Fuse.Mem.State` inside one critical section of
  that mutex, calls `Fuse.Mem.refreshSnapshot`, installs the result atomically, and derives
  invalidations from the same old/new pair. `StateCell.fillCache` and request handling take the
  same mutex, so lookups, opens, releases, fills, and refreshes observe one state. Do not copy
  the provider state behind a second mutex: a refresh through a different mutex would leave the
  request handler's node bindings, handles, or cache entries stale.
- In the example, `Projector.new` creates the mutex and `StateCell.ofMutex` once, and
  `Server.handlerOf` routes requests through the projector sharing that mutex; DP2 checks
  cross-visibility between `Pump.memHandler` and `StateCell.refresh`, and DP7/DP8 check the
  pump seam and two-scope lifecycle.

### Serializing sync and async refresh across channels with a shared busy flag

A service can expose refresh through two channels: a synchronous `Service` refresh that runs
directly and an asynchronous `Refresher` refresh that runs off the carrier loop through a
blocking pool. Each channel has its own mutex, so per-channel locking does not prevent one
channel from starting a refresh while the other channel's refresh is in flight. When refreshes
must not overlap across channels, add one shared busy flag (for example an `IO.Ref Bool` or an
awaitable mutex-guarded flag claimed atomically) checked and set by both channels before
starting. A channel that finds the flag set fails fast with a typed error (such as
`refreshInProgress`) rather than waiting or interleaving; the other channel clears the flag
only after its snapshot install and any invalidation emission or failure handling completes.
On the async exception path, release both the busy flag and the channel mutex in a cleanup
handler (`try ... finally` equivalent or an explicit catch that releases both before
propagating), so a thrown blocking-pool or sink failure cannot leave the flag stuck set or the
mutex held. This is consumer-side guidance: the shipped example's `Projector.refreshScope`
routes refresh through `Refresher` only and does not implement a cross-channel busy flag, so a
service adding a synchronous channel should cover its busy rejection and exception cleanup with
its own checks.

### Cache key scope versus per-`UserScope` state

Provider snapshots, node bindings, metadata records, and generation-checked snapshot cache
entries are all keyed per `UserScope` `(uid, gid)`; refreshing one scope leaves other scopes
intact (checked by the two-scope groups and the mounted `STATE` report). The same rule applies
to consumer page spans or buffered page caches derived from provider state. A consumer cache may
be keyed more coarsely than `UserScope` — for example by authorization scope plus resource —
when the cached bytes are identical for every uid in that authorization scope. If per-uid
content can differ (per-user projection, per-user permissions affecting rendered bytes, or
per-user backing versions), do not share one cache root across uids: use a separate cache root
per `UserScope` (or include `(uid, gid)` in every cache key). The shipped example already writes
content cache files under a per-scope directory (`<cacheRoot>/users/<uid>/<gid>/content/...` via
`CacheKey.encode`), which DP3/DP4 check; a coarser consumer-side key scheme is not verified by
the example and must keep per-uid content isolated itself.

### Mapping `RefreshReport` and `deriveInvalidations` to external invalidation and retirement

`StateCell.refresh` returns a `RefreshOutcome` carrying the provider `RefreshReport`
(`generation`, `changed`, `removed`, `rebuiltDirectories`, `copiedEntries`,
`invalidatedCache`) and the deterministic `deriveInvalidations` list. `Refresher.refresh` runs
the cell refresh off the carrier loop through the blocking pool, emits that list once through the
configured `Sink` (`Pump.toSink pump` for a mounted pump), and returns the outcome with the
`EmissionSummary` (`emitted`, typed `suppressed`). `deriveInvalidations` is deduplicated, emits
entry invalidations before inode invalidations, derives only from retired/changed old bindings,
and produces nothing for added paths or a no-op refresh.

A service maps the report onto its own external resources as follows (the reference
implementation is `Projector.applyRefreshEffects` in
`examples/dynamic-projection/DynamicProjection/Projector.lean`, with the mapped record
`RefreshEffects` in `DynamicProjection/Types.lean`):

- **Content cache.** For each path in `report.invalidatedCache`, look up its old snapshot cache
  entry (`Provider.Snapshot.cacheEntry?`) to recover the cached version, and delete only that
  scope/path/version content-cache file key (for the example,
  `<cacheRoot>/users/<uid>/<gid>/content/<encoded...>/<leaf>~v<version>`). Unchanged and other
  scopes' cache files stay. Cache fills go through `StateCell.fillCache` with the observed
  generation; a fill after a refresh changed the generation is rejected without changing the
  snapshot and must not write a file. Fills at `pendingFillGeneration` are accepted; a service
  that maps `changed` backings to `pendingFills` therefore fetches on the next open or an
  explicit fill rather than inside refresh itself.
- **Backing specs.** Changed backing paths come from the new layout's backing specs
  (`changedBackings`), removed backing paths from the old layout's specs (`removedBackings`);
  changed backings become versioned pending fill targets at the new generation.
- **Service-side open-handle retirement.** For every open record in the refreshed scope that is
  not already retired and whose storage path is in `report.changed ++ report.removed`, mark the
  record retired and report its file handle once (`retiredHandles`). If that record acquired an
  external backing resource, call `BackingResources.retire` exactly once and mark the record's
  resource retired (`retiredBackings`); a later release of that handle retires nothing again.
  Do not force the underlying OS descriptor closed as part of the mark: a virtual handle that
  pinned content, such as a `.metadata.json` open, keeps reading its pinned snapshot until
  release, while a new lookup/open of a changed path allocates a fresh non-reused node id and a
  removed path returns `NOENT` on new lookup/open. Kernel visibility is shortened by the
  derived unique-0 entry/inode notifications through the pump when the session is initialized
  at minor ≥ 12, and bounded by the pump's zero-validity replies when notifications are
  suppressed or lost.
- DP3–DP5 check per-scope cache deletion, pending fills, retirement, pinned reads, and
  exactly-once resource retirement; DP7–DP8 check the pump sink and notification frames; the
  live mounted counterpart is the `tests/dynamic/` suite.

### Layout-generated metadata paths versus synthetic `.metadata.json`

- A layout declares directories and per-directory metadata records; `Layout.metadataPaths`
  derives `dir ++ [".metadata.json"]` for every directory, and `ProviderPlan.ofLayout` emits no
  stored `.metadata.json` base entry. The provider resolves the metadata record for the request
  `(scope, dir)` into the synthetic virtual file: its bytes are
  `Provider.Metadata.renderJson`, its size is the rendered length, `mtime` is the metadata
  version, and its mode is read-only (`0x8124`, regular file `0444`). Listing the directory
  includes that entry without loading a metadata source.
- Across a refresh, a changed, removed, or reloaded directory metadata record appears in
  `report.changed`/`removed` as `dir ++ [".metadata.json"]`. The service classifies that path
  (`metadataChanged`, `metadataUpdated` from the new metadata spec, `metadataRemoved` when the
  new layout has no spec) and excludes it from backing specs, so metadata acquires no external
  backing resource and writes no content-cache file. Metadata returned as `none` by the
  `MetadataSource` leaves installed metadata unchanged; a differing version or field set
  updates only that scope's layout metadata spec, and the next refresh reports the synthetic
  metadata path as changed even when the version is unchanged and the fields differ. An
  unrelated refresh leaves unchanged directories' metadata versions, attributes, and node ids
  intact.
- Existing metadata handles pin their rendered bytes and version across refresh; a new open
  after refresh observes the new rendered bytes and version under a fresh node id, and other
  scopes retain their metadata version. DP5, DP6, and DP8 check pinned metadata reads, reloads,
  same-version field changes, and cross-scope retention.

### Running the dynamic example checks

From the worktree root through the flake dev shell (wrap heavy series in
`flock /tmp/maren-heavy-build.lock ...` on a shared host):

```sh
nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh
```

`run.sh` builds the `dynamic-projection` package and its `dynamic-projection-check` target,
creates a temporary cache root for `DYNAMIC_PROJECTION_CACHE_ROOT`, runs the deterministic check
(groups DP1–DP8, 577 cases total), runs the read-only `tests/dynamic-example/audit.sh` (checks
A1–A7, final line `ok DP8 (7 checks)`), and cleans up on every exit path. The audit permits
changes under `Fuse.lean`, `Fuse/`, root `README.md`/`AGENTS.md`/`ROADMAP.md`, and the
`examples/`, `packages/`, and `tests/` trees to differ from base
`6f29202a51a36c50854e838c79f494f60e66fe84`, and confirms every path outside those prefixes is
byte-identical to that base. The
example check uses no network, clock, sleep, timeout, mount, `/dev/fuse`, process spawn, or
thread; pump frames come from `ScriptedSource`.

## Node-id, open-handle, and per-mount scope semantics

- **Stable and retired node ids.** The root path is node id `1`; other logical paths allocate
  ids from `2` monotonically and never reuse them. An atomic snapshot refresh preserves the node
  id of every unchanged surviving path, drops the binding for changed or removed paths, and
  permanently retires their old ids (`isRetiredNodeId`). A changed path allocates a fresh,
  non-retired id on its next found resolution; a removed path fails new lookup/open with
  `NOENT`.
- **Pinned handles.** Each request captures its scope's snapshot once at handler entry, so all
  lookups, listings, and reads in that request observe one snapshot. An open virtual handle pins
  its content snapshot (and version) until release: after a change or removal it keeps reading its
  original bytes, and after release the handle fails with `BADF` and the removed path stays
  `NOENT`. A changed path's new open sees the new content and fresh node id while the old handle
  keeps the old bytes. Synthetic `.metadata.json` files follow the same rule: new opens see the
  new version and a new node id, old handles keep the old version, and unchanged directories or
  scopes keep their version.
- **Pinned directory listings.** `OPENDIR` captures and pins the sorted listing (including child
  node ids and offsets) for that handle. Repeated `READDIR` calls on the same handle at any
  caller offset keep serving that one generation across a refresh, with no mixed or shifted
  listing; `RELEASEDIR` removes the stream and further reads on the handle fail with `BADF`; a
  fresh `OPENDIR` after a refresh observes the new snapshot.
- **Per-mount scope model.** A mount holds snapshots keyed by `UserScope` (`uid`, `gid`)
  projected from each request header via `UserScope.ofHeader`. Metadata, synthetic
  `.metadata.json` content, cache entries, and snapshot generations are per scope; refreshing one
  scope leaves other scopes intact. The mounted fixture installs initial generation-0 snapshots
  for primary scope `{ uid := 0, gid := 0 }` and secondary scope `{ uid := 1000, gid := 2000 }`.
  Requests made inside the mounted run use the primary scope, where `refresh-basic` advances
  metadata to version 2; the server's `STATE` report verifies the secondary scope stays at
  version 1 and is not refreshed by the primary refresh. The suite does not claim that a second
  live OS user issues requests against the same mount; scope isolation is observed through the
  retained secondary snapshot state and the deterministic multi-scope checks.

## Layout

| path | role |
| --- | --- |
| `run.sh` | full runner: builds packages, runs deterministic check, starts live mounted server and driver |
| `DeterministicCheck.lean` | `leanin-fuse-dynamic-contract-check`: 14 groups (`DYNS1`–`DYNS14`), 150 cases, no mount/clock/sleep/network |
| `Slice1ContractCheck.lean` | `leanin-fuse-dynamic-slice1-contract-check`: `DYNAD1`–`DYNAD4`, 72 cases |
| `Slice2ContractCheck.lean` | `leanin-fuse-dynamic-slice2-contract-check`: `DYNAD5`, `DYNAD7`, `DYNPUMP1`, `DYNPUMP2`, `DYNPUMP4`, 73 cases |
| `Slice2ZeroValidityCheck.lean` | `leanin-fuse-dynamic-slice2-zerovalidity-check`: `DYNAD6`, `DYNPUMP3`, 13 cases |
| `Slice3ContractCheck.lean` | `leanin-fuse-dynamic-slice3-contract-check`: `DYNAD8`, `DYNAD9`, `DYNPUMP5`, `DYNPUMP6`, 89 cases |
| `DeltaDirectoryCheck.lean` | `leanin-fuse-dynamic-delta-contract-check`: `DYNAD10`, 18 cases |
| `BlockerCheck.sh` | deterministic probe of the five blocker branches for unshare, mount helper, and `/dev/fuse` |
| `DynamicMounted/` | mounted fixture (`Fixture.lean`), control lookup prefix and command grammar (`Control.lean`), and server (`Server.lean`) using one explicit entry executor and caller-owned carrier loop with `Device.runMountedAsync`/`MountOptions`, whose async control lookup awaits `Refresher.refresh` on the pump runtime with no separate executor |
| `client_driver.py` | live mounted client driver asserting add/remove/rebind, pinned handles, metadata, cache, concurrency, notifications, and clean unmount |
| `adapter.contract.md` | `DYNAD1`–`DYNAD10` behavior contracts for the state cell, refresher, adapter, and directory streams |
| `pump.contract.md` | `DYNPUMP1`–`DYNPUMP6` behavior contracts for pump emission, hooks, staleness, and shutdown |
| `mounted.contract.md` | `DYNMNT1`–`DYNMNT8` behavior contracts for the live mounted server and runner |

## Running the dynamic checks

Run from the worktree root through the flake dev shell. Heavy series on a shared host should be
wrapped in `flock /tmp/maren-heavy-build.lock ...` (outermost, once per series).

### Full deterministic plus live mounted run

```sh
nix develop "path:$PWD" -c bash tests/dynamic/run.sh
```

The runner performs five steps and prints `ok <step>` or `FAIL <step>`, exiting nonzero if any
step fails:

1. build `packages/leanin-fuse`;
2. build `packages/leanin-fuse-device`;
3. build the nested `tests/dynamic` mounted package (`leanin-fuse-dynamic-mount`);
4. run the deterministic dynamic contract check (`leanin-fuse-dynamic-contract-check`, 150 cases);
5. run `client_driver.py` against the live mounted server.

The runner has no `--deterministic-only` flag; the live driver always runs in step 5. If `lake`
is absent it re-executes itself through `nix develop "path:<root>"`. If the caller is not root
or lacks initial-namespace `CAP_SYS_ADMIN` it re-executes itself inside `unshare -Urm`; if
`unshare` is unavailable or fails it prints an exact
`BLOCKED phase=unshare errno=<...> detail=<...>` line and exits nonzero without reporting a pass.

The live driver needs `/dev/fuse` and `fusermount3`. It mounts once, waits for the server's
machine-readable `READY` line (which reports the mount tool and version, negotiated protocol
`major.minor`, flags, `flags2`, `maxStackDepth`, `notifications=negotiated` for minor ≥ 12 or
`unsupported`, `pump=leanin-iosource`, and mountpoint), and exercises the mounted scenarios
without remount: base tree and exact bytes; pre-opened file and metadata descriptors;
generation-0 cache fills; eight concurrent root listers and pinned-handle readers during a
control `refresh-basic`; post-refresh add/change/remove, rebinding, metadata versioning,
per-path cache observation and generation-checked fills; `STATE` and final `STATS` fields;
`SIGTERM` shutdown; `DONE status=ok cleanUnmount=ok`; and absence of the mountpoint from
`/proc/self/mountinfo`. On a host negotiating protocol 7.45 the observed refresh derives
`invalidations=7` (3 entry + 4 inode) and, with notifications negotiated, emits all 7 with no
suppressions; the driver derives its expectations from `READY` and accepts the deterministic
minor-below-12 suppression path when notifications are unsupported. A mount failure is never
skipped or masked: the server reports an exact `BLOCKED phase=mount|open-fuse ...` line and
nonzero status, and the driver fails.

### Deterministic checks only (no mount)

The deterministic contract check alone builds and runs without `/dev/fuse`, clock, sleep,
timeout, or network:

```sh
nix develop "path:$PWD" -c bash -c \
  'cd packages/leanin-fuse-device && lake build && lake exe leanin-fuse-dynamic-contract-check'
```

It prints 14 group lines and `all contract checks passed (150 cases)`:

| group | cases |
| --- | --- |
| `DYNS1` StateCell refresh generation, ids, pinned handles | 20 |
| `DYNS2` deterministic deduplicated derivation | 4 |
| `DYNS3` empty invalidations for no-op and add-only refresh | 10 |
| `DYNS4` generation-checked cache fills | 8 |
| `DYNS5` Refresher blocking-pool refresh, sink emission, serialization | 10 |
| `DYNS6` Adapter emission, suppression, zero validity, gated flush | 13 |
| `DYNS7` Adapter minor-11 and closed-emission suppression | 6 |
| `DYNS8` Pump emission, onPump, zero validity, Source.write path | 10 |
| `DYNS9` Pump minor-11 suppression | 5 |
| `DYNS10` Adapter end-to-end refresh, sink, pinned handles, cache | 19 |
| `DYNS11` Pump end-to-end refresh, sink, pinned handles, cache | 18 |
| `DYNS12` concurrent requests and bounded in-flight during refresh | 7 |
| `DYNS13` shutdown while refresh is in flight | 8 |
| `DYNS14` pinned directory listing across refresh | 12 |

The independent slice contract executables use the same flake dev shell and no mount. Build and
run each from `packages/leanin-fuse-device/`:

```sh
nix develop "path:$PWD" -c bash -c '
  cd packages/leanin-fuse-device
  for target in \
    leanin-fuse-dynamic-slice1-contract-check \
    leanin-fuse-dynamic-slice2-contract-check \
    leanin-fuse-dynamic-slice2-zerovalidity-check \
    leanin-fuse-dynamic-slice3-contract-check \
    leanin-fuse-dynamic-delta-contract-check; do
    lake build "$target" && lake exe "$target"
  done
'
```

| executable | scenario groups | cases |
| --- | --- | --- |
| `leanin-fuse-dynamic-slice1-contract-check` | `DYNAD1`–`DYNAD4` | 72 |
| `leanin-fuse-dynamic-slice2-contract-check` | `DYNAD5`, `DYNAD7`, `DYNPUMP1`, `DYNPUMP2`, `DYNPUMP4` | 73 |
| `leanin-fuse-dynamic-slice2-zerovalidity-check` | `DYNAD6`, `DYNPUMP3` | 13 |
| `leanin-fuse-dynamic-slice3-contract-check` | `DYNAD8`, `DYNAD9`, `DYNPUMP5`, `DYNPUMP6` | 89 |
| `leanin-fuse-dynamic-delta-contract-check` | `DYNAD10` | 18 |

The five slice executables total 265 deterministic cases. Their behavior contracts are
`adapter.contract.md` and `pump.contract.md`; `tests/FuseDynamicCheck.lean` (1667 cases, including
the extended-operation and alias-group snapshot checks) and `tests/FuseNotificationCheck.lean`
(136 cases) cover the pure core layers, and `tests/dynamic.contract.md` and
`tests/notification.contract.md` record those pure scenarios.

### Exact blocker-path probe

After `tests/dynamic/run.sh` has built the server executable, the deterministic blocker probe
runs five scenarios without needing a working mount:

```sh
nix develop "path:$PWD" -c bash tests/dynamic/BlockerCheck.sh
```

It prints one `ok blocker ...` line per scenario and `ok tests/dynamic/BlockerCheck.sh`: failing
`unshare` (`errno=125`), unavailable `unshare` (`errno=127`), `fusermount3` refusing the mount
(`errno=none`), unavailable `fusermount3` (`errno=2`), and unavailable `/dev/fuse` (`errno=2`).
Each asserts the exact `BLOCKED` line, `DONE status=error cleanUnmount=ok` for server blockers,
nonzero exit, absence of `READY`, and cleanup of temporary trees. It is not part of `run.sh`.

## Behavior contracts

- `adapter.contract.md` — `DYNAD1`–`DYNAD10`: state-cell refresh/reconciliation, derived
  invalidations, generation-checked fills, blocking-pool refresher, adapter/pump validated
  emission and suppressions, zero-validity replies, active-emitter shutdown, end-to-end refresh
  and cache invalidation, concurrent listings and in-flight bound, and multi-`READDIR` pinned
  directory handles across a refresh.
- `pump.contract.md` — `DYNPUMP1`–`DYNPUMP6`: `onPump` hook ordering and invalid-config
  exclusion, pump emission through `Source.write`, zero-validity replies, active-emitter
  shutdown flush, end-to-end refresh through `Pump.toSink`, and shutdown during an in-flight
  refresh.
- `mounted.contract.md` — `DYNMNT1`–`DYNMNT8`: live mount `READY`/`DONE` and clean unmount,
  exact blocker reporting, add/remove/rebind on refresh without remount, open-handle pinning,
  metadata versioning and scope retention, generation-checked cache fills, concurrent readers
  without torn listings, and notification emission/zero-validity fallback on the live mount.
