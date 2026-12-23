# Cached-projection composition behavior contract

Behavior of the `examples/cached-projection` package and the deterministic check under
`tests/example/`, expressed through the public `CachedProjection` API, the public `Fuse`
primitives (`Provider`, `Mem`, `Projection`, `Op`, `Wire`, `Session`), and the per-user cache
layout under the temporary cache root supplied by `CACHED_PROJECTION_CACHE_ROOT`.

Each scenario names its actor, the public boundary it crosses, the observable state and actions,
the outcome that must hold, and the requirement intent. Check groups use the same CP identifiers.

---

### CP1

- **Actor:** a caller of the public `CachedProjection` types and `Service` API, and a builder
  running the example package build.
- **Boundary:** `CachedProjection.Config`, `Config.valid`, `Config.usersDir`, `scopeDir`,
  `percentEncodeComponent`, `encodeStoragePath?`, `cachePath?`, `metadataStoragePath`,
  `ServiceError`, `Service.new`, `Service.close`, `Service.stats`, and the package targets
  `CachedProjection` and `cached-projection-check`.
- **Given:** a temporary cache root `root` (`CACHED_PROJECTION_CACHE_ROOT/CP1`); valid config
  `{ cacheRoot := root, blockingWorkers := 2 }`; invalid configs
  `{ cacheRoot := root, blockingWorkers := 0 }` and `{ cacheRoot := "", blockingWorkers := 2 }`;
  scopes `A = { uid := 1000, gid := 1000 }`, `B = { uid := 2000, gid := 1000 }`; normal paths
  `["a","b"]` and `["a"]`; root path `[]`; non-normal paths `[".",]`, `[".."]`, `["a","","b"]`;
  path with encodable components `["a/b","x%y","a..b","é"]`; metadata dir `["a"]`; fake fetcher
  and metadata source that fail if called during construction or validation.
- **When:** evaluate `Config.valid`; compute `usersDir`, `scopeDir`, `cachePath?`,
  `encodeStoragePath?`, `metadataStoragePath`, and `percentEncodeComponent`; call `Service.new`
  with each invalid config; call `Service.new` with the valid config, read `Service.stats`, close
  it, and close it again; build the package and check target through `tests/example/run.sh`.
- **Then:** `Config.valid` is true for the valid config and false with `blockingWorkers = 0` or
  `cacheRoot = ""`; `usersDir` is `root / "users"`; `scopeDir A` is
  `root / "users" / "1000" / "1000"` and `scopeDir B` is `root / "users" / "2000" / "1000"` with
  unpadded decimal components; `cachePath? valid A ["a","b"] = some (root / "users" / "1000" /
  "1000" / "a" / "b")`; `encodeStoragePath? ["a","b"] = some ["a","b"]`;
  `metadataStoragePath ["a"] = ["a", ".metadata.json"]`; `cachePath? valid A ["a",
  ".metadata.json"]` has final component `.metadata.json` and parent
  `root/users/1000/1000/a`; `encodeStoragePath? [] = none` and `cachePath? valid A [] = none`;
  for `[".",]`, `[".."]`, `["a","","b"]`, both helpers return `none`; `percentEncodeComponent
  "a/b" = "a%2Fb"`, `"x%y" = "x%25y"`, `"a..b" = "a..b"`, `".metadata.json" =
  ".metadata.json"`, and `"é" = "%C3%A9"` with uppercase hex; the encoded test set is pairwise
  distinct and contains no `/`; `Service.new` with `blockingWorkers = 0` throws an `IO.Error`
  whose text contains `CachedProjection: invalid configuration: blockingWorkers must be positive
  (got 0)`; `Service.new` with empty `cacheRoot` throws an `IO.Error` whose text contains
  `CachedProjection: invalid configuration: cacheRoot must not be empty`; neither invalid call
  creates `root/users` or any cache file and neither calls the fetcher or metadata source;
  `Service.new` with the valid config succeeds; `Service.stats` is all zero; `Service.close`
  succeeds twice without error; the package builds `CachedProjection` and the
  `cached-projection-check` executable using only `fuse` and LeanIn v0.31.0, with no additional
  module import.
- **Why:** the example's configuration, cache path layout, and lifecycle entry points are the
  public surface every other composition behavior depends on.

### CP2

- **Actor:** a fake kernel driving public `Fuse.Session` requests and replies and a caller
  invoking `Service.handleRequestAsync`; a parallel caller driving a public `Fuse.Mem.State`
  mirror with `Fuse.Mem.handleRequest`.
- **Boundary:** `Fuse.Session.init`/`onMessage`/`onReply`,
  `Fuse.encodeRequest`/`encodeReply`/`decodeRequest`/`decodeOutHeader`/`decodeEntryOut`/
  `decodeAttrOut`/`decodeOpenOut`/`decodeStatfsOut`, `Service.handleRequestAsync`, and direct
  `Fuse.Mem.handleRequest` on the same provider model.
- **Given:** a fresh Service over `CACHED_PROJECTION_CACHE_ROOT/CP2` with a fake fetcher
  returning fixed 5 bytes for backing `["dir","file"]` (declared size `5`, `backingId = 7`, mode
  `0o444`, uid `0`, gid `0`), a fake metadata source returning `none` for all calls, and
  `Fuse.Mem` setup registering directory `["dir"]` (mode `0o755`, uid `0`, gid `0`) and backing
  `["dir","file"]`; a mirror `Fuse.Mem.State` built with the same `putBaseEntry` calls from
  `Fuse.Mem.empty`; request headers with `uid = 0`, `gid = 0`, `pid = 1234` and distinct uniques.
- **When:** send an encoded INIT (`major = 7`, kernel minor) to `Session.onMessage
  (Session.init {})` and decode its encoded reply; dispatch LOOKUP `"dir"` from nodeid 1,
  GETATTR root, GETATTR `dir`, OPEN `dir` flags `0`, OPENDIR `dir` flags `0`, READDIR at offset
  `0` size `4096`, RELEASEDIR, LOOKUP `"file"`, GETATTR `"file"`, OPEN `"file"` flags `0`, READ
  the backing handle at offset `0` size `5`, RELEASE it, STATFS, LOOKUP a missing name, direct
  LOOKUP requests for `"."`, `".."`, `"a/b"`, ACCESS read mask `4` and write mask `2` on the
  backing node, and direct Service requests for `.unknown 99`, `.init`, `.forget`, and
  `.destroy`, feeding every Service result back through `Session.onReply`; feed an unknown
  opcode `99` wire request, FORGET, and DESTROY through `Session.onMessage`; drive the same
  non-miss request sequence directly against `Fuse.Mem.handleRequest` from the mirror state with
  identical headers and compare replies pairwise.
- **Then:** INIT yields exactly one `.reply unique (.ok (.init negotiated))` with
  `negotiated = { major := 7, minor := 45, maxReadAhead := 131072, flags := 0, maxBackground :=
  12, congestionThreshold := 9, maxWrite := 131072, timeGran := 0, maxPages := 32,
  mapAlignment := 0, flags2 := 0, maxStackDepth := 0, requestTimeout := 0 }`, session phase
  moves from `.uninitialized` to `.initialized`, and no service/fetcher work occurs; each
  Session-dispatched request produces a pending unique and then a `.reply unique result` equal
  to the corresponding `Service.handleRequestAsync` result; encoded reply bytes have out-header
  unique equal to the request unique and `len = 16 + payload.size` (or `16` for errors); LOOKUP
  and GETATTR payloads decode to `EntryOut`/`AttrOut` matching `Fuse.Mem.wireAttr` for the
  resolved node; missing LOOKUP yields `.noent`; LOOKUP `"."`, `".."`, `"a/b"` yield `.inval`;
  OPEN directory yields `.isdir`; OPENDIR backing yields `.notdir`; READ bad fh yields `.badf`;
  RELEASE unknown fh yields `.ok .empty`; ACCESS read mask `4` on the 0444 backing as uid 0
  yields `.ok .empty` and write mask `2` yields `.rofs`; allowed backing OPEN returns
  `.ok (.open { fh := 1, openFlags := 0, backingId := 7 })`; the fetcher is called once for that
  open and zero times for non-open requests; the persistent file equals the fetched bytes; READ
  through the backing handle returns `.nosys`; RELEASE removes the handle so a subsequent READ
  returns `.badf`; OPEN directory consumes no handle; READDIR on `dir` includes the
  `.metadata.json` virtual entry with dirent type `8` without calling the metadata source; direct
  requests for `.unknown 99`, `.init`, `.forget`, and `.destroy` return `.inval`; every compared
  non-miss reply equals `Fuse.Mem.handleRequest` on the mirror state in result, node IDs, wire
  attrs, sorted dirents, directory handles, and error tags; no `.~tmp` remains and only the
  single backing cache file is created.
- **Why:** the example must compose with the public session and in-memory reference surfaces
  without altering their read-only protocol behavior.

### CP3

- **Actor:** a caller of `Service.close`, `Service.stats`, setup operations, and
  `Service.handleRequestAsync`.
- **Boundary:** `Service.close`, `Service.stats`, `Service.putBaseEntry`/`putShadowEntry`/
  `putRemap`/`putPolicy`/`putMetadata`/`invalidate`/`invalidateScope`, and
  `Service.handleRequestAsync`.
- **Given:** a fresh Service over `CACHED_PROJECTION_CACHE_ROOT/CP3` with registered directory
  `["dir"]` and backing `["dir","file"]` (size `4`, `backingId = 11`, mode `0o444`, uid `0`, gid
  `0`), metadata `{ version := 1, entries := [("k","v")] }` for scope `A = {uid := 1000, gid :=
  1000}` and dir `["dir"]`, and a fake fetcher returning 4 bytes; allow one backing open and one
  metadata lookup/open first so a cache file, metadata file, handle, and non-zero counters
  exist; snapshot the cache tree file list and stats.
- **When:** call `Service.close` twice; then call `handleRequestAsync` for backing `.open` flags
  `0`, write-intent `.open` flags `1`, `.lookup`, `.opendir` flags `0`, metadata `.open` flags
  `0`, `.getattr`, `.read` on the earlier backing handle; call every setup and invalidation
  operation with valid arguments; read `Service.stats` and list files under the cache root.
- **Then:** both closes complete without error; stats after close equal the snapshot; every
  request after close returns `.error .io` (including write-intent open, whose closed gate
  precedes the read-only gate) and increments no counter; fetcher and metadata source call counts
  are unchanged; every setup and invalidation operation after close returns `.error .io` and
  changes no files or state; the file set under the root equals the snapshot.
- **Why:** closing the service must be idempotent and must stop all further cache, fetcher, and
  metadata work.

### CP4

- **Actor:** a caller issuing requests for two `UserScope` identities through
  `Service.handleRequestAsync`.
- **Boundary:** `Service.handleRequestAsync`, `Config`/`scopeDir`/`cachePath?`, the per-user
  filesystem cache layout and contents, and fake `Fetcher`/`MetadataSource` call arguments and
  counts.
- **Given:** a fresh Service over `CACHED_PROJECTION_CACHE_ROOT/CP4`; scopes `A = {uid := 1000,
  gid := 1000}`, `B = {uid := 2000, gid := 1000}`; directory `["dir"]` mode `0o755`; backing
  `["dir","file"]` size `6`, `backingId = 21`, mode `0o400`, uid `1000`, gid `1000`; fake
  fetcher returning the fixed 6-byte A-scope bytes for A and fixed 6-byte B-scope bytes for B,
  recording every `(scope, path, size)` call; fake metadata source returning `Metadata A` for
  scope A and `Metadata B` for scope B on dir `["dir"]`, recording calls; weird normal path
  `["weird","a/b","x%y","a..b"]` with a 3-byte backing entry.
- **When:** verify lookup of `".."` and direct cache helpers on non-normal paths; issue allowed
  OPEN flags `0` for A on `["dir","file"]`; issue OPEN flags `0` for B while the entry denies B;
  read A's file; issue lookup/open of `.metadata.json` under `["dir"]` for A and B; grant B
  access by registering a replacement base entry at `["dir","file"]` with mode `0o404` and a gid
  that places B in the other-permission class, then open as B; open as A again; open the weird
  path as A; inspect all cache files and call records.
- **Then:** after A's first allowed open the file at `cachePath? config A ["dir","file"]` has
  the exact 6 A-scope bytes, the fetcher records exactly one call `(A, ["dir","file"], 6)`,
  `fetches = 1`, `cacheHits = 0`, `scopeDir config B` does not exist, and no B path file exists;
  B's denied open returns `.acces`, B's fetcher call count stays `0`, total fetches stays `1`, no
  B directory or file is created, A's file bytes remain unchanged, and `readOnlyRefusals` is
  unchanged; A's metadata lookup/open writes rendered `Metadata A` at `cachePath? config A
  ["dir", ".metadata.json"]` and B's writes rendered `Metadata B` at the B path from source
  calls with the exact scope and dir, A's file remains A's after B's request, and each file
  equals `Provider.Metadata.renderJson` of that scope's metadata; after the replacement base
  entry, exact path files across scopes for `["dir","file"]` are removed and the generation
  bumps, B's next open fetches once with `(B, ["dir","file"], 6)` and writes the B bytes under B's
  path, A's next open misses and fetches once with `(A, ["dir","file"], 6)` writing the A bytes
  under A's path, and the two files hold distinct scope-specific bytes; the weird path's A cache
  path lies under `scopeDir config A` with components `weird/a%2Fb/x%25y/a..b`, its file has the
  exact 3 fetched bytes, `cachePath?` is `none` for any path containing `".."`, `"."`, `""`, or
  root `[]`, a lookup of `".."` returns `.inval` and creates no file; fetcher calls record exact
  scope, storage path, and declared size, and no scope reads or reuses another scope's file or
  metadata.
- **Why:** per-user cache isolation and authorization before miss work are the security core of
  the example.

### CP5

- **Actor:** a caller issuing allowed backing OPENs sequentially and concurrently through
  `Service.handleRequestAsync`, and constructing fresh Services over the same cache root.
- **Boundary:** `Service.handleRequestAsync` backing miss path, `Service.new`,
  `Service.putBaseEntry`/`putPolicy`, `Service.stats`, cache files under `cachePath?`,
  temporary `.~tmp` absence, and fake `Fetcher` call recording and gates.
- **Given:** fresh temporary subdirectories under `CACHED_PROJECTION_CACHE_ROOT/CP5`;
  directory `["dir"]` mode `0o755`; backing `["dir","file"]` size `8`, `backingId = 31`, mode
  `0o444`, uid `0`, gid `0`; scope `A = {uid := 1000, gid := 1000}`; fake fetcher scripting the
  exact 8 A bytes for normal calls plus gated and failure outcomes.
- **When:** (a) open `["dir","file"]` flags `0` as A once and again in the same Service; (b)
  construct a fresh Service over the same root, register the directory and backing entries and a
  separate path's first policy, and open; (c) pre-create an exact-size cache file at the
  expected path and open in a fresh Service, then pre-create a wrong-size file at another path
  and open in a fresh Service; (d) script the first fetch to signal entry and wait on a release
  gate, spawn two `Task.Async` opens for the same key, wait for entry, release, and await both;
  (e) script two distinct-key gated fetches with independent entry signals and a shared release,
  spawn both opens, wait until both entries are recorded, then release and await both; (f)
  script fetcher `.error .acces`, an IO exception `fetch boom`, and a wrong-size result, with a
  retry after `.error .acces`.
- **Then:** (a) first open returns `.ok (.open { fh := 1, openFlags := 0, backingId := 31 })`,
  `fetches = 1`, `fetchFailures = 0`, `cacheHits = 0`, the cache file has the exact 8 bytes, no
  `.~tmp` exists, the fetch call is `(A, ["dir","file"], 8)`; second open returns
  `.ok (.open { fh := 2, openFlags := 0, backingId := 31 })` with no fetch, `cacheHits = 1`, and
  unchanged file bytes; (b) fresh registration preserves the file and open returns `fh := 1`,
  `backingId := 31`, `fetches = 0`, `cacheHits = 1`, no fetch call, bytes unchanged; (c)
  exact-size file is a hit with `fetches = 0`, `cacheHits = 1`, unchanged bytes, while the
  wrong-size file causes one fetch, replaces the file atomically with the exact fetched bytes,
  leaves no `.~tmp`, and does not increment `cacheHits`; (d) both same-key tasks succeed with
  granted fhs as a set equal `{1, 2}`, exactly one fetch, `cacheHits = 1`, `fetchFailures = 0`,
  exact file bytes, and no `.~tmp`; (e) both distinct-key fetches are recorded as entered before
  release and neither task settles before release; after release both return allowed open
  replies with their backing ids, `fetches = 2`, both files have exact bytes, and no cross-key
  blocking occurs; (f) `.error .acces` returns the open error `.acces`, increments `fetches` and
  `fetchFailures`, leaves no file or `.~tmp`, and the retry with `.ok` succeeds with a fresh fh
  (the failed open's released fh is never reused), exact bytes, `fetches = 2`, `fetchFailures =
  1`, `cacheHits = 0`; the IO exception and wrong-size result each return `.io`, increment
  `fetchFailures`, and leave no file, temp, or model cache marker so a retry fetches again.
- **Why:** download-on-miss must persist atomically across fresh services, coalesce same-key
  opens, allow distinct-key concurrency, and roll back every failure cleanly.

### CP6

- **Actor:** a caller issuing LOOKUP/GETATTR/OPEN/READ/RELEASE/READDIR requests for a
  directory's `.metadata.json` as scope A, updating the fake `MetadataSource`, and constructing a
  fresh Service over the same root.
- **Boundary:** `Service.handleRequestAsync` metadata resolution and persistence,
  `Provider.Metadata.renderJson`, public `Fuse.Mem` node attributes and virtual handle snapshot
  pinning, `Service.stats`, `Service.putBaseEntry`/`putMetadata`, and the per-user metadata cache
  path.
- **Given:** fresh root `CACHED_PROJECTION_CACHE_ROOT/CP6`; directory `["docs"]` mode `0o755`,
  uid `0`, gid `0`; scope `A = {uid := 1000, gid := 1000}`; metadata
  `metadataV1 = { version := 1, entries := [("z","last"), ("a","quote\"slash\\")] }` for
  `(A, ["docs"])`; metadata source initially returning `metadataV1`, later `metadataV2 =
  { version := 2, entries := [("b","two")] }`; fake fetcher recording calls.
- **When:** issue LOOKUP `".metadata.json"` under the nodeid of `["docs"]`, GETATTR the
  metadata node, OPEN flags `0` twice, READ handle 1 full, at offset `5` size `3`, at offset equal
  to the rendered length size `10`, past the end, and zero-length, READ handle 2 full, OPENDIR
  and READDIR/RELEASEDIR on `["docs"]`, inspect the metadata file and stats; update the source to
  `metadataV2`, issue LOOKUP/GETATTR/OPEN, READ old handle 1 and the new handle, release old
  handles; construct a fresh Service over the same root registering `putBaseEntry ["docs"]` and
  `putMetadata (A, ["docs"], metadataV2)` and repeat lookup/open/read.
- **Then:** LOOKUP returns an entry whose decoded `Attr` has `ino` equal to the stable node ID of
  `["docs",".metadata.json"]`, `size` equal to `renderedV1.size`, `mode = 0x8124`, `mtime = 1`,
  `uid = 1000`, `gid = 1000`, `nlink = 1`, repeated across requests; `renderedV1 =
  Provider.Metadata.renderJson metadataV1` has the exact UTF-8 bytes
  `{"version":1,"entries":[["a","quote\"slash\\"],["z","last"]]}` with sorted keys and escaping;
  the lookup persists the file at `cachePath? config A ["docs", ".metadata.json"]` with exact
  `renderedV1`, `metadataPersists = 1`, `metadataLoads = 1`; subsequent metadata-target requests
  each load once (total `metadataLoads = 4`) without rewriting (`metadataPersists` stays `1`) or
  incrementing `cacheHits`, with `fetches = 0`; OPEN returns fh `1` and fh `2` with
  `openFlags = 0`, `backingId = 0`; READ handle 1 full returns `renderedV1`, offset `5` size `3`
  returns `renderedV1.extract 5 8`, at or past the end and zero length return empty bytes,
  oversized reads return the bounded remainder, and handle 2 returns `renderedV1`; OPENDIR and
  READDIR include `.metadata.json` with dirent type `8` and perform no metadata load; after
  metadata changes, the new LOOKUP/GETATTR/OPEN reflects `renderedV2`, size `renderedV2.size`,
  `mtime = 2`, the file is atomically replaced with exact `renderedV2` and `metadataPersists =
  2`, new handle `3` reads `renderedV2`, old handles `1` and `2` keep reading exact `renderedV1`
  slices, releasing old handles returns `.ok .empty`, no `.~tmp` remains; the fresh Service
  preserves the `renderedV2` file, its lookup calls the source once (`metadataLoads = 1`) and
  marks the file without rewriting (`metadataPersists = 0`, `cacheHits = 1`), fetcher calls are
  zero, the subsequent OPEN returns `fh := 1`, `backingId := 0`, and reads `renderedV2`; no cache
  file is created outside scope A's directory for these requests.
- **Why:** virtual `.metadata.json` files must render deterministically, persist, hit across
  fresh services, and keep per-open snapshots pinned.

### CP7

- **Actor:** a caller issuing metadata-path requests for two scopes with a scripted fake
  `MetadataSource` and policy changes.
- **Boundary:** `Service.handleRequestAsync` metadata resolution for LOOKUP/GETATTR/OPEN/ACCESS,
  fake `MetadataSource` outcomes, `Service.putPolicy`, per-user metadata cache files, and stats
  and file absence checks.
- **Given:** fresh root `CACHED_PROJECTION_CACHE_ROOT/CP7`; directory `["docs"]` mode `0o755`,
  uid `0`, gid `0`; scopes `A = {uid := 1000, gid := 1000}`, `B = {uid := 2000, gid := 1000}`;
  fake metadata source scripted as: none for `(A, ["docs"])`; `.error .acces`, IO exception, then
  metadata for `["err"]`; distinct `metadataA`/`metadataB` per scope for `["docs"]` and none for
  B under `["empty"]`; fake fetcher recording calls.
- **When:** lookup `.metadata.json` under `["docs"]` as A twice when the source returns none;
  lookup under `["err"]` with source `.error .acces`, then IO exception, then metadata, then a
  later error after a healthy persist; lookup/open `.metadata.json` for A and B under `["docs"]`
  and lookup for A and B under `["empty"]`; register `putPolicy ["docs",".metadata.json"] (.deny
  .perm)` before any metadata request and lookup; in a separate subcase persist metadata, then
  register `putPolicy ["docs",".metadata.json"] (.deny .acces)` and issue OPEN and ACCESS read
  mask on the metadata node.
- **Then:** source none yields `.noent` on repeated lookup with `metadataLoads = 1` then `2`,
  `metadataPersists = 0`, no file, no record, no fetcher; source `.acces` yields `.acces` and
  source IO exception yields `.io`, each incrementing `metadataLoads`, leaving no file or temp;
  the next healthy lookup installs metadata, writes exact rendered bytes, `metadataPersists =
  1`, and exposes the virtual node; a later source error returns its error without changing the
  already persisted file bytes; per-scope metadata writes rendered `metadataA` and `metadataB` to
  distinct `users/1000/1000/...` and `users/2000/1000/...` files with matching wire attrs `uid =
  1000, gid = 1000` and `uid = 2000, gid = 1000`; A's file is unchanged by B's request and vice
  versa; B's source none under `["empty"]` returns `.noent` with no B file while A's existing
  metadata remains readable; a metadata policy deny registered before any request returns its
  exact errno with `metadataLoads = 0`, no load, no file, no metadata install, and no fetcher;
  after a persist and `putPolicy (.deny .acces)` clearing the metadata file and model cache, a
  subsequent OPEN returns `.acces` with `metadataLoads` unchanged and no recreated file, and a
  subsequent ACCESS read-mask request returns `.acces` with `metadataLoads` unchanged.
- **Why:** metadata sources can be absent, fail, differ by scope, or be denied by policy before
  any load work.

### CP8

- **Actor:** a caller changing policy and entry attributes between OPENs on the same Service and
  on fresh Services over the same cache root.
- **Boundary:** `Service.putPolicy`, `Service.putBaseEntry`, `Service.putShadowEntry`,
  `Service.handleRequestAsync` OPEN/READ/ACCESS, `Fuse.Mem.openPath` fresh authorization,
  `OpenPolicy` outcomes, and cache-file clearing.
- **Given:** fresh root `CACHED_PROJECTION_CACHE_ROOT/CP8`; directory `["docs"]` mode `0o755`;
  backing `["docs","file"]` size `4`, `backingId = 9`, mode `0o400`, uid `1000`, gid `1000`;
  backing `["docs","mode"]` size `4`, `backingId = 10`, mode `0o400`, uid `1000`, gid `1000`;
  scopes `A = {uid := 1000, gid := 1000}` and `B = {uid := 2000, gid := 1000}`; fake fetcher
  with a per-scope call record; fake metadata source returning `metadataV1` then `metadataV2`;
  initial Service registered with no policy overrides.
- **When:** (1) A opens `["docs","file"]`; (2) call `putPolicy` with `.deny .perm`, open as A and
  B, call `putPolicy (.deny .acces)` and open A, then `putPolicy (.allow)` and open A twice;
  (3) on `["docs","mode"]`, open as A and as B, replace the base entry with a differing entry
  having mode `0o404` and a gid that places B in the other-permission class, open as B, register a
  shadow entry with `.deny .perm` and open A, register a shadow entry with `.allow` and open A,
  then change backing id and size through a shadow entry and open A; (4) lookup/open
  `.metadata.json` under `["docs"]` as A with `metadataV1`, read it, deny the metadata path via
  `putPolicy`, open again, read the pinned handle, update the source to `metadataV2`, allow the
  path, and open/read; (5) with a backing handle open, deny its path via `putPolicy`, read,
  release, read after release, allow again, and open.
- **Then:** step 1 yields `fh := 1`, `backingId := 9`, `fetches = 1`, exact file bytes, and no B
  scope directory; in step 2 each policy change returns `.ok ()`, clears the model cache entry
  and persistent file for exact path `["docs","file"]` across scopes when replacing a differing
  policy, denies A and B with the exact errno (`.perm` then `.acces`) without fetch or file
  recreation, then `.allow` misses and refetches (`fetches = 2`, fh `2`), files have exact bytes,
  and a second A open returns fh `3` with no fetch and `cacheHits = 1`; step 3 yields A open fh
  `4` with fetch and file bytes, B denied `.acces` with no fetch or B file, the differing base
  entry clears the exact path files across scopes, B then opens allowed by other-read with one
  fetch `(B, ["docs","mode"], 4)` writing B's file while A's file stays absent, shadow `.deny
  .perm` clears and makes A return `.perm` with no fetch, shadow `.allow` clears and A opens
  with `backingId = 10` and exact bytes, a changed backing id and size appear in the next OPEN
  reply and fetcher declared-size argument, and other paths' files remain untouched; step 4
  yields metadata handle `fhM` reading exact `renderedV1`, the metadata deny clears that scope's
  file and model cache, a new OPEN returns `.perm` with `metadataLoads` unchanged and no file
  recreated, `fhM` still reads exact `renderedV1` slices and bounds, after allow the new OPEN
  returns `backingId := 0` and reads `metadataV2` while `fhM` stays pinned to v1; step 5 shows an
  existing backing handle reads `.nosys`, releases `.ok .empty`, and reads `.badf` after release
  with no policy change reviving it; B never receives A's bytes, denied B calls do not fetch or
  create files, and allowed B fetches and writes under B's own path.
- **Why:** changing policies and entries must take effect fresh on every OPEN while handles
  remain stable and scopes remain isolated.

### CP9

- **Actor:** a caller invoking `Service.invalidate`, `Service.invalidateScope`, and setup
  operations (`putBaseEntry`, `putShadowEntry`, `putPolicy`, `putMetadata`, `putRemap`) on fresh
  and populated Services over the same cache root.
- **Boundary:** `Service.invalidate`, `Service.invalidateScope`, `Service.putBaseEntry`,
  `Service.putShadowEntry`, `Service.putPolicy`, `Service.putMetadata`, `Service.putRemap`,
  `Service.handleRequestAsync` reopen behavior, and persistent cache files under the per-user
  layout.
- **Given:** fresh temporary subdirectories under `CACHED_PROJECTION_CACHE_ROOT/CP9`;
  directory `["dir"]` mode `0o755`; backing `["dir","file"]` size `4`, `backingId = 41`, mode
  `0o444`, uid `0`, gid `0`; backing `["dir","other"]` size `4`, `backingId = 42`, mode `0o444`,
  uid `0`, gid `0`; directory `["docs"]` with metadata source returning `metadataV1` then
  `metadataV2` for A and `metadataB` for B; scopes `A = {uid := 1000, gid := 1000}`, `B = {uid :=
  2000, gid := 1000}`, `C = {uid := 3000, gid := 1000}`; fake fetcher returning exact 4 bytes
  per scope and path with a call record.
- **When:** (a) prepare cached files for A, B, and C for `["dir","file"]` and
  `["dir","other"]`, call `invalidate A ["dir","file"]`, inspect files and counters, reopen A/B/C
  paths, and call `invalidate C ["dir","absent"]`; (b) prepare backing and metadata files for A
  and B, call `invalidateScope A`, inspect the A tree versus B files, reopen backing paths, and
  issue metadata lookups for A and B; (c) with A and B files cached for both paths, replace
  `["dir","file"]` with a differing base entry (`backingId = 43`, size `5`); (d) with a model
  cache marker at `["dir","file"]`, register an identical base entry; (e) register differing,
  identical-with-cache, and fresh-model shadow entries at `["dir","other"]`; (f) register a first
  policy on a fresh Service preserving a backing file, then test differing, identical-with-cache,
  and fresh-registration metadata; (g) call `putRemap { source := ["alias"], target := ["dir"] }`
  with a non-empty model cache and separately on a fresh Service with an empty model cache; (h)
  construct a fresh Service over a populated root registering identical base entries, first
  policies, identical metadata, and a remap.
- **Then:** (a) `invalidate A ["dir","file"]` returns `.ok ()` and removes only A's model cache
  entry and file; A's other path and B/C files remain byte-identical; next A open fetches once
  and rewrites exact bytes while B and C opens are cache hits with no fetch and incrementing
  `cacheHits`; `invalidate C ["dir","absent"]` returns `.ok ()` and changes nothing; (b)
  `invalidateScope A` returns `.ok ()` and removes A's entire scope tree while B files and model
  cache entries stay; B open is a hit with no fetch; A next backing open refetches and rewrites,
  and A's next metadata lookup reloads the source and rewrites the metadata file incrementing
  `metadataPersists` while B's metadata file and marker stay unchanged; (c) a differing base
  entry clears exact `["dir","file"]` files across scopes, leaves `["dir","other"]` untouched,
  clears the model cache, and A/B reopen refetch with declared size `5` and reply backingId
  `43`, while the other path remains a hit; (d) an identical base entry with a model cache marker
  present clears the persistent file and model cache so the next A open refetches; a fresh-model
  identical registration performs no deletion; (e) a differing shadow entry clears exact path
  files across scopes, changes resolution to shadow values, and identical shadow with a model
  cache marker clears, while a fresh-model differing shadow registration preserves existing
  files with no prior effective entry or cache and other path files remain untouched; (f) a
  first policy registration on a fresh model preserves the backing file and an open is a cache
  hit with `fetches = 0` and `cacheHits` incremented; differing metadata clears only A's
  metadata file and model cache while B's remains, A's next request rewrites updated bytes
  incrementing `metadataPersists`, identical metadata with a model cache marker clears A's file,
  and fresh registration of identical metadata preserves the file and yields `cacheHits`
  increment without `metadataPersists` increment; (g) positive remap with non-empty model cache
  removes every scope's tree under `users/`, bumps the generation, and a subsequent open of
  logical `["alias","file"]` resolves storage path `["dir","file"]` and refetches once writing
  under `cachePath? config scope ["dir","file"]`, while negative remap on a fresh Service with an
  empty model cache preserves all files and opens logical `["alias","file"]` as a cache hit with
  `fetches = 0`, `cacheHits` incremented, and unchanged bytes; (h) fresh identical registration
  preserves all files byte-identically with no deletion and no fetch on opens, metadata hits
  increment `cacheHits` without rewriting (`metadataPersists = 0` for the fresh service), and no
  `.~tmp` remains anywhere under the root.
- **Why:** explicit and model-driven invalidation must clear exactly the right persistent files
  without destroying files on pure fresh-service registration.

### CP10

- **Actor:** a caller racing setup and invalidation operations against a deterministic gated
  fake fetcher or metadata source, and a caller exercising a deterministic deletion failure.
- **Boundary:** `Service.handleRequestAsync` download and metadata persistence paths under the
  cache administration lock and generation, `Service.invalidate`, `Service.putMetadata`,
  `Service.putBaseEntry`, and `.io` mapping on deletion failure with state coherence.
- **Given:** fresh temporary subdirectories under `CACHED_PROJECTION_CACHE_ROOT/CP10`; backing
  `["dir","file"]` size `4`, `backingId = 51`, mode `0o444`, uid `0`, gid `0`; directory
  `["docs"]` mode `0o755`; scope `A = {uid := 1000, gid := 1000}`; a gated fake fetcher whose
  first call blocks after signaling entry and whose second call returns four `0x46` bytes;
  a gated fake metadata source whose first call blocks and would return `metadataV1` and
  whose second returns `metadataV2`; for the deletion-failure subcase a fresh cache root with a
  regular file at `<root>/users`.
- **When:** (a) spawn an allowed OPEN for `["dir","file"]`, wait for the fetcher entry signal,
  call and await `Service.invalidate A ["dir","file"]`, release the fetcher gate, await the open,
  then open again; (b) spawn a LOOKUP `.metadata.json` under `["docs"]`, wait for the metadata
  entry signal, call and await `Service.invalidate A ["docs",".metadata.json"]`, release the
  source gate so calls return `metadataV1` then `metadataV2`, await the lookup, and inspect the
  reply and file; (c) create a regular file at `<cacheRoot>/users`, call `putBaseEntry` with a
  differing effective entry for `["dir","file"]`, remove `<cacheRoot>/users`, and open
  `["dir","file"]`.
- **Then:** (a) `invalidate` completes `.ok ()` while the fetch is blocked; after release the
  stale bytes are not written or marked cached, the fetch retries, the fetcher is called twice
  (`fetches = 2`), the open succeeds with `backingId = 51`, the final file has exact four
  `0x46` bytes, `fetchFailures = 0`, no `.~tmp` remains, and the next open is a cache hit with
  `cacheHits` incremented and no third fetch; (b) `invalidate` completes `.ok ()` while the
  metadata load is blocked; `metadataV1` is discarded, the lookup retries (source calls `2`,
  `metadataLoads = 2`), the reply reflects `metadataV2` with `size = renderedV2.size` and `mtime =
  2`, the metadata file has exact `renderedV2` bytes, `metadataPersists = 1`, and no
  `metadataV1` bytes are written or left in a temp file; (c) the differing `putBaseEntry` returns
  `.error .io` when deletion fails, while the model entry update and generation bump have already
  occurred, so after removing `<root>/users` the next allowed OPEN uses the new entry (`backingId`
  new, declared size new), fetches, succeeds, and writes a fresh file under the correct scope path
  with no `.~tmp`.
- **Why:** in-flight downloads and metadata loads must not resurrect invalidated state, and
  deletion failures must report `.io` while keeping coherent model state.

### CP11

- **Actor:** a caller issuing write-intent and read-intent OPEN/OPENDIR/ACCESS/READ/LOOKUP/GETATTR
  and unknown or unsupported requests through `Service.handleRequestAsync`.
- **Boundary:** `Service.handleRequestAsync` closed/read-only gate ordering, `Fuse.Mem`
  delegation responses, `Fuse.Provider`/`Fuse.Projection` errno behavior, `Fuse.Mem` virtual
  snapshot read bounds, and `Stats` counters.
- **Given:** fresh root `CACHED_PROJECTION_CACHE_ROOT/CP11`; directory `["docs"]` mode `0o755`,
  uid `0`, gid `0`; backing `["docs","file"]` size `8`, `backingId = 61`, mode `0o444`, uid `0`,
  gid `0`; scope `A = {uid := 1000, gid := 1000}`; metadata
  `metadataV1 = { version := 1, entries := [("k","val")] }` for `["docs"]`; fake fetcher
  returning 8 bytes and recording calls; metadata source recording calls.
- **When:** (a) on a fresh Service bind the directory and backing nodes with read-only lookups,
  then for flag values `[1, 2, 3, 0x200, 0x400, 0x201, 0x402, 0x603]` issue `.open` and
  `.opendir` on the directory node, backing node, nonexistent nodeid `999`, and nodeid `1`;
  separately bind a metadata node on another fresh Service, snapshot stats and files, and issue
  the same flag set on the metadata nodeid; (b) on a fresh Service lookup the metadata node,
  then open backing and metadata with flags `0` and read metadata; (c) issue ACCESS masks
  `2, 3, 6, 7` on backing, directory, and metadata nodes, mask `4` on all three, mask `1` on
  directory and backing, and mask `4` on unknown nodeid; (d) issue LOOKUP missing, LOOKUP
  `"."`, `".."`, `"a/b"` and empty name, LOOKUP under a backing node, GETATTR unknown, OPEN
  directory flags `0`, OPENDIR backing flags `0`, READ unknown and released fhs, RELEASE
  unknown fh, READDIR unknown dir fh, RELEASEDIR unknown dir fh; (e) open metadata with flags
  `0`, READ full, interior, past-end, zero-length, and oversized slices, release and READ again,
  then open backing and READ its handle; (f) script fetcher `.error .acces`, fetcher IO
  exception, fetcher wrong-size result, metadata source `.error .acces`, metadata source IO
  exception, and policy `.deny .noent`/`.deny .perm`; (g) send direct Service requests with
  `.unknown 99`, `.init`, `.forget`, `.batchForget`, `.interrupt`, `.destroy`.
- **Then:** (a) every write-intent `.open`/`.opendir` returns `.rofs` and increments
  `readOnlyRefusals` once, including on metadata and nonexistent nodes; the fresh non-metadata
  Service has all zero work counters, no cache directory or file, no fetcher or metadata call,
  and no allocated handle (a subsequent allowed open gets `fh = 1`); the metadata-node Service
  has unchanged work counters from the snapshot and unchanged metadata file bytes; (b) flags `0`
  opens succeed for backing (fh `1`, `backingId = 61`, one fetch, file written) and metadata (fh
  `2`, `backingId = 0`, `metadataPersists = 1`, `metadataLoads = 2`), and reading metadata
  returns exact rendered bytes; (c) write-bit ACCESS masks return `.rofs` on all three nodes
  without incrementing `readOnlyRefusals` and without loading metadata; read mask `4` returns
  `.ok .empty` on backing, directory, and metadata; exec mask `1` returns `.ok .empty` on
  directory and `.acces` on backing; unknown nodeid returns `.noent`; (d) missing lookup returns
  `.noent`; invalid names return `.inval`; lookup under backing returns `.notdir`; GETATTR
  unknown returns `.noent`; OPEN directory returns `.isdir`; OPENDIR backing returns `.notdir`;
  READ unknown or released fh returns `.badf`; RELEASE unknown returns `.ok .empty`; READDIR
  unknown returns `.badf`; RELEASEDIR unknown returns `.ok .empty`; (e) virtual reads return the
  exact full bytes, exact interior slice, empty bytes at or past the end or zero length, bounded
  remainder for oversized reads, and `.badf` after release; backing READ returns `.nosys`; (f)
  fetcher `.acces` maps to `.acces`, fetcher IO exception and wrong-size result map to `.io`,
  metadata source `.acces` maps to `.acces`, metadata source IO exception maps to `.io`, policy
  `.deny .noent` and `.deny .perm` return those exact errnos; each failure increments the
  matching counter, leaves no cache file, temp, marker, or leaked handle, and a retry succeeds;
  (g) `.unknown 99`, `.init`, `.forget`, `.batchForget`, `.interrupt`, `.destroy` return
  `.inval` with no fetcher, metadata, or file work; no `.~tmp` remains and no path outside the
  temporary root is touched.
- **Why:** read-only refusal must precede all work, virtual reads must be bounded, and typed
  errors must map exactly.

### CP12

- **Actor:** a caller invoking `tests/example/run.sh` from the worktree and observing the check
  executable's output and exit status and the temporary cache root lifecycle.
- **Boundary:** `tests/example/run.sh`, the `CACHED_PROJECTION_CACHE_ROOT` environment contract,
  the `cached-projection-check` target, check output and exit status, and the static constraints
  for the example package and checks.
- **Given:** the worktree with `tests/example/run.sh`, `tests/example/CachedProjectionCheck.lean`,
  and `tests/example/cached-projection.contract.md`; `examples/cached-projection/lakefile.lean`
  with the default `CachedProjection` library and non-default `cached-projection-check` target;
  no additional module; no files outside the owned paths changed relative to
  `1ed21d2d44b39bb5579e5238a89340243de336b8`.
- **When:** run `bash tests/example/run.sh` under the flake dev shell with the script supplying
  the temporary root; run the check executable directly with `CACHED_PROJECTION_CACHE_ROOT`
  unset or empty; inspect the script, check output, exit status, and worktree status; inspect
  that the temporary root is removed on exit.
- **Then:** `run.sh` builds the example package and `cached-projection-check`, creates a
  temporary cache root via `mktemp -d` outside the worktree, exports
  `CACHED_PROJECTION_CACHE_ROOT` as that absolute path, runs the check executable, cleans up the
  root via an exit trap on every path, propagates the check's status, and re-executes itself
  through `nix develop "path:<worktree>"` when `lake` is absent; it does not silently skip a
  check and uses no network, clock, sleep, timeout, or mount; with the environment variable
  unset or empty the check executable prints a `FAIL` line naming the missing temporary cache
  root requirement and exits nonzero; the executable runs CP1 through CP12 as groups, prints one
  `ok <group> (<count> cases)` or `FAIL <group>` result per group and a final overall status,
  exits `0` only when all groups pass, and confines file access to
  `CACHED_PROJECTION_CACHE_ROOT`; the temporary root exists during the check and is removed
  after `run.sh` exits on success and failure, with no temporary files under the worktree or
  outside the root; source audit finds no additional module references in the check files, no
  network, clock, sleep, timeout, mount, `/dev/fuse`, model, `IO.asTask`, `Thread.create`,
  `pthread_create`, or foreign-thread mechanism in `tests/example/` or
  `examples/cached-projection/`, coordination only through LeanIn `Task.Join`/`Std.Mutex`/
  `Std.Condvar` and carriers through `LeanIn.Sched.Executor`/`Runtime.runCarriersWait` with
  `LeanIn.Task.Async.await`, and no `sorry`/`native_decide`/new axioms; worktree diff paths are
  confined to `examples/cached-projection/` and `tests/example/`, with root `Fuse/`, root
  `tests/`, `packages/`, docs, `flake.nix`, and root build files byte-unchanged; the check builds
  through `cached-projection-check` with LeanIn link arguments and imports only
  `CachedProjection`, public `Fuse` modules, and public `LeanIn` modules.
- **Why:** the check must run deterministically from a temporary cache root, report every group,
  propagate failures, and leave the repository's existing surfaces untouched.

**Note on CP12 at commit `f35f0e77a42a096c60d11a382911fd9c64723fe3`:** CP12 describes the check
executable and module set at commit `f35f0e77a42a096c60d11a382911fd9c64723fe3`, when the
executable ran CP1 through CP12 as groups and no additional module existed. On the final tree the
executable runs CP1 through CP15 as groups and CP16 is a separate repository audit run via
`tests/example/audit.sh`; CP13–CP16 below and `examples/cached-projection/README.md` state the
final coverage and module set.

### CP13

- **Actor:** a caller of the public `CachedProjection.Bridge` API (`Bridge.new`,
  `Bridge.handle`, `Bridge.close`) and the public `CachedProjection.Service` API, plus the
  deterministic fake-kernel harness that constructs public `Fuse.Request` values and compares
  bridge replies with direct `Service.handleRequestAsync` replies.
- **Boundary:** `CachedProjection.Bridge`, `Bridge.new`, `Bridge.handle : Fuse.Request → IO
  (Except Fuse.Errno Fuse.Reply)`, `Bridge.close`, the closure/typecheckable handler shape
  `Fuse.Request → IO (Except Fuse.Errno Fuse.Reply)` (`mountedHandlerShape`), and
  `Service.handleRequestAsync` as the direct reference path.
- **Given:** fresh temporary subdirectories `CACHED_PROJECTION_CACHE_ROOT/CP13/bridge` and
  `CACHED_PROJECTION_CACHE_ROOT/CP13/direct`; scope `A = { uid := 1000, gid := 1000 }`; directory
  `["dir"]` mode `0o755`, uid `0`, gid `0`; backing `["dir","file"]` declared size `N = 5`,
  `backingId = 7`, mode `0o444`, uid `1000`, gid `1000`; deterministic fake `Fetcher` returning
  exactly five `0x61` bytes for `(A, ["dir","file"], 5)` and recording every `(scope, path, size)`
  call; deterministic fake `MetadataSource` returning `metadataV1 = { version := 1, entries :=
  [("k","v")] }` for `(A, ["dir"])` and recording calls; two fresh `Service` instances over the two
  subdirectories with `blockingWorkers := 2`, each set up with the same directory/backing entries
  via awaited `Service.putBaseEntry`; a fresh `Bridge` over each service with `Bridge.new service
  2` (explicit workers `2`), with the handler shape helper `mountedHandlerShape bridge :=
  Bridge.handle bridge` invoked in the bridge sequence.
- **When (identical sequence on both services, bridge side via `Bridge.handle bridge` /
  `mountedHandlerShape bridge`, direct side via `Service.handleRequestAsync service` awaited on
  the check's executor):**
  1. LOOKUP `"dir"` under root nodeid `1`, record the directory nodeid; LOOKUP `"file"` under that
     directory nodeid, record the file nodeid.
  2. OPEN directory nodeid flags `0`; OPEN file nodeid flags `0` (allowed backing open, record `fh`
     and reply).
  3. GETATTR file nodeid; READ the granted backing `fh` offset `0` size `5`; RELEASE the granted
     backing `fh`.
  4. LOOKUP `".metadata.json"` under the directory nodeid, record the metadata nodeid; GETATTR
     that metadata nodeid; OPEN metadata nodeid flags `0`, record metadata `fh`; READ metadata
     `fh` offset `0` size `4096`; RELEASE metadata `fh`.
  5. OPEN file nodeid flags `1` (`O_WRONLY`); OPEN metadata nodeid flags `0x201`
     (`O_WRONLY | O_TRUNC`).
  6. LOOKUP `"."`, `".."`, `"a/b"`, and `"missing"` under the directory nodeid; ACCESS file nodeid
     read mask `4`; ACCESS file nodeid write mask `2`; STATFS; OPENDIR directory nodeid flags `0`
     (record directory handle); READDIR that handle offset `0` size `4096`; RELEASEDIR that
     handle; RELEASE unknown handle `999`; GETATTR unknown nodeid `99999`.
  7. Call `Service.putPolicy ["dir","file"] (.deny .perm)` on each service (awaited setup
     operation), then OPEN file nodeid flags `0` through the handler.
  8. Close both bridges with `Bridge.close` twice and close both services with `Service.close`
     twice.
- **Then:** the `mountedHandlerShape` definition compiles as exactly `Bridge → Fuse.Request → IO
  (Except Fuse.Errno Fuse.Reply)` and invoking it is observationally identical to `Bridge.handle`;
  no `Pump.Handler` or P3/P4 import appears. For every request in the sequence, the bridge reply
  and the direct `Service.handleRequestAsync` reply are exactly equal as `Except Fuse.Errno
  Fuse.Reply` values (same error tag or same `Reply` constructor and all fields, including node
  IDs, attrs, `fh`, `backingId`, direct entries, and statfs values). In addition:
  - LOOKUP `"dir"`/`"file"` return `.ok (.entry …)` with identical node IDs on both paths; OPEN
    directory returns `.error .isdir`.
  - Allowed OPEN of `["dir","file"]` returns `.ok (.open …)` with `backingId = 7`,
    `openFlags = 0`, first granted handle `fh = 1`; the fetcher is called exactly once with `(A,
    ["dir","file"], 5)`; the cache file at `cachePath? config A ["dir","file"]` exists with exact
    five `0x61` bytes; READ of the backing handle returns `.error .nosys`; RELEASE returns `.ok
    .empty`.
  - Metadata LOOKUP returns `.ok (.entry …)`; GETATTR returns the metadata node's attr; OPEN
    returns `.ok (.open …)` with `backingId = 0`; READ returns exactly
    `Provider.Metadata.renderJson metadataV1` bytes; the metadata cache file at `cachePath? config
    A ["dir", ".metadata.json"]` exists with exact rendered bytes; `metadataLoads = 3` (the
    metadata lookup, getattr, and open each load once; READ does not load), `metadataPersists = 1`
    (written once on the first metadata resolution, unchanged bytes not rewritten), and RELEASE
    returns `.ok .empty`.
  - Write-intent opens (file flags `1`, metadata flags `0x201`) return `.error .rofs`, increment
    `readOnlyRefusals` to `2`, perform no metadata load for the metadata write-intent open, and
    perform no fetch or cache read; the backing fetcher call count remains `1` and the metadata
    source call list remains the three entries for `(A, ["dir"])`.
  - LOOKUP `"."`, `".."`, `"a/b"` return `.error .inval`; LOOKUP `"missing"` returns `.error
    .noent`; ACCESS read mask `4` returns `.ok .empty`; ACCESS write mask `2` returns `.error
    .rofs`; STATFS returns `.ok (.statfs …)` matching direct; OPENDIR/READDIR/RELEASEDIR succeed
    and READDIR includes the `.metadata.json` dirent (type `8`) as in the direct service; RELEASE
    unknown handle `999` returns `.ok .empty`; GETATTR unknown nodeid `99999` returns `.error
    .noent`.
  - After `putPolicy ["dir","file"] (.deny .perm)`, the handler OPEN file flags `0` returns
    `.error .perm` on both paths, performs no fetcher call and no cache read, and does not recreate
    the A cache file at `cachePath? config A ["dir","file"]`; the direct and bridge replies remain
    equal.
  - After the full sequence, both services report identical final `Stats`: `fetches = 1`,
    `cacheHits = 0`, `fetchFailures = 0`, `metadataLoads = 3`, `metadataPersists = 1`,
    `readOnlyRefusals = 2`; fetcher call ledgers are exactly the single call `(A, ["dir","file"],
    5)` and metadata source call ledgers are exactly three calls for `(A, ["dir"])`; the file set
    under each group subroot contains only the expected scope-A cache files before the policy
    clearing step (backing cache file absent after the policy clearing and denied open), no
    `.~tmp` file exists anywhere under the group root, and no file is created outside the group
    root or outside scope A's directory; the bridge adds no duplicate fetch, metadata load,
    persistence, or file work relative to the direct handler; both bridge closes and both service
    closes complete without error.
- **Why:** the mounted-handler bridge must expose the same request/reply behavior and resource use
  as the direct asynchronous service entry point.

### CP14

- **Actor:** a caller of `Bridge.new`, `Bridge.handle`, `Bridge.close`, `Service.close`, and
  setup/request APIs, constructing and setting up a Service on the check's LeanIn executor and on
  a second LeanIn executor.
- **Boundary:** `Bridge.new` worker validation exact message, `Bridge.close` idempotency and
  service lifetime independence, `Bridge.handle` after close, multiple bridges over one Service,
  requests over a closed Service, and shared Service state/locks across LeanIn executors.
- **Given:** fresh temporary subdirectories under `CACHED_PROJECTION_CACHE_ROOT/CP14/<subcase>`
  for `validate`, `close`, `reuse`, `closedservice`, `closedservice2`, and `crossexec`; scope `A =
  { uid := 1000, gid := 1000 }`; directory `["dir"]` mode `0o755`, uid `0`, gid `0`; backing
  `["dir","file"]` declared size `N = 4`, `backingId = 8`, mode `0o444`, uid `0`, gid `0`;
  deterministic fake `Fetcher` returning exactly four `0x62` bytes and recording calls;
  deterministic fake `MetadataSource` returning `metadataV1 = { version := 1, entries :=
  [("k","v")] }` for `(A, ["dir"])` and recording calls; each subcase constructs its own fresh
  Service with `blockingWorkers := 2` and registers directory/backing entries via awaited setup
  operations.
- **When:**
  - **(a) Zero-worker validation (`validate`):** call `Bridge.new service 0`, catch the thrown
    `IO.Error`, read `Service.stats`, fake call counts, and file set under the subroot; then call
    `Bridge.new service 2`, handle LOOKUP `"dir"`, close the bridge twice, and close the service
    twice.
  - **(b) Idempotent close and post-close gate (`close`):** create a bridge with workers `2`;
    handle an allowed backing OPEN flags `0` (record reply, stats snapshot, call counts, file set);
    call `Bridge.close bridge` twice; then handle an allowed backing OPEN flags `0`, a metadata
    LOOKUP `".metadata.json"`, and a write-intent OPEN flags `1` through `bridge.handle`; inspect
    stats, call counts, and file set; call `Service.close` twice.
  - **(c) Service independence, two live bridges, direct service use (`reuse`):** create `bridge1`
    and `bridge2` over one Service with workers `2`; handle OPEN file flags `0` via `bridge1`
    (`fh = 1`), OPEN file flags `0` via `bridge2` (`fh = 2`), LOOKUP `"missing"` via `bridge2`;
    close `bridge1` twice; handle OPEN file flags `0` via `bridge1` and via `bridge2`; close
    `bridge2` twice; call `Service.handleRequestAsync` for OPEN file flags `0` directly (awaited
    on the check executor); call `Service.close` twice.
  - **(d) Closed Service through a bridge (`closedservice`, `closedservice2`):** in
    `closedservice`, create the Service and setup, call `Service.close` twice, then create a
    bridge with workers `2` and handle an allowed backing OPEN flags `0` and a LOOKUP `"dir"`;
    call `Bridge.close` twice. In `closedservice2`, create the bridge first, close the Service
    twice, then handle an allowed backing OPEN flags `0`, then close the bridge twice.
  - **(e) Cross-executor Service construction/setup and handling (`crossexec`):** create a second
    LeanIn executor `e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2` and run Service
    construction and setup (directory/backing `putBaseEntry`, each awaited) on `e2`'s carriers
    through `LeanIn.Runtime.runCarriersWait e2 2`, returning the Service after `e2`'s carriers are
    stopped and joined. Create a bridge with workers `2` (its own carriers); handle LOOKUP
    `"dir"`, LOOKUP `"file"`, OPEN file flags `0`, LOOKUP `".metadata.json"` under the directory
    node, GETATTR the metadata node, OPEN metadata flags `0`, READ the metadata handle offset `0`
    size `4096`, RELEASE the metadata handle, and RELEASE the backing handle; close the bridge
    twice; issue direct Service OPEN file flags `0` awaited on the check executor; close the
    Service twice.
- **Then:**
  - **(a)** The thrown error matches `IO.Error.userError "CachedProjection: invalid configuration:
    bridge workers must be positive (got 0)"` exactly (pattern match `.userError m => m ==
    "CachedProjection: invalid configuration: bridge workers must be positive (got 0)"`);
    `Service.stats` is all zero; fetcher/metadata call counts are `0`; the file set under the
    subroot is empty; the Service remains usable (`Bridge.new service 2` succeeds and LOOKUP
    returns `.ok (.entry …)`); both bridge closes and both service closes complete without
    exception or hang.
  - **(b)** First allowed OPEN returns `.ok (.open …)` with `backingId = 8` and `fh = 1`,
    `fetches = 1`, the cache file at `cachePath? config A ["dir","file"]` has exact four `0x62`
    bytes, and no `.~tmp` exists; both `Bridge.close` calls succeed (second is a no-op) without
    exception or hang; all three post-close `Bridge.handle` calls return `.error .io` (including
    the write-intent open, refused before Service handling); `Service.stats` equals the pre-close
    snapshot exactly; fetcher call count remains `1` and metadata source call count remains `0`;
    the file set under the subroot equals the pre-close file set; `Service.close` is idempotent.
  - **(c)** First two opens succeed with `backingId = 8`, `fh` values `1` and `2`,
    `fetches = 1`, `cacheHits = 1`; missing lookup returns `.error .noent`; after closing
    `bridge1`, a handle via `bridge1` returns `.error .io` while `bridge2` OPEN succeeds with `fh
    = 3` and `cacheHits = 2`; after closing both bridges, the direct Service OPEN succeeds with
    `fh = 4` and `cacheHits = 3`; final `Stats` has `fetches = 1`, `cacheHits = 3`,
    `fetchFailures = 0`, `metadataLoads = 0`, `metadataPersists = 0`, `readOnlyRefusals = 0`;
    closing a bridge never closes the Service; all closes complete without exception or hang;
    the backing cache file has exact four `0x62` bytes and no `.~tmp` exists.
  - **(d)** `Bridge.new` over an already-closed Service succeeds; every handled request returns
    `.error .io`; `Service.stats` remains all zero with no counter increment; fetcher and metadata
    source call counts are `0`; no cache file or `.~tmp` is created under either subroot;
    `Bridge.close` succeeds twice in both orders.
  - **(e)** The cross-executor-constructed/setup Service handles bridge requests with the same
    replies and stats as a Service constructed on the check executor: allowed backing OPEN returns
    `.ok (.open …)` with `backingId = 8` and `fh = 1`, `fetches = 1`, file bytes exact four
    `0x62`; metadata LOOKUP returns `.ok (.entry …)`, GETATTR returns the metadata attr, OPEN
    returns `.ok (.open …)` with `backingId = 0` and `fh = 2`, READ returns exactly
    `Provider.Metadata.renderJson metadataV1` bytes, the metadata cache file at `cachePath? config
    A ["dir", ".metadata.json"]` contains exact rendered bytes, `metadataLoads = 3`,
    `metadataPersists = 1`, and both releases return `.ok .empty` without reusing handles (so
    `nextFh` stays at `3`); fetcher/metadata source ledgers are exactly the single fetch call `(A,
    ["dir","file"], 4)` and three metadata-source calls for `(A, ["dir"])`; the direct subsequent
    OPEN returns `.ok (.open …)` with `backingId = 8`, `fh = 3`, and increments `cacheHits` by `1`
    without a second fetch (`fetches = 1`); all state counters and files are consistent across the
    two LeanIn executors; no `.~tmp` and no file outside the subroot's scope A path; no exception
    or hang.
- **Why:** bridge validation, close, and Service lifetime boundaries must be predictable and
  independent across live bridges and LeanIn executors.

### CP15

- **Actor:** a caller invoking multiple sequential `Bridge.handle` requests across several Bridge
  instances created and closed over one Service, observing replies, clean close returns, stats,
  files, and final Service close.
- **Boundary:** `Bridge.new`/`Bridge.handle`/`Bridge.close` repeated lifecycle, carrier
  start/stop/join behavior over multiple cycles (worker counts `2`, `1`, `3`, `2`),
  `Service.stats` and files, and deterministic completion without clock, sleep, or timeout.
- **Given:** fresh temporary subdirectory `CACHED_PROJECTION_CACHE_ROOT/CP15`; scope `A = { uid
  := 1000, gid := 1000 }`; directory `["dir"]` mode `0o755`, uid `0`, gid `0`; backing
  `["dir","file"]` declared size `N = 4`, `backingId = 8`, mode `0o444`, uid `0`, gid `0`;
  deterministic fake `Fetcher` returning exactly four `0x63` bytes and recording calls;
  deterministic fake `MetadataSource` returning `.ok none` and recording calls; one fresh Service
  over the subdirectory with `blockingWorkers := 2` and directory/backing entries registered via
  awaited setup operations; planned worker counts `[2, 1, 3, 2]`.
- **When:** for each cycle with workers `w` from `[2, 1, 3, 2]`: create `bridge ← Bridge.new
  service w` over the same Service; handle LOOKUP `"dir"`, LOOKUP `"file"` under the directory
  nodeid, OPEN file flags `0` (record reply and granted `fh`), READ the granted `fh` offset `0`
  size `4`, RELEASE the granted `fh`, STATFS, and LOOKUP `"missing"` sequentially through
  `bridge.handle`; call `Bridge.close bridge` twice; then call `bridge.handle` for OPEN file
  flags `0` and LOOKUP `"dir"`; record replies, stats, and file snapshot. After all cycles, read
  `Service.stats`, fetcher call ledger, file set under the subdirectory, and check no `.~tmp`;
  call `Service.close` twice and call `Service.handleRequestAsync` for OPEN file flags `0`; call
  `Bridge.new service 2`/handle after Service close and close that bridge twice.
- **Then:** every cycle's `Bridge.new` with worker counts `2`, `1`, `3`, `2` succeeds; all
  sequential `Bridge.handle` calls return without hang or exception; every allowed OPEN returns
  `.ok (.open …)` with `backingId = 8` and a new strictly increasing `fh` value (`1`, `2`, `3`,
  `4` across the four cycles); READ returns `.error .nosys`; RELEASE returns `.ok .empty`; STATFS
  returns `.ok (.statfs …)`; LOOKUP `"missing"` returns `.error .noent`; each cycle's
  `Bridge.close` succeeds twice (second no-op) without exception or hang; every post-close
  `bridge.handle` returns `.error .io`. Across the four cycles `fetches = 1`, `cacheHits = 3`,
  `fetchFailures = 0`, `metadataLoads = 0`, `metadataPersists = 0`, `readOnlyRefusals = 0`; the
  fetcher call ledger has exactly one entry `(A, ["dir","file"], 4)`; the cache file at
  `cachePath? config A ["dir","file"]` has exact four `0x63` bytes; the file set under the
  subdirectory contains only that scope-A file (no `.~tmp`, no file for another scope, no file
  outside the subdirectory); every post-close request and stats snapshot shows no counter or file
  change. After the cycles, `Service.close` succeeds twice; a direct request after Service close
  and a request through a new bridge over the closed Service both return `.error .io` without
  adding fetcher/metadata calls or files; the final bridge closes twice without exception or hang;
  the group returns normally and the executable exits `0` only if all assertions pass; no clock,
  sleep, timeout, watchdog, or foreign-thread mechanism is used, so normal completion of all
  cycles and `Bridge.close` calls is the deterministic carrier stop/join and no-leak evidence.
- **Why:** repeated bridge lifecycles must start and cleanly stop their carriers without leaking
  state, work, or handles across cycles.

### CP16

- **Actor:** a caller invoking `tests/example/audit.sh` from the worktree inside the flake dev
  shell.
- **Boundary:** worktree Git state relative to base
  `1ed21d2d44b39bb5579e5238a89340243de336b8` and S1 commit
  `f35f0e77a42a096c60d11a382911fd9c64723fe3`; owned prefixes `examples/cached-projection/` and
  `tests/example/`; example `lakefile.lean`/`lake-manifest.json`; owned Lean source tokens and
  imports; S1 contract/production byte preservation; `tests/example/run.sh` integration
  properties; `tests/example/audit.sh` behavior.
- **Given:** the worktree with S1 committed at
  `f35f0e77a42a096c60d11a382911fd9c64723fe3`, base
  `1ed21d2d44b39bb5579e5238a89340243de336b8`, and S2 changes present under owned paths (new
  `Bridge.lean`, modified root `CachedProjection.lean` import, appended CP13–CP15 contract/check
  content, new `audit.sh`, byte-identical `run.sh`); no fixture files.
- **When:** run `bash tests/example/audit.sh` (no files written inside the worktree; temporary
  comparison files under `mktemp -d` with EXIT trap cleanup). The script performs and reports
  each check with a distinct label:
  - **A1 owned paths and unchanged surfaces:** `git diff --name-only
    1ed21d2d44b39bb5579e5238a89340243de336b8 -- . ':(exclude)examples/cached-projection'
    ':(exclude)tests/example'` and the `--cached` form are empty; `git ls-files --others
    --exclude-standard -- . ':(exclude)examples/cached-projection' ':(exclude)tests/example'` is
    empty; `git diff --exit-code 1ed21d2d44b39bb5579e5238a89340243de336b8 -- Fuse packages
    README.md ROADMAP.md AGENTS.md flake.nix lakefile.lean lean-toolchain lake-manifest.json tests
    ':(exclude)tests/example'` exits `0`; every changed/added path shown by `git diff --name-only
    1ed21d2` and non-ignored untracked files matches `^(examples/cached-projection/|tests/example/)`.
  - **A2 package requirements:** `examples/cached-projection/lakefile.lean` has exactly two
    `^require ` lines matching `require leanin from git "https://github.com/scidonia/leanin" @
    "v0.31.0"` and `require fuse from "../.."` (no other `require`); `lake-manifest.json` has
    exactly packages `fuse` (type `path`, dir `../..`), `leanin` (type `git`, url
    `https://github.com/scidonia/leanin`, rev `3eac1a15a77ece901ddb66cbfc07e9f195114cba`, inputRev
    `v0.31.0`), and inherited `«leanin-core»` (dir `.lake/packages/leanin/leanin-core`); no other
    package url/rev/path and no `leanin-fuse`/`LeanInFuseDevice`/`LeanInFuse` reference.
  - **A3 imports:** every `^import ` line in `examples/cached-projection/**/*.lean` (excluding
    `.lake` and `examples/cached-projection/lakefile.lean`) and `tests/example/*.lean` is one of
    the allowed public modules (`Std`, `LeanIn`, `LeanIn.*`, `CachedProjection`,
    `CachedProjection.*`, `Fuse`, `Fuse.*`); `examples/cached-projection/lakefile.lean` is the
    S1-pinned Lake build file whose bytes are enforced by A5 and whose package requirements are
    enforced by A2; no `LeanInFuse`/`LeanInFuseDevice`/P3/P4 module import;
    `CachedProjection/Bridge.lean` has exactly the four imports `CachedProjection.Service`,
    `LeanIn.Runtime.Basic`, `LeanIn.Sched.Executor`, `LeanIn.Task.Error`; `CachedProjection.lean`
    imports `CachedProjection.Bridge` in addition to the S1 submodules.
  - **A4 forbidden mechanisms in owned Lean sources:** over `examples/cached-projection/**/*.lean`
    (excluding `.lake`) and `tests/example/*.lean`, a case-sensitive grep for
    `IO\.asTask|Thread\.create|pthread_create|\bsorry\b|\bnative_decide\b|\baxiom\b|\bmonoMsNow\b|\bmonotonic\b|\bIO\.sleep\b|\bSystem\.time\b|\bIO\.monoNanosNow\b|/dev/fuse|\bmount\b|\bnetwork\b|\bSocket\b|\bIO\.Process\.(spawn|run|output|check|wait)\b|\bLeanIn\.Net\b|\bIO\.Ref\b`
    returns no matches (`IO.Process.exit` in the check `main` is allowed for exit status);
    `tests/example/run.sh` contains no `sleep`, `timeout`, `flock`, `curl`, `wget`, `nc`, or
    `/dev/fuse` command usage; `audit.sh` itself uses only read-only Git and
    coreutils/grep/cmp/find/mktemp/rm/sha256sum, no network/sleep/timeout/flock, and does not
    modify the worktree.
  - **A5 S1 bytes preserved:** `git show
    f35f0e77a42a096c60d11a382911fd9c64723fe3:tests/example/run.sh` is byte-identical to
    `tests/example/run.sh`; the S1 production files other than root `CachedProjection.lean` match
    their S1 SHA-256 hashes (`Types.lean`
    `b1fdddfcdb3c5aafb2b5b30772179dacd6a1230c70c55210b7a471c0cb2ca1a0`, `Locks.lean`
    `056ee9ce123f23ae64a085b57fdd004614a2c8ff841955e4843badc7a70a2137`, `Files.lean`
    `0b1b436544c06732a1ed2af2f1cfb1ae369dfa191495cc60af851a0f57fb76d3`, `Service.lean`
    `616781b885065d1c8b73fb642a0c1953278cca9141f8d2f1de589a7512f5ae49`, `lakefile.lean`
    `0f3839e6ef5a0539e8922cd7361f83bcf9b91c1ef8aef20a80697c06f9247a28`, `lake-manifest.json`
    `296df3ce81311a739285d9301eebeaaee13f633a522e63b15aacb39f388ca061`, `lean-toolchain`
    `ca5f1f601d34c49079e38d7e7041eb0f2a9c227fbc1df0f404820069a052330c`);
    `CachedProjection.lean` differs from the S1 commit with numstat `6 0`, no removed lines, and
    exactly the six added lines in order (current line 5, blank line 19, and the four-line
    `Bridge` module-doc paragraph on lines 20–23):
    ```text
    +import CachedProjection.Bridge
    +
    +`CachedProjection.Bridge` wraps a `Service` in a LeanIn task executor with started carriers and
    +exposes `Bridge.handle : Fuse.Request → IO (Except Fuse.Errno Fuse.Reply)`, the shape a mounted
    +pump handler wraps, submitting each request through `Runtime.Handle.submit` with a fresh
    +per-submission stop task and `Bridge.close` stopping and joining the carriers idempotently.
    ```
    its full-file SHA-256 is
    `3e9a23d57ca70036e351d0a5bb7d42ceb2030b6b1d362efbc3d416540b589c82`;
    `CachedProjection/Bridge.lean` exists; `tests/example/cached-projection.contract.md` has the S1
    file bytes as an exact prefix (`head -c` of the S1 size compared with `git show
    f35f0e77...`); `tests/example/CachedProjectionCheck.lean` differs from the S1 commit only in
    the module doc comment group-range wording, appended CP13–CP15 definitions, and the
    `groupBuilders` registration extended with `("CP13", cp13Group)`, `("CP14", cp14Group)`,
    `("CP15", cp15Group)`, verified by `git diff --unified=0
    f35f0e77a42a096c60d11a382911fd9c64723fe3 -- tests/example/CachedProjectionCheck.lean` where
    every deleted line (excluding `---`) is one of the S1 header comment line containing `Groups
    CP1 through CP12` or the S1 `groupBuilders` line containing `("CP12", cp12Group)`, and all
    CP1–CP12 definitions/case labels remain present and unchanged.
  - **A6 runner integration:** `tests/example/run.sh` contains the package build (`lake build`
    in `examples/cached-projection`), check-target build (`lake build cached-projection-check`),
    `mktemp -d`, an EXIT cleanup trap, `CACHED_PROJECTION_CACHE_ROOT` export, check executable
    invocation (`lake exe cached-projection-check`), nonzero failure propagation, and no `flock`;
    no silent skip path; its S1 hash equals
    `1bfe2f0702ab4f07e329c79aedf6c9fa2d15c27bda077a01bad61cdb68950104`.
  - **A7 audit script behavior:** `audit.sh` prints one `ok CP16/<label>` per check and a final
    `ok CP16 (<count> checks)` or `FAIL CP16/<label>: <detail>` line, exits `0` only when every
    check passes, creates and removes its temporary directory under `mktemp -d` with an EXIT trap,
    and leaves the worktree unchanged.
- **Then:** `tests/example/audit.sh` exits `0`, printing `ok CP16/A1` through `ok CP16/A7` and a
  final `ok CP16 (7 checks)`; any violation prints a `FAIL CP16/<label>: <detail>` line and exits
  nonzero; all A1–A7 expectations hold on the S2 worktree bytes with the S1 CP1–CP12 bytes
  preserved; the audit is a deterministic read-only check, uses no network, clock, sleep,
  timeout, or flock, and never modifies repository files.
- **Why:** owned-path confinement, unchanged library/package/docs surfaces, self-contained
  package requirements, forbidden-mechanism absence, S1 byte preservation, and runner integration
  must be mechanically verifiable on the final tree.
