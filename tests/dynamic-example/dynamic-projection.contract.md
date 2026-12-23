# Dynamic-projection composition behavior contract

Behavior of the `examples/dynamic-projection` package and the deterministic check under
`tests/dynamic-example/`, expressed through the public `DynamicProjection` API, the public `Fuse`
primitives (`Provider`, `Mem`, `Projection`, `Op`, `Wire`, `Session`), `LeanInFuse.Dynamic`, and
`LeanInFuseDevice`, with a per-scope cache tree under the temporary cache root supplied by
`DYNAMIC_PROJECTION_CACHE_ROOT`.

Each scenario names its actor, the public boundary it crosses, the observable state and actions,
the outcome that must hold, and the requirement intent. Check groups use the same DP identifiers
for Slice 1 (DP1 through DP6). Slice 2 adds DP7 and DP8.

---

### DP1

- **Actor:** a caller of the public `DynamicProjection` configuration, layout, cache, and
  projector API, and a builder running the package and check targets.
- **Boundary:** `Config.valid`, `Config.scopeDir`, `percentEncodeComponent`,
  `contentCachePath?`, `CacheKey.encode`, `Layout.metadataPaths`, `Layout.metadataSpec?`,
  `ProviderPlan.ofLayout`, `Projector.new`, `Projector.installScope`, `Projector.openFile`,
  `Projector.close`, `Projector.stats`, and the fake fetcher, metadata-source, and resource
  ledgers; the package targets `DynamicProjection` and `dynamic-projection-check`.
- **Given:** group root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP1`; scopes
  `A = { uid := 1000, gid := 1000 }`, `B = { uid := 2000, gid := 1000 }`; valid config
  `{ cacheRoot := R, blockingWorkers := 2 }`; invalid configs `{ cacheRoot := R,
  blockingWorkers := 0 }` and `{ cacheRoot := "", blockingWorkers := 2 }`; layout `L` with dirs
  `["docs"]` mode `0o755` allow, `["secret"]` mode `0o700` allow, `["denied"]` mode `0o755`
  allow; backings `["docs","file"]` backingId `7`, size `11`, version `3`, mode `0o444`, allow,
  and `["denied","file"]` backingId `8`, size `5`, version `1`, mode `0o444`, `.deny .perm`;
  metadata `docs` `{ version := 1, fields := [("a","1")] }`; remaps `[]`; fake fetcher recording
  calls and returning fixed 5 bytes if called; fake metadata source recording calls and returning
  none; fake resource ledger; paths `["a/b","x%y","a..b","é"]`, normal `["docs","file"]`, root
  `[]`, non-normal `[".",]`, `[".."]`, `["a","","b"]`.
- **When:** evaluate `Config.valid`; compute `Config.scopeDir` for A and B; compute
  `Layout.metadataPaths` and `Layout.metadataSpec?` for `["docs"]` and `["secret"]`; build
  `ProviderPlan.ofLayout L A` and `ProviderPlan.ofLayout L B`; call `percentEncodeComponent` on
  `"a/b"`, `"x%y"`, `"a..b"`, `".metadata.json"`, `"é"`; compute `contentCachePath?` for A and B
  on `["docs","file"]` at versions 3 and 4, the doubled-encoded path at version 2, root and
  non-normal paths; compute `CacheKey.encode` for the A key; call `Projector.new` with each
  invalid config; call `Projector.new` with the valid config and `L`, read stats, call
  `Projector.installScope A`, call `Projector.openFile A credA ["denied","file"]`, inspect
  fetcher/resource/stats/cache state, and close twice; build package and check executable.
- **Then:** `Config.valid` is true for the valid config and false for both invalid configs;
  `Config.scopeDir valid A = R/users/1000/1000` and for B `R/users/2000/1000`;
  `Layout.metadataPaths L` is `[["docs",".metadata.json"],["secret",".metadata.json"],
  ["denied",".metadata.json"]]`, `Layout.metadataSpec? L ["docs"]` is `some { dir := ["docs"],
  version := 1, fields := [("a","1")] }` and for `["secret"]` is `none`; the A plan has root
  entry `path = []`, `ino = 1`, mode `0o755`, base entries for `["docs"]`, `["secret"]`,
  `["denied"]`, `["docs","file"]`, `["denied","file"]`, no base entry ending in
  `".metadata.json"`, dir entries with `uid = 1000`, `gid = 1000`, backing `["docs","file"]` with
  `kind = .backing 7`, `attr.size = 11`, `attr.mode = 0o444`, `nlink = 1`,
  `contentVersion = 3`, `["denied","file"]` with `openPolicy = .deny .perm`, metadata records
  equal to `[{ scope := A, path := ["docs"], metadata := { version := 1, entries :=
  [("a","1")] } }]`, and no cache entries; the B plan has the same structure with `uid = 2000`,
  `gid = 1000` and metadata scope B; `percentEncodeComponent` yields `"a%2Fb"`, `"x%25y"`,
  `"a..b"`, `".metadata.json"`, `"%C3%A9"` with uppercase hex, pairwise distinct and containing
  no `/`; `contentCachePath? valid A ["docs","file"] 3 = some (R/users/1000/1000/content/docs/
  file~v3)`, B differs by `2000` in the uid component, version 4 differs by `file~v4`, the weird
  path is `R/users/1000/1000/content/weird/a%2Fb/x%25y/a..b~v2`, root and non-normal paths are
  `none`, and `CacheKey.encode { scope := A, path := ["docs","file"], version := 3 } = some
  "users/1000/1000/content/docs/file~v3"`; invalid `Projector.new` calls throw `IO.Error` text
  containing `DynamicProjection: invalid configuration:` and `blockingWorkers=0` or
  `cacheRoot must be non-empty and blockingWorkers positive (blockingWorkers=2)`, call no
  fetcher or metadata source, and create no `R/users`; valid `Projector.new` succeeds, stats are
  all zeros before install, `installScope A` returns generation `0` and increments `refreshes` to
  `1`, and `close` succeeds twice; denied `openFile A credA ["denied","file"]` returns
  `.error .perm`, calls the fetcher zero times, acquires no resource, leaves `stats.fetches = 0`,
  writes no cache file at `contentCachePath? valid A ["denied","file"] 1`, and no `R/users` file
  was written for that path; the packages build.
- **Why:** configuration, layout/metadata path generation, per-scope plan construction, cache
  key encoding, and policy authorization before miss work are the public foundations every
  other composition behavior relies on.

### DP2

- **Actor:** a caller driving the static request handler `Pump.memHandler p.mutex` (and
  `Projector.handleRequest`) and dynamic refresh through `Projector.cell` over the same
  `Projector`.
- **Boundary:** `Projector.mutex`, `Projector.cell` (`StateCell.ofMutex`),
  `Projector.handleRequest`, `LeanInFuseDevice.Pump.memHandler p.mutex`,
  `StateCell.refresh`/`state`/`nodeId?`, and `Fuse.Mem` request handling.
- **Given:** config over `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP2`; scope A; layout `L1` with dir
  `["docs"]` and backing `["docs","file"]` (backingId `7`, size `4`, version `1`, mode `0o444`);
  layout `L2` identical except version `2`; projector with fake fetcher/metadata/resources and
  default sink; request headers for scope A with distinct increasing uniques; root node id `1`;
  a deterministic captured `Pump.InterruptContext` obtained through an in-memory scripted pump.
- **When:** refresh the cell with `StateCell.refresh p.cell A (ProviderPlan.ofLayout L1 A)`; send
  LOOKUP `"docs"` from nodeid `1` through `(Pump.memHandler p.mutex).handle` and through
  `Projector.handleRequest`, then LOOKUP `"file"` under the docs node id through both; observe
  the file node binding, snapshot generation `0`, and empty handles; refresh the cell with `L2`;
  send LOOKUP `"file"` through both paths and observe node id/retirement; OPEN the fresh file
  node through `Pump.memHandler`, inspect `StateCell.state`, and RELEASE through
  `Projector.handleRequest`; OPEN the fresh file node through `Projector.handleRequest`, READ the
  handle through `Pump.memHandler`, RELEASE through `Pump.memHandler`, and close.
- **Then:** both docs LOOKUP replies are the same valid entry with node id `2` and equal attr
  (`ino = nodeid`, size `0`, mode `0o755 ||| 0x4000`, uid/gid `1000`); both file LOOKUP replies
  are the same entry with equal attr (size `4`, mode `0o444 ||| 0x8000`, uid/gid `1000`); the
  file binding in `StateCell.state` equals the handler node id, the snapshot generation is `0`,
  and no handles are open; after the second refresh the report generation is `1`, `changed`
  contains `["docs","file"]`, both LOOKUP replies return the same fresh node id different from
  the old id, the old id is in `retiredNodeIds` and `Fuse.Mem.isRetiredNodeId` is true, and
  `StateCell.nodeId?` reports the fresh id; static OPEN returns `.ok (.open o)` with
  `o.backingId = 7`, `StateCell.state` contains that fh at the fresh node id, projector RELEASE
  returns `.ok .empty`, and the handle is gone; projector OPEN returns `.ok (.open o2)` with
  `backingId = 7` and a distinct fresh fh, static READ returns `.error .nosys`, static RELEASE
  returns `.ok .empty`, and the handle is gone, with every mutation visible in full across both
  paths.
- **Why:** `StateCell.ofMutex` must wrap the exact mutex used by the static request handler so
  refresh snapshots and request-handled state are one atomic state.

### DP3

- **Actor:** a caller invoking `setLayout`, `installScope`, `refreshScope`, `openFile`,
  `fillCache`, and snapshot/ledger observers for two user scopes.
- **Boundary:** `Projector.setLayout`, `Projector.layoutFor`, `Projector.installScope`,
  `Projector.refreshScope`, `Projector.openFile`, `Projector.fillCache`, `Projector.stats`,
  `StateCell.snapshotFor?`, `Fuse.Mem.nodeId?`, content-cache files, and the fake
  fetcher/metadata/resource ledgers.
- **Given:** root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP3`; scopes A and B; layout A1 with dir
  `["a"]` metadata `{ version := 1, fields := [("k","A")] }`, backing `["a","file"]` backingId
  `7`, size `4`, version `1`; layout B1 with dir `["b"]` metadata `{ version := 1, fields :=
  [("k","B")] }`, backing `["b","file"]` backingId `9`, size `6`, version `1`; A2 updates A's
  metadata to version `2` fields `[("k","A2")]` and backing to version `2`; B2 updates B's
  metadata to version `2` fields `[("k","B2")]` and backing to version `2`; fake fetcher returns
  4 A-scope bytes for A's path and 6 B-scope bytes for B's path and records
  `(scope, path, size)`; fake resources ledger; default sink; projector.
- **When:** `setLayout A A1`, `setLayout B B1`, `installScope A`, `installScope B`; fill
  `["shared","file"]` version `1` with `"AA"` for A and `"BB"` for B at generation `0`; open A
  `["a","file"]` and B `["b","file"]` recording records, node ids, resources, cache files, and
  fetcher calls; capture B's snapshot, node ids, cache files, open record, and ledgers; set
  layout A2 and await `refreshScope A`, inspecting A/B snapshots, records, ledgers, files, stats,
  and `layoutFor B`; capture A's snapshot; set layout B2 and await `refreshScope B`, inspecting A
  again; close.
- **Then:** layouts match their per-scope settings, each snapshot metadata contains only its own
  scope's record, and `stats.refreshes = 2`; both fills are accepted at generation `0`, write
  distinct scope cache paths `R/users/1000/1000/content/shared/file~v1` (`"AA"`) and
  `R/users/2000/1000/content/shared/file~v1` (`"BB"`), each snapshot cache contains only its own
  entry, and `cacheWrites = 2`; opens fetch exactly `(A,["a","file"],4)` then
  `(B,["b","file"],6)`, with `fetches = 2`, `opens = 2`, A record `scope = A`, version `1`,
  `backingId = some 7`, `resource = some 1`, `nodeId = 2`, B record `scope = B`, version `1`,
  `backingId = some 9`, `resource = some 2`, `nodeId = 3`, exact cache bytes, exact acquire
  ledger records with resources `1` and `2`, and no retire yet; A refresh yields `.ok` generation
  `1`, `changed` containing `["a",".metadata.json"]` and `["a","file"]`, `changedBackings` the A2
  backing, `metadataChanged` containing `["a",".metadata.json"]`, A snapshot generation `1` with
  metadata version `2` fields `[("k","A2")]`, A record retired with resource retired, retire
  ledger `[1]`, old A cache file absent, A shared file still `"AA"`, B snapshot value, node ids,
  open record, cache bytes, fetch count, retire ledger, and layout unchanged, and stats
  `refreshes = 3`, `retiredHandles = 1`, `retiredBackings = 1`, `fetches = 2`, `cacheWrites = 4`;
  B refresh yields generation `1`, retires B's record and resource `[1,2]`, updates B metadata to
  version `2` fields `[("k","B2")]`, removes old B cache file, leaves A's snapshot, record flags,
  metadata, and cache files unchanged, and stats `refreshes = 4`, `retiredHandles = 2`,
  `retiredBackings = 2`; no `.~tmp` remains and close succeeds.
- **Why:** `UserScope` `(uid,gid)` must key snapshots, metadata, cache entries, open records, and
  layouts so one scope's install or refresh cannot alter another scope.

### DP4

- **Actor:** a caller invoking `Projector.fillCache` and `Projector.refreshScope` while observing
  snapshot cache entries, cache files, `RefreshEffects`, and stats.
- **Boundary:** `Projector.fillCache`, `StateCell.fillCache`, `Provider.Snapshot.fillCache` and
  `cacheEntry?`, `contentCachePath?` cache files, `Projector.refreshScope` mapped
  `RefreshEffects` (`generation`, `changed`, `removed`, `invalidatedCache`,
  `invalidatedCacheKeys`, `changedBackings`, `removedBackings`, `pendingFills`,
  `pendingFillGeneration`), and stats `cacheWrites`/`staleFills`.
- **Given:** root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP4`; scope A; layout V1 dirs `["keep"]`,
  `["chg"]`, `["rem"]`, backings `["keep","file"]` backingId `11`, `["chg","file"]` backingId
  `12`, `["rem","file"]` backingId `13`, each size `3`, version `1`; layout V2 keeps dirs and
  `["keep","file"]`, changes `["chg","file"]` to version `2` with the same backingId/size, and
  omits `["rem","file"]`; fake ledgers; projector.
- **When:** install scope A; fill `["keep","file"]`, `["chg","file"]`, `["rem","file"]` at
  version `1` with bytes `[0x4B,0x4B,0x4B]`, `[0x43,0x43,0x43]`, `[0x52,0x52,0x52]`; inspect
  results, files, stats, and V1 snapshot cache; set layout V2 and await `refreshScope A`,
  inspecting effects, snapshot, files, stats, and `.~tmp`; call stale fills at observed
  generation `0` for `["chg","file"]` version `2` and `["new","file"]` version `1`; inspect
  files/snapshot/stats; fill `["chg","file"]` version `2` at generation `1` with
  `[0x4E,0x4E,0x4E]`; inspect result, snapshot, files, stats, and close.
- **Then:** initial fills are accepted at generation `0`, written, with cache paths equal to
  `contentCachePath? config A path 1`, exact file bytes, `cacheWrites = 3`, `staleFills = 0`,
  `refreshes = 1`, `fetches = 0`, and V1 snapshot cache entries for the three paths with scope
  A, version `1`, generation `0`; V2 refresh yields generation `1`, `changed =
  [["chg","file"]]`, `removed = [["rem","file"]]`, `invalidatedCache = [["chg","file"],
  ["rem","file"]]`, `invalidatedCacheKeys = [(["chg","file"],1),(["rem","file"],1)]`,
  `changedBackings` the V2 `["chg","file"]` spec, `removedBackings` the V1 `["rem","file"]` spec,
  `pendingFills = [(["chg","file"],2)]`, `pendingFillGeneration = 1`, empty retired handles,
  retired backings, and metadata changes; the snapshot cache drops changed/removed entries,
  keeps the `["keep","file"]` entry, old changed/removed cache files are absent while the keep
  file holds its exact bytes, no `.~tmp` remains; stale fills return accepted false, generation
  `1`, written false, cachePath none, write no new files, leave the snapshot value unchanged, and
  raise `staleFills` to `2` with `cacheWrites` still `3`; the generation-`1` fill is accepted,
  written at `R/users/1000/1000/content/chg/file~v2` with exact new bytes, updates the snapshot
  entry to version `2` generation `1`, preserves the keep entry and file, and leaves stats
  `staleFills = 2`, `cacheWrites = 4`, `fetches = 0`, `refreshes = 2`, with no `.~tmp`; close
  succeeds.
- **Why:** fills must be accepted only at the observed generation and cache invalidation must
  remove exactly changed/removed paths' old entries and files while preserving unchanged cache.

### DP5

- **Actor:** a caller opening backing and virtual metadata paths, refreshing changed/removed
  paths, reading pinned handles, releasing handles, and observing the fake resource ledger.
- **Boundary:** `Projector.openFile`, `Projector.refreshScope`, `Projector.handleRequest`
  (READ/RELEASE), `Projector.releaseFh`, `Projector.openRecords`, `Projector.stats`,
  `OpenRecord` retirement markers, the backing-resource acquire/retire ledger, `Fuse.Mem` node
  bindings and retired ids, and metadata virtual handle content.
- **Given:** root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP5`; scope A; layout V1 with dir
  `["docs"]` and metadata `{ version := 1, fields := [("k","old")] }`, backings
  `["docs","changed"]` backingId `21`, size `4`, version `1` and `["docs","removed"]` backingId
  `22`, size `5`, version `1`; layout V2 with the same dir, metadata `{ version := 2, fields :=
  [("k","new")] }`, backing `["docs","changed"]` backingId `23`, size `4`, version `2`, and
  `["docs","removed"]` omitted; fake fetcher scripted to return `"AAAA"` on the first changed
  fetch, `"BBBB"` on the second, and five `0x52` bytes for removed; fake metadata source
  returning none; resource IDs starting at `1`; default sink; `renderedV1` and `renderedV2`
  derived with `Provider.Metadata.renderJson` and checked against their exact JSON bytes.
- **When:** install scope A; open `["docs","changed"]`, `["docs","removed"]`, and
  `["docs",".metadata.json"]` with `openFile A credA`; read the metadata handle through
  `Projector.handleRequest` READ offset `0` size `renderedV1.size`; set layout V2 and await
  `refreshScope A`; inspect report, effects, records, ledger, retired ids, snapshot, stats; read
  the old metadata handle; open the metadata path again and read the new handle; open
  `["docs","changed"]` again and `["docs","removed"]` again; release old changed, old removed
  (through RELEASE request), old metadata, new changed, and new metadata handles; inspect retire
  ledger, stats, `.~tmp`, and close.
- **Then:** the three opens allocate exact records: changed `fh = 1`, `nodeId = 2`,
  `backingId = some 21`, `resource = some 1`, version `1`, not retired; removed `fh = 2`,
  `nodeId = 3`, `backingId = some 22`, `resource = some 2`, version `1`; metadata `fh = 3`,
  `nodeId = 4`, `backingId = none`, `resource = none`, version `1`, `storagePath =
  ["docs",".metadata.json"]`; fetch calls are exactly `(A,["docs","changed"],4)` then
  `(A,["docs","removed"],5)`; acquires are exactly `(A,["docs","changed"],21,1,1)` and
  `(A,["docs","removed"],22,1,2)`; the `renderedV1` READ returns exact bytes; changed/removed v1
  cache files hold their fetched bytes; stats have `opens = 3`, `fetches = 2`, `cacheWrites =
  2`, `retiredBackings = 0`; V2 refresh yields `.ok` generation `1`, `changed` containing
  `["docs",".metadata.json"]` and `["docs","changed"]`, `removed = [["docs","removed"]]`,
  `metadataChanged = [["docs",".metadata.json"]]`, `metadataUpdated` version `2` fields
  `[("k","new")]`, empty `metadataRemoved`, the V2 changed backing and V1 removed backing,
  `pendingFills = [(["docs","changed"],2)]`, `pendingFillGeneration = 1`, `retiredHandles =
  [1,2,3]`, `retiredBackings = [1,2]`, retire ledger exactly `[1,2]`; all old records are
  retired, changed/removed old records also have resources retired, metadata has no resource;
  old node ids `2`, `3`, `4` are retired and unbound; old changed/removed v1 cache files are
  absent; snapshot metadata is version `2` fields `[("k","new")]`; stats have `retiredHandles =
  3`, `retiredBackings = 2`; the old metadata handle still reads exact `renderedV1`; the new
  metadata open has version `2`, no backing/resource, `fh = 4`, a fresh unretired node id not
  equal to `4`, and its READ returns exact `renderedV2` with `renderedV2.size`; the second
  changed open fetches a third time, writes `changed~v2` with `"BBBB"`, returns `fh = 5`, a fresh
  unretired node id distinct from `2`, `backingId = some 23`, `resource = some 3`, version `2`,
  not retired; the third acquire is recorded; re-opening removed returns `.error .noent` without
  fetch, acquire, or record; stats after step 3 have `fetches = 3`, `opens = 5`, `cacheWrites =
  3`, `retiredBackings = 2`; releases of old changed/removed/metadata and new metadata do not
  retire again while releasing new changed retires `3` once, final ledger `[1,2,3]` with
  multiplicity one each, `retiredBackings = 3`, `releases = 5`, no `.~tmp`; close succeeds.
- **Why:** changed/removed paths must retire old node identifiers, mark old handles retired
  while preserving pinned virtual content, retire each external backing resource exactly once,
  and let new opens acquire fresh identifiers and resources for the new version.

### DP6

- **Actor:** a caller listing directories, opening and reading `.metadata.json` through
  `Projector.handleRequest`/`openFile`, invoking `reloadMetadata`, and refreshing via
  `refreshScope` while observing attributes, node IDs, pinned handles, and rendered metadata.
- **Boundary:** `Layout.metadataPaths`, `ProviderPlan.ofLayout` metadata records,
  `Provider.Snapshot.list`/`lookup`/`resolve`, `Provider.Metadata.renderJson`,
  `Projector.reloadMetadata`, `Projector.refreshScope` (`RefreshEffects.metadataChanged`,
  `metadataUpdated`, `metadataRemoved`), `Projector.openFile`, `Projector.handleRequest`,
  `Projector.layoutFor`, and the metadata-source ledger and stats.
- **Given:** root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP6`; scope A; layout V1 with dirs `["docs"]`
  mode `0o750` and `["static"]` mode `0o755`; backings `["docs","file"]` backingId `31`, size
  `4`, version `1` and `["static","file"]` backingId `32`, size `2`, version `1`; metadata `docs`
  `{ version := 1, fields := [("a","1"),("b","2")] }` and `static` `{ version := 1,
  fields := [("s","1")] }`; layout V2 adds backing `["added","file"]` backingId `33`, size `1`,
  version `1` with metadata unchanged; fake metadata source scripted for `(A,["docs"])` to return
  `.ok none` on the first call, `metadataV2 = { version := 2, fields := [("a","3"),("b","2"),
  ("c","4")] }` on the second, and `metadataV3 = { version := 2, fields := [("a","3"),
  ("b","9")] }` on the third, recording every `(scope, dir)` call; fake fetcher recording calls;
  resource ledger; default sink; projector; rendered metadata strings checked through
  `Provider.Metadata.renderJson` and exact JSON bytes.
- **When:** install scope A; verify metadata paths and plan metadata records; through
  `Projector.handleRequest` look up `docs` and `static`, opendir/readdir/releasedir both,
  look up and getattr both `.metadata.json` nodes, open the docs metadata path with `openFile A
  credA`, and read it; capture snapshot observations for `docs`, `static`,
  `docs/.metadata.json`, `static/.metadata.json`, and `static/file`; set layout V2 and await
  `refreshScope A` for the unrelated added backing; reload metadata for `docs` twice (none, then
  V2) and await `refreshScope A`; open and read the new docs metadata handle and getattr it;
  reload metadata for `docs` a third time (V3 field change at the same version) and await
  `refreshScope A`; read old/new handles and open/read the new V3 handle; inspect static
  observations, `.~tmp`, and close.
- **Then:** `Layout.metadataPaths V1` is `[["docs",".metadata.json"],
  ["static",".metadata.json"]]`, plan metadata records are the scope-A docs and static V1
  records, and no stored `.metadata.json` base entry exists; READDIR on `docs` and `static` each
  lists exactly the sorted virtual `".metadata.json"` (type `8`) and backing `"file"` (type `8`)
  entries, directory releases return empty, metadata lookups return virtual entries with
  `mode 0x8124`, size equal to the rendered V1 size, and `mtime = 1`, GETATTR on the docs
  metadata node reports `size = renderedV1.size`, `mtime = 1`, `mode = 0x8124`, `uid = 1000`,
  `gid = 1000`, `nlink = 1`, and the old docs metadata open has version `1`, no resource, and
  `nodeId = docsMetaNodeId`, with READ returning exact `renderedV1`; the snapshot observation
  carries the metadata node id and version `1`; the unrelated V2 refresh reports and effects
  `changed = [["added","file"]]`, empty metadata change/updated/removed lists, generation `0 →
  1`, unchanged snapshot attrs/versions/node ids for all five captured paths, the old metadata
  record still unretired, old READ still `renderedV1`, and no metadata-source call; the first
  reload returns `.ok false`, leaves the metadata spec V1, and raises `metadataLoads` to `1`; the
  second returns `.ok true`, sets the docs spec to `{ version := 2, fields := [("a","3"),
  ("b","2"),("c","4")] }`, records two `(A,["docs"])` calls, and raises `metadataLoads` to `2`;
  the following refresh changes exactly `["docs",".metadata.json"]`, reports `metadataChanged =
  [["docs",".metadata.json"]]`, `metadataUpdated` that V2 spec, empty `metadataRemoved`,
  generation `1 → 2`, preserves observations for docs dir, static dir, `static/file`, and
  `added/file`, retires the old metadata record while its READ still returns exact
  `renderedV1`, and the new V2 metadata open has version `2`, no resource, a fresh unretired node
  id distinct from the old metadata node id, READ exact `renderedV2` with its size, and GETATTR
  `size = renderedV2.size`, `mtime = 2`, `mode = 0x8124`; the third reload returns `.ok true` for
  the same-version field change, sets the docs spec to `{ version := 2, fields := [("a","3"),
  ("b","9")] }`, raises `metadataLoads` to `3` with exactly three `(A,["docs"])` source calls,
  and the following refresh reports changed `["docs",".metadata.json"]`, that V3 spec, generation
  `2 → 3`; old and V2 handles still read exact `renderedV1`/`renderedV2`, the new V3 open has
  version `2`, no resource, a fresh unretired node id distinct from V2, and READ returns exact
  `renderedV3` with size `renderedV3.size` differing from `renderedV2.size`; static directory
  and backing observations remain unchanged throughout; no `.~tmp` remains and close succeeds.
- **Why:** layout-generated metadata paths must list and resolve consistently, unrelated
  refreshes must preserve unchanged paths' attributes, versions, and node ids, and metadata
  version or field changes must surface as `dir ++ [".metadata.json"]` changes on refresh while
  new opens see new rendered bytes/size and already-pinned handles keep old content.

### DP7

- **Actor:** a caller of `Server.new`/`Server.installScope`/`Server.newPump`/
  `Server.refreshScope`/`Server.sink`/`Server.sink?`/`Server.sinkReady`/`Server.pump?` and
  `Server.handler`, driving the pump over `ScriptedSource` fuse/stop sources with an `INIT`
  frame and request frames.
- **Boundary:** public `DynamicProjection.Server` surface above, plus
  `LeanInFuseDevice.Pump` (`new`, `Hooks.onPump`, `Hooks.onNegotiated`, `toSink`,
  `emitInvalidations`, `runAsync`), `LeanInFuseDevice.ScriptedSource`, `Fuse.Session`
  negotiation/notification encoding, `LeanInFuse.Dynamic.Sink.emit`/`EmissionSummary`/
  `RefreshResult.emission`, and `Projector.mutex` request handling. No mount, device, or
  network.
- **Given:** group root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP7`; config
  `{ cacheRoot := R, blockingWorkers := 2 }`; scope `A`; layout `V1` with dir `["docs"]`
  mode `0o755`, backing `["docs","file"]` backingId `7`, size `4`, version `1`, mode
  `0o444`, and metadata `docs = { version := 1, fields := [("k","old")] }`; layout `V2`
  identical except backing `["docs","file"]` version `2` and metadata
  `{ version := 2, fields := [("k","new")] }`; fake fetcher returning 4 bytes `"AAAA"`
  and recording calls; fake metadata source returning none; fake resource ledger;
  `fuseS`/`stopS` scripted sources; `INIT` request frame unique `0x7101` with major `7`,
  minor `50`, `maxReadahead := 262144`, flags `0`, flags2 `0`; pre-refresh lookup frame
  unique `0x7102` for `"docs"` from root nodeid `1` in scope A; pre-refresh lookup frame
  unique `0x7103` for `"file"` from the docs node id in scope A; post-refresh lookup frame
  unique `0x7104` for `"file"` from the docs node id in scope A.
- **When:**
  1. Create `server ← Server.new config V1 fetcher.asFetcher metaSrc.asSource
     resources.asResources`. Before any pump exists, observe `Server.sinkReady server`,
     `Server.sink? server`, `Server.pump? server`, and call
     `(Server.sink server).emit [Fuse.Invalidation.entry 2 "docs".toUTF8]`,
     recording the returned `EmissionSummary`.
  2. Call `Server.installScope server scopeA`, recording its `RefreshOutcome`; read the
     shared projector state under `server.projector.mutex` and record `docsNode?` =
     `Fuse.Mem.nodeId? state ["docs"]` and `preFileNode?` =
     `Fuse.Mem.nodeId? state ["docs","file"]`. Both must be `none`: `installScope` allocates
     no path bindings.
  3. Create `fuseS` and `stopS` with `ScriptedSource.new (some 7)` and `(some 9)`;
     `pushRead (initFrame 0x7101 50)` and `signalReadable`; create join/counter cells for
     the caller-supplied hooks: `onPumpCount`, `pumpHookJoin`, `negotiatedJoin`,
     `negotiatedVersion?`. Build `hooks := { server.hooks with onPump := fun _pump => do
     increment onPumpCount; resolve pumpHookJoin; pure (), onNegotiated := fun version => do
     set negotiatedVersion? (some version); resolve negotiatedJoin }`.
     Construct `pump ← Server.newPump server fuseS.source stopS.source hooks
     { maxInFlight := 16, maxQueuedReplies := 16 }`. Observe `Server.pump?`,
     `Server.sinkReady`, `Server.sink?` immediately after construction (before running).
  4. Spawn `pump.runAsync` on the group's shared route; await `pumpHookJoin`, then
     `negotiatedJoin`, then `fuseS.awaitReadPending`. Observe `Server.sinkReady`,
     `Server.sink?`, `Server.pump?`, `onPumpCount`, and `negotiatedVersion?`.
  5. Push the pre-refresh `"docs"` lookup frame `0x7102` (parent nodeid `1`), call
     `fuseS.awaitReadPending`; under `server.projector.mutex` read and record `docsNode?` =
     `Fuse.Mem.nodeId? state ["docs"]` (now expected `some id`, allocated by this lookup).
  6. Push the pre-refresh `"file"` lookup frame `0x7103` with parent `docsNode`, call
     `fuseS.awaitReadPending`; under `server.projector.mutex` read and record `oldFileNode?` =
     `Fuse.Mem.nodeId? state ["docs","file"]` (now expected `some id`, allocated by this
     lookup).
  7. `Projector.setLayout server.projector scopeA V2`; call
     `res ← Server.refreshScope server scopeA`; record `res`. Do not read
     `Fuse.Mem.nodeId? state ["docs","file"]` for the new node before the post-refresh
     lookup; refresh itself allocates no new binding.
  8. Push the post-refresh `"file"` lookup frame `0x7104` with parent `docsNode`, call
     `fuseS.awaitReadPending`; only then read the shared state under
     `server.projector.mutex` for `newFileNode?` =
     `Fuse.Mem.nodeId? state ["docs","file"]` and whether `oldFileNode` is retired
     (`Fuse.Mem.isRetiredNodeId state oldFileNode`).
  9. Signal stop (`stopS.signalReadable`), push EOF (`fuseS.pushEof`), await the pump task
     result; snapshot `fuseS` and `stopS`.
- **Then:**
  - Before any pump: `Server.sinkReady server = false`, `Server.pump? server = none`,
    `Server.sink? server = none`, and the pre-onPump emission summary is exactly
    `{ emitted := 0, suppressed := [] }` (empty summary; no error, no frames).
  - `Server.installScope server scopeA` succeeds at generation `0`; no path node bindings
    are pre-allocated: `docsNode? = none` and `preFileNode? = none` in the shared state.
  - Immediately after `Server.newPump` and before running: `Server.pump? server` is `some`
    (the constructed pump is captured in `pumpCell`), while `Server.sinkReady server = false`
    and `Server.sink? server = none` because `onPump` has not yet run.
  - After awaiting the hooks: `Server.sinkReady server = true`, `Server.sink? server` is
    `some sink`, `Server.pump? server` is `some pump`, `onPumpCount = 1` (the caller-supplied
    hook ran exactly once), and `negotiatedVersion?` is `some v` with `v.major = 7` and
    `v.minor = 45` (INIT minor `50` capped by the session kernel minor `45`).
  - The pre-refresh `"docs"` lookup reply frame with unique `0x7102` is a complete valid
    reply frame decoding to an entry whose `nodeid` equals the shared-state `docs` binding
    (`docsNode?`); `docsNode?` is `some id`.
  - The pre-refresh `"file"` lookup reply frame with unique `0x7103` is a complete valid
    reply frame decoding to an entry whose `nodeid` equals the shared-state old
    `["docs","file"]` binding (`oldFileNode?`); `oldFileNode?` is `some id` and `docsNode`
    and `oldFileNode` are distinct node ids.
  - `Server.refreshScope server scopeA` returns `.ok result` with
    `result.report.generation = 1`; `result.report.changed` contains both
    `["docs", ".metadata.json"]` and `["docs", "file"]`; `result.invalidations` is nonempty
    and derives from the old `["docs","file"]` binding:
    - it contains `Fuse.Invalidation.entry docsNodeId "file".toUTF8` (entry for parent docs /
      name `file`),
    - it contains `Fuse.Invalidation.inode oldFileNodeId 0 0` (old file inode), and
    - it contains `Fuse.Invalidation.inode docsNodeId 0 0` (affected parent directory
      inode);
    - every invalidation in `result.invalidations` is one of those three values (no
      invalidation for added paths that were never bound);
    - `result.emission` has `emitted = result.invalidations.length`, `emitted > 0`, and
      `suppressed = []` (negotiated minor `45` supports notifications, so no typed
      suppression).
  - The pump's fuse writes contain complete frames; the unique-0 notification frames decode
    in order to exactly `result.invalidations` (each frame's `Fuse.decodeNotification` value
    equals the corresponding derived invalidation), with frame count equal to
    `result.emission.emitted`.
  - The post-refresh `"file"` lookup reply frame with unique `0x7104` decodes to an entry
    whose `nodeid` equals `newFileNode` read from shared state after the lookup;
    `newFileNode` is distinct from `oldFileNode`; `Fuse.Mem.isRetiredNodeId` reports
    `oldFileNode` retired in the shared state.
  - The pump task completes cleanly with `.ok ()`; both `fuseS.snapshot.closeCalls` and
    `stopS.snapshot.closeCalls` equal `1`; no source or pump error is observed; no mount,
    `/dev/fuse`, clock, sleep, timeout, thread, or network mechanism is used.
- **Why:** the server seam must install `Pump.toSink pump` only when `Hooks.onPump` runs,
  report an empty emission summary before that installation, route requests through the
  shared projector mutex, and cause `Refresher`-derived invalidations from
  `Server.refreshScope` to be emitted as validated kernel notification frames through the
  pump writer, now exercised with the real Fuse allocation lifecycle: bindings are
  allocated by lookup, refresh retires an existing old binding, and the fresh binding is
  allocated by the post-refresh lookup. This asserts the protocol ordering without changing
  Fuse and without hard-coding node ids beyond root `1`.

---

### DP8

- **Actor:** a caller of `Server.new`, `Projector.setLayout`, `Server.installScope`,
  `Server.refreshScope`, `Server.handler`, `Projector.handleRequest`, `Projector.openFile`,
  `Projector.fillCache`, `Projector.reloadMetadata`, `Projector.stats`,
  `Projector.openRecords`, `Server.close`, and the runner/audit (`tests/dynamic-example/run.sh`,
  `tests/dynamic-example/audit.sh`); plus the read-only audit that inspects the repository
  against base `d6e45d3423d017d9f86b6a6580c0ad90642b5b61`.
- **Boundary:** the public `DynamicProjection` types and `Server`/`Projector` API, the fake
  fetcher/metadata-source/resource ledgers, content-cache files under a temporary root, and
  the script/audit observation surfaces of `run.sh` and `audit.sh`. The audit observes Git
  diffs against the base revision and file contents without mutating the worktree.
- **Given:** group root `R = DYNAMIC_PROJECTION_CACHE_ROOT/DP8`; valid config
  `{ cacheRoot := R, blockingWorkers := 2 }`; invalid configs `{ cacheRoot := R,
  blockingWorkers := 0 }` and `{ cacheRoot := "", blockingWorkers := 2 }`; scopes `A` and `B`;
  layouts:
  - `A1`: dir `["docs"]` mode `0o755`; backings `["docs","keep"]` backingId `7`, size `2`,
    version `1`, mode `0o444`; `["docs","removed"]` backingId `8`, size `5`, version `1`,
    mode `0o444`; metadata `docs = { version := 1, fields := [("k","A1")] }`;
  - `A2`: same dir `["docs"]`; backings `["docs","keep"]` unchanged (backingId `7`, size `2`,
    version `1`) and new `["docs","changed"]` backingId `11`, size `4`, version `2`, mode
    `0o444` (old `["docs","removed"]` omitted); metadata
    `docs = { version := 2, fields := [("k","A2")] }`;
  - `B1`: dir `["b"]` mode `0o755`; backing `["b","file"]` backingId `9`, size `3`,
    version `1`, mode `0o444`; metadata `b = { version := 1, fields := [("k","B1")] }`;
  - fake fetcher scripted by `(scope, path)`: `(A,["docs","keep"]) → "KK"` (bytes
    `[0x4B,0x4B]`), `(A,["docs","removed"]) → "RRRRR"` (five `0x52`), `(A,["docs","changed"]) →
    "CCCC"` (four `0x43`), `(B,["b","file"]) → "BBB"` (three `0x42`), recording every call;
    fake metadata source returning `.ok none` and recording calls; fake resource ledger
    starting at resource `1`; request headers for scopes A and B with distinct increasing
    uniques; expected metadata bytes `renderedA1` (A1 metadata), `renderedA2` (A2 metadata)
    computed via `Provider.Metadata.renderJson`; `audit.sh` labels A1–A7 and final summary
    `ok DP8 (7 checks)`.
- **When:**
  1. **Invalid-config refusals:** call `Server.new` with each invalid config and the A1
     layout plus fake dependencies; capture the thrown error text; inspect fetcher calls,
     metadata calls, resource acquires, and existence of `R / "users"`. On a valid-config
     server before any pump, call `Server.runAsync` and capture the returned result; observe
     `Server.pump?`, `Server.sinkReady`, `Server.sink?`.
  2. **Two-scope setup:** create valid `server ← Server.new config A1 ...`; call
     `Projector.setLayout server.projector scopeB B1`; call `Server.installScope server scopeA`
     and `Server.installScope server scopeB`, observing each outcome's generation and
     `Projector.stats`; inspect snapshots/metadata/cache directories for A and B.
  3. **Static handler and projector opens:** through
     `(LeanInFuseDevice.Pump.memHandler server.projector.mutex).handle` send LOOKUP requests
     for A `"docs"` from root nodeid `1`, A `"keep"` and `"removed"` under the docs node id,
     and B `"b"` from root nodeid `1` under scope B, then LOOKUP `"file"` under the b node;
     record node ids and replies. Through `Server.handler.handle` send OPEN requests for:
     the A docs `.metadata.json` node; the A docs `keep` node; and (after the refresh in step
     4) the refreshed A docs `.metadata.json` node and the A docs `changed` node. Through
     `Projector.openFile` open A `["docs","removed"]` with `credA` and B `["b","file"]` with
     `credB`; record records, cache files, fetcher calls, and resource acquires. Read the
     A1 metadata handle through `Projector.handleRequest` READ offset `0` size
     `renderedA1.size`.
  4. **Refresh A changing/removing backing and metadata:** call
     `Projector.setLayout server.projector scopeA A2`; call
     `res ← Server.refreshScope server scopeA`; inspect report, effects, records, retired
     node ids, resource retire ledger, cache files, A and B snapshots/stats, and B's layout.
     Read the old A1 metadata handle through `Projector.handleRequest` READ; then open the
     refreshed A `.metadata.json` node through `Server.handler.handle` and read the new
     metadata handle through `Projector.handleRequest` READ offset `0` size `renderedA2.size`.
  5. **Release and cleanup:** send RELEASE requests through `Projector.handleRequest` for
     every open handle (A keep, A old metadata, A old removed, A new metadata, A new changed,
     B file); inspect `Projector.openRecords`, resource retire ledger, stats, cache files,
     and `.~tmp` absence under `R`.
  6. **Close and closed refusals:** call `Server.close server` twice; after close call
     `Server.installScope`, `Projector.openFile`, `Projector.fillCache`,
     `Projector.reloadMetadata` (capture thrown errors), and `Server.refreshScope` (capture
     returned typed result), then call `Server.close` a second time and observe no new
     resource/fetch/cache activity and no `.~tmp`.
  7. **Audit A1–A7 (invoked alongside DP8):** run `bash tests/dynamic-example/audit.sh`
     against the worktree at the final bytes (and `tests/dynamic-example/run.sh` runs it
     after the check executable), observing its per-check output, final summary, exit
     status, and unchanged `git status --porcelain` before/after.
- **Then:**
  - **Invalid config:** both invalid `Server.new` calls throw `IO.Error` whose text contains
    `DynamicProjection: invalid configuration:`; the `blockingWorkers = 0` call's text also
    contains `blockingWorkers=0`, and the empty-root call's text contains
    `cacheRoot must be non-empty and blockingWorkers positive (blockingWorkers=2)`; the
    fetcher and metadata-source ledgers have zero calls, the resource ledger has zero
    acquires, and `R / "users"` does not exist.
  - **Before pump:** `Server.runAsync` on a server with no pump returns
    `.error (.invalidDescriptor "Server.runAsync called before Server.newPump")`;
    `Server.pump? server = none`, `Server.sinkReady server = false`,
    `Server.sink? server = none`.
  - **Two-scope setup:** both install outcomes report generation `0`; stats `refreshes = 2`;
    A's and B's snapshots each generation `0` with their own metadata records
    (`[("k","A1")]` and `[("k","B1")]`), and `Projector.layoutFor scopeA` / `scopeB` remain
    A1 / B1; no cache file exists before fills.
  - **Static handler/projector opens:**
    - `Pump.memHandler` LOOKUP replies are valid entries; A docs/keep/removed node ids match
      the shared-state bindings (`Fuse.Mem.nodeId?` under `server.projector.mutex`), B b/file
      node ids match B's shared-state bindings, A and B node ids are distinct, and B's
      snapshot/metadata/node ids are not affected by A's layout setting.
    - The A1 `.metadata.json` OPEN through `Server.handler` returns `.ok (.open outMeta)` with
      `backingId = 0`, and the A1 metadata `OpenRecord` has `scope = A`, `version = 1`,
      `backingId = none`, `resource = none`, `storagePath = ["docs", ".metadata.json"]`,
      not retired; the A1 metadata READ returns exact bytes `renderedA1` with size
      `renderedA1.size`; no fetch or resource acquire was caused by the virtual metadata
      open.
    - The A keep OPEN through `Server.handler` returns `.ok (.open outKeep)` with
      `backingId = 7`; the keep record has `version = 1`, `backingId = some 7`,
      `resource = some 1`, not retired; the first fetch call is exactly
      `(A, ["docs","keep"], 2)`; `keep~v1` cache file holds exact `"KK"`; the A removed open
      records `backingId = some 8`, `resource = some 2`, `version = 1`, fetches
      `(A, ["docs","removed"], 5)`, writes `removed~v1` with exact five `0x52` bytes; the
      B `file` open records `backingId = some 9`, `resource = some 3`, `version = 1`, fetches
      `(B, ["b","file"], 3)`, writes `B`'s scope cache file with exact `"BBB"`; fetch calls
      are exactly those four calls in order, cache files exist at `contentCachePath?` for
      each opened backing, acquire ledger records resources `1, 2, 3` in that order, and
      stats after these opens have `fetches = 3`, `cacheWrites = 3`, `opens = 4`.
  - **A refresh to A2:**
    - `Server.refreshScope server scopeA` returns `.ok result` with
      `result.report.generation = 1`; `result.report.changed` contains
      `["docs", ".metadata.json"]` and `["docs", "changed"]`;
      `result.report.removed = [["docs", "removed"]]`; effects have
      `metadataChanged = [["docs", ".metadata.json"]]`,
      `metadataUpdated = [A2 metadata spec]`,
      `metadataRemoved = []`, `changedBackings` containing the A2 changed backing
      (`path = ["docs","changed"]`, `backingId = 11`, `size = 4`, `version = 2`),
      `removedBackings` containing the A1 removed backing (`path = ["docs","removed"]`,
      `backingId = 8`, `size = 5`, `version = 1`), `pendingFills = [(["docs","changed"], 2)]`,
      `pendingFillGeneration = 1`, `retiredHandles` containing the old metadata fh and the
      old removed fh (and not the unchanged keep fh), `retiredBackings` containing resource
      `2`; the resource retire ledger is exactly `[2]`.
    - The old metadata record and old removed record are marked `retired = true`; the old
      removed record also has `resourceRetired = true`; the keep record remains unretired;
      the old removed cache file is absent; the keep cache file still holds exact `"KK"`;
      B's cache file still holds exact `"BBB"` and B's snapshot, metadata, node ids, layout,
      and open record are unchanged; stats have `refreshes = 3`, `retiredHandles = 2`,
      `retiredBackings = 1`, with fetch count still `3` (refresh itself does not fetch).
    - The old A1 metadata handle READ through `Projector.handleRequest` still returns exact
      `renderedA1` (pinned content survives retirement); opening the refreshed A docs
      `.metadata.json` node through `Server.handler` returns `.ok (.open outMeta2)` whose
      record has `version = 2`, `backingId = none`, `resource = none`, a fresh unretired node
      id distinct from the old metadata node id, and its READ through
      `Projector.handleRequest` returns exact `renderedA2` with size `renderedA2.size`; the
      refreshed metadata GETATTR reports `size = renderedA2.size` and `mtime = 2` if observed.
    - Opening the refreshed A `docs/changed` node through `Server.handler` returns
      `.ok (.open outChanged)` with `backingId = 11`; its record has `version = 2`,
      `resource = some 4`, `backingId = some 11`, not retired, with a fresh node id distinct
      from the retired removed node; the fourth fetch call is exactly
      `(A, ["docs","changed"], 4)` returning `"CCCC"`; `changed~v2` cache file holds exact
      `"CCCC"`; stats `fetches = 4`, `cacheWrites = 4`, `opens = 6` (including both metadata
      opens), and the changed record is not retired.
  - **Release/cleanup:** after the six RELEASE requests, `Projector.openRecords` is empty;
    `stats.releases = 6`; the retire ledger has length `4` and each acquired resource id
    (`1, 2, 3, 4`) occurs exactly once (`2` from refresh retirement, `1` from keep release,
    `4` from changed release, `3` from B file release); `stats.retiredBackings = 4`; the old
    removed record's late release does not retire resource `2` again; final cache files are
    exactly keep~v1 (`"KK"`), changed~v2 (`"CCCC"`), B's file~v1 (`"BBB"`), with removed~v1
    absent; no `.~tmp` file exists under `R`.
  - **Close/refusals:** `Server.close server` succeeds twice with no exception and no new
    cache/fetch/resource activity; after close, `Server.refreshScope server scopeA` returns
    `.error (.blockingFailed "projector is closed")`; `Server.installScope`,
    `Projector.openFile`, `Projector.fillCache`, and `Projector.reloadMetadata` each throw
    `IO.Error` whose text contains `DynamicProjection: projector is closed`; `openRecords`
    remains empty and no `.~tmp` remains.
  - **Audit A1–A7:** `bash tests/dynamic-example/audit.sh` prints exactly one
    `ok DP8/A1` … `ok DP8/A7` line per check and final `ok DP8 (7 checks)` with exit `0`
    on the final bytes (each failing check prints `FAIL DP8/<label>: <detail>` and exits
    `1`). A1 proves owned-path confinement and that `Fuse/`, `packages/leanin-fuse/`,
    `packages/leanin-fuse-device/` code, `examples/cached-projection/` code, `tests/example/`,
    `tests/dynamic/` other than `tests/dynamic/README.md`, `tests/mounted/`, and all other
    non-owned paths are byte-identical to base `d6e45d3423d017d9f86b6a6580c0ad90642b5b61`
    (direct diff exit 0); the six documentation paths `README.md`, `AGENTS.md`, `ROADMAP.md`,
    `tests/dynamic/README.md`, `examples/cached-projection/README.md`, and
    `packages/leanin-fuse-device/README.md` may differ from that base for the release
    documentation, and example declarations stay in `DynamicProjection`; A2 proves the exact
    four requirements and
    manifest/toolchain pins; A3 proves allowed imports and the five root-module imports
    (`DynamicProjection.Server` included); A4 proves no forbidden Lean/shell mechanism and
    that `IO.Ref`/`IO.mkRef` occur only in the allowlisted `Server.lean` `sinkSlot`/`pumpCell`
    lines; A5 proves contract headings `### DP1` … `### DP8` and check registrations
    `("DPn", dpnGroup)` for all eight; A6 proves runner integration and audit self-behavior
    (temp-dir cleanup, output/exit paths, no omitted-case text); A7 proves README content
    and that `git status --porcelain` is unchanged by the audit. `tests/dynamic-example/run.sh`
    runs package build, check-target build, check executable under a temp
    `DYNAMIC_PROJECTION_CACHE_ROOT`, and `audit.sh`, prints `ok`/`FAIL` per step, cleans the
    temp root on EXIT/INT/TERM/HUP, contains no skip word/sleep/timeout/flock/network, and
    exits 0 only when every step passes.
- **Why:** the reference example must demonstrate the complete dynamic projection lifecycle
  end to end — two scopes, shared-mutex handler access, metadata and backing fills, refresh
  effects/retirement with pinned reads, exactly-once resource retirement, idempotent close and
  typed refusals — while the read-only audit mechanically proves no library or adapter API
  was added and every package/runner/documentation invariant holds.
