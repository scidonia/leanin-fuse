# Writable-projection composition behavior contract

Behavior of the `examples/writable-projection` package and the deterministic check under
`tests/writable-example/`, expressed through the public `WritableProjection` API, the public
`Fuse` primitives (`Provider`, `Mem`, `Op`, `Errno`), and the per-user cache layout under the
temporary cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT`.

Each scenario names its actor, the public boundary it crosses, the observable state and actions,
the outcome that must hold, and the requirement intent. Check groups use the same WP identifiers.

---

### WP1

- **Actor:** a caller of the public `WritableProjection` configuration, layout, and `Service`
  API, and a builder of the example package and check target.
- **Boundary:** `Config`, `Config.valid`, `Config.usersDir`, `scopeDir`,
  `percentEncodeComponent`, `encodeStoragePath?`, `cachePath?`, `metadataStoragePath`,
  `ServiceError.message`/`toIOError`, `Service.new`, `Service.close`, `Service.stats`, and the
  package targets `WritableProjection` and `writable-projection-check`.
- **Given:** a temporary cache root `root` (`WRITABLE_PROJECTION_CACHE_ROOT/WP1`); valid config
  `{ cacheRoot := root, blockingWorkers := 2 }`; invalid configs
  `{ cacheRoot := root, blockingWorkers := 0 }` and `{ cacheRoot := "", blockingWorkers := 2 }`;
  scopes `A = { uid := 1000, gid := 1000 }`, `B = { uid := 2000, gid := 1000 }`; normal paths
  `["a","b"]` and `["a"]`; root path `[]`; non-normal paths `[".",]`, `[".."]`,
  `["a","","b"]`; path `["a/b","x%y","a..b","é"]`; metadata dir `["a"]`; fake remote storage and
  metadata source; `tests/writable-example/run.sh`.
- **When:** evaluate `Config.valid`; compute `usersDir`, `scopeDir`, `cachePath?`,
  `encodeStoragePath?`, `metadataStoragePath`, and `percentEncodeComponent`; call `Service.new`
  with each invalid config; call `Service.new` with the valid config, read `Service.stats`, close
  it twice, and send a request to the closed service; build the package and check target through
  `tests/writable-example/run.sh`.
- **Then:** `Config.valid` is true for the valid config and false with `blockingWorkers = 0` or
  `cacheRoot = ""`; `usersDir` is `root / "users"`; `scopeDir A` is
  `root / "users" / "1000" / "1000"` and `scopeDir B` is
  `root / "users" / "2000" / "1000"`; `cachePath? valid A ["a","b"] = some (root / "users" /
  "1000" / "1000" / "a" / "b")`; `encodeStoragePath? ["a","b"] = some ["a","b"]`;
  `encodeStoragePath? ["a/b","x%y","a..b","é"] = some ["a%2Fb","x%25y","a..b","%C3%A9"]`;
  `metadataStoragePath ["a"] = ["a", ".metadata.json"]`; `cachePath? valid A ["a",
  ".metadata.json"]` has final component `.metadata.json` and parent
  `root/users/1000/1000/a`; `encodeStoragePath? [] = none` and `cachePath? valid A [] = none`;
  for `["."]`, `[".."]`, and `["a","","b"]`, `encodeStoragePath?` returns `none`;
  `percentEncodeComponent "a/b" = "a%2Fb"`, `"x%y" = "x%25y"`, `"a..b" = "a..b"`,
  `".metadata.json" = ".metadata.json"`, and `"é" = "%C3%A9"` with uppercase hex; the encoded
  component list is pairwise distinct and contains no `/`; `Service.new` with
  `blockingWorkers = 0` throws an `IO.Error` whose text contains
  `WritableProjection: invalid configuration: blockingWorkers must be positive (got 0)`;
  `Service.new` with empty `cacheRoot` throws an `IO.Error` whose text contains
  `WritableProjection: invalid configuration: cacheRoot must not be empty`; neither invalid call
  creates `root/users` or any cache file and neither calls the fake remote or metadata source;
  `Service.new` with the valid config succeeds; `Service.stats` is exactly the all-zero `Stats`;
  `Service.close` succeeds twice without error; a request to the closed service returns
  `.error .io`, leaves stats all zero, makes no fake remote or metadata call, and creates no
  `users` tree.
- **Why:** the example's configuration, layout, error text, and lifecycle entry points are the
  public surface every other composition behavior depends on.

### WP2

- **Actor:** a fake kernel issuing opens through `Service.handleRequestAsync` with scopes A and
  B, and constructing fresh Services over the same cache root.
- **Boundary:** `Service.handleRequestAsync` backing open miss path,
  `Runtime.spawnBlockingE` cache persistence, `cachePath?`/`scopeDir` cache layout,
  `RemoteStorage.fetch` ledger, `Stats`, `Service.new`, and `Service.putBaseEntry`.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP2/flow` with directory
  `["dir"]` and backing `["dir","file"]` declared size `5`, `backingId = 7`, mode `0x124`, uid/gid
  `0`, and distinct 5-byte remote records for scopes A and B; separate fresh Services over
  `mismatch`, `fetchfail`, and `repair` subdirectories with a fake remote seeded for a 3-byte
  record against declared size `5`, an empty remote, and a pre-existing 2-byte cache file with a
  correct 5-byte remote record respectively.
- **When:** open `["dir","file"]` flags `0` as A twice in the same Service, then as B; construct
  a fresh Service over the same flow root and open as A; in the separate roots open as A to
  observe declared-size mismatch, missing remote record, and wrong-size cache repair.
- **Then:** A's first open returns `.ok (.open { fh := 1, openFlags := 0, backingId := 7 })`,
  records exactly one fetch call `(A, ["dir","file"], 5)`, writes exactly A's 5 bytes to
  `cachePath? config A ["dir","file"]`, leaves B's cache path absent, leaves the file set under
  the flow root equal to `[A cache file]`, and reports
  `{ fetches := 1, cacheHits := 0, fetchFailures := 0 }`; A's second open returns fh `2` with
  no additional fetch and `{ fetches := 1, cacheHits := 1, fetchFailures := 0 }`; B's open
  returns fh `3`, records a second fetch call `(B, ["dir","file"], 5)`, writes B's distinct bytes
  to B's cache path, leaves A's bytes unchanged, leaves both scope cache files present, and
  reports `{ fetches := 2, cacheHits := 1, fetchFailures := 0 }`; the fresh Service over the
  flow root returns fh `1`/`backingId = 7` with zero fetch calls and
  `{ fetches := 0, cacheHits := 1, fetchFailures := 0 }`; the declared-size mismatch returns
  `.error .io` with `{ fetches := 1, cacheHits := 0, fetchFailures := 1 }`, one fetch call, no
  cache file, and no temp file; the missing remote record returns `.error .noent` with
  `{ fetches := 1, cacheHits := 0, fetchFailures := 1 }`, no cache file, and no remote put,
  delete, or move call; the pre-existing wrong-size cache file returns fh `1`/`backingId = 7`
  after one fetch, replaces the file with exactly the 5 fetched bytes, reports
  `{ fetches := 1, cacheHits := 0, fetchFailures := 0 }`, and leaves no temp file.
- **Why:** download-on-miss must be scoped per user, persist atomically for reuse across fresh
  services, repair mismatched cache content, and leave no cache or remote mutation on failure.

### WP3

- **Actor:** a fake kernel driving write-intent opens and content mutations through
  `Service.handleRequestAsync`.
- **Boundary:** write-intent promotion on a backing path, delegated `Fuse.Mem` writable virtual
  semantics, `Service.handleRequestAsync` open/write/read/setattr replies, `RemoteStorage.put`
  ledger and record, persistent cache file bytes, `Stats.writeThroughs`/`writeThroughFailures`,
  and pinned read-handle snapshots.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP3` with directory `["data"]`
  and backing `["data","blob"]` carrying original bytes `[10,20,30,40,50]`, declared size `5`,
  `backingId = 42`, mode `0x1b6`, uid/gid `1000`, and a fake remote seeded with those bytes.
- **When:** open with write-intent flags `0x1`; open flags `0` and read; WRITE at offset `1`
  `{99,100}` through handle 1; WRITE at offset `7` `{55,66}`; open append flags `0x401`; WRITE
  at offset `0` `{77,88}` through the append handle; WRITE empty bytes; open truncate flags
  `0x201`; WRITE `{1,2,3}` through the truncate handle; SETATTR truncate to size `1`; read
  through handle 4; open flags `0` and read through the new handle; inspect remote and cache
  bytes, put calls, stats, and temp absence.
- **Then:** write-intent open returns fh `1` with `backingId = 0`, performs exactly one fetch
  and zero puts, persists the original bytes, and reports
  `{ fetches := 1, writeThroughs := 0, writeThroughFailures := 0 }`; the read open returns fh
  `2` with `backingId = 0` and reads the pinned original bytes; the first WRITE replies size
  `2`, sends exactly one put `(A, ["data","blob"], [10,99,100,40,50])`, leaves remote and cache
  bytes equal to that value, increments `writeThroughs` to `1`, keeps read handle 2 pinned to
  the original bytes, and makes writable handle 1 read the live bytes; the gap WRITE replies
  size `2`, puts exact bytes `[10,99,100,40,50,0,0,55,66]`, leaves remote and cache equal to
  those bytes, and sets `writeThroughs = 2`; the append open returns fh `3` with `backingId =
  0`, performs no put, and leaves `writeThroughs = 2`; the append WRITE replies size `2`,
  appends at end of file, puts exact bytes `[10,99,100,40,50,0,0,55,66,77,88]` to remote and
  cache, and sets `writeThroughs = 3`; the empty WRITE replies size `0` with no put and
  `writeThroughs = 3`; the O_TRUNC open returns fh `4` with `backingId = 0`, puts empty bytes
  to remote and cache, sets `writeThroughs = 4`, keeps read handle 2 pinned to the original
  bytes, and makes handle 4 read empty bytes; the WRITE after truncate replies size `3`, puts
  `[1,2,3]` to remote and cache, and sets `writeThroughs = 5`; SETATTR truncate replies an attr
  with `size = 1`, puts `[1]` to remote and cache, sets `writeThroughs = 6`, makes handle 4
  read `[1]`, grants fh `5`/`backingId = 0` on a new read open whose snapshot reads `[1]`, and
  leaves the final put call count `6` with no temp file remaining.
- **Why:** writes to a backing entry must promote it to a writable virtual entry, update remote
  and cache through every mutation including gaps, appends, and truncation, and keep read
  snapshots pinned.

### WP4

- **Actor:** a fake kernel driving namespace and lifecycle requests through
  `Service.handleRequestAsync`.
- **Boundary:** `Fuse.Mem` delegation replies, write-through reconciliation for
  create/mkdir/unlink/rmdir/rename/rename2, cache-tree removal/move observable in the cache
  tree, `RemoteStorage.put`/`delete`/`move` ledgers and records,
  `Stats.writeThroughs`/`writeThroughFailures`, and refused-mutation isolation.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP4` with a root directory
  entry (`[""]`, mode `0x1ed`, uid/gid `1000`); scope A; directory `["dir"]` created and
  populated through requests, plus target files for rename cases.
- **When:** CREATE `"file.txt"` flags `0x1` mode `0x1b6` and WRITE `"hello"`; FLUSH; FSYNC
  flags `0`, `1`, and `2`; MKDIR `"dir"`; CREATE `"dir/nested.txt"` and WRITE `"abc"`; RMDIR
  nonempty `"dir"`; UNLINK `"dir/nested.txt"`; RMDIR empty `"dir"`; RENAME `"file.txt"` to
  `"renamed.txt"`; CREATE `"other.txt"`; RENAME2 noreplace `"renamed.txt"` over `"other.txt"`;
  RENAME2 overwrite `"renamed.txt"` over `"other.txt"`; MKDIR `"mvd"`, CREATE `"mvd/a.txt"`,
  WRITE `"xyz"`, rename `"mvd"` to `"newdir"`, and LOOKUP `"newdir"`; refused UNLINK missing,
  RMDIR on a file, and CREATE existing; inspect remote and cache state and counters.
- **Then:** CREATE returns a nonzero node and writable fh `1` with `backingId = 0`, puts empty
  bytes, writes an empty cache file, and sets `writeThroughs = 1`; WRITE `"hello"` replies size
  `5`, updates remote and cache bytes, yields put count `2`, and sets `writeThroughs = 2`; FLUSH
  returns `.ok .empty`, FSYNC flags `0` and `1` return `.ok .empty`, and FSYNC flag `2` returns
  `.inval`, all without changing put count or `writeThroughs`; MKDIR returns a directory entry
  (mode bit `0x4000` set) and performs no put or counter change; nested CREATE returns a
  nonzero node and fh `2`, puts empty bytes to `(A, ["dir","nested.txt"])`, writes an empty
  cache file, makes put count `3`, and sets `writeThroughs = 3`; nested WRITE replies size `3`,
  updates remote and cache to `"abc"`, makes put count `4`, and sets `writeThroughs = 4`;
  nonempty RMDIR returns `.notempty` with no delete and `writeThroughs = 4`; UNLINK nested
  returns `.ok .empty`, deletes remote key `(A, ["dir","nested.txt"])`, removes the cache file,
  records exactly that one delete call, and sets `writeThroughs = 5`; empty RMDIR returns
  `.ok .empty`, removes the directory cache tree, records no extra delete (still one call), and
  leaves `writeThroughs = 5`; RENAME `"file.txt"` to `"renamed.txt"` returns `.ok .empty`,
  removes the old remote record and cache file, moves bytes `"hello"` to the new remote record
  and cache file, records one move call `(A, ["file.txt"], ["renamed.txt"])`, and sets
  `writeThroughs = 6`; CREATE `"other.txt"` puts empty bytes (put count `5`) and sets
  `writeThroughs = 7`; RENAME2 noreplace over the existing target returns `.exist`, records no
  additional move (still one call), leaves the target remote bytes empty, and leaves
  `writeThroughs = 7`; RENAME2 overwrite returns `.ok .empty`, removes the old remote record
  and cache file, moves bytes `"hello"` to `"other.txt"` remote and cache, records a second
  move call `(A, ["renamed.txt"], ["other.txt"])`, and sets `writeThroughs = 8`; the directory
  setup reaches `writeThroughs = 10` and the directory RENAME returns `.ok .empty`, removes the
  old child remote record and old directory cache tree, moves child bytes `"xyz"` to
  `(A, ["newdir","a.txt"])` remote and cache, records the third move call
  `(A, ["mvd","a.txt"], ["newdir","a.txt"])`, makes LOOKUP `"newdir"` succeed with an entry,
  and sets `writeThroughs = 11`; refused UNLINK missing returns `.noent`, RMDIR on a file
  returns `.notdir`, CREATE existing returns `.exist`, and the refused mutations leave put count
  `7`, delete count `1`, move count `3`, `writeThroughs = 11`, and `writeThroughFailures = 0`.
- **Why:** namespace and lifecycle operations must delegate correctly, reconcile remote and
  cache state on success, and leave remote, cache, and counters untouched when refused.

### WP5

- **Actor:** a fake kernel resolving metadata-target and directory-listing requests with a
  scripted fake metadata source, and a caller invoking `putPolicy` and `putMetadata`.
- **Boundary:** metadata-target resolution for `.metadata.json`, `MetadataSource.load`,
  `Provider.Metadata.renderJson`, metadata cache path and file bytes, `Fuse.Mem` virtual
  snapshot handles, `READDIR` dirents, `Stats.metadataLoads`/`metadataPersists`/
  `metadataRefusals`/`permissionRefusals`, and `Service.putMetadata`/`putPolicy`.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP5` with directory `["meta"]`
  (mode `0x1ed`, uid/gid `1000`, policy `.mode`); `metadata1 = { version := 1, entries :=
  [("b","2"),("a","1")] }` and `metadata2 = { version := 2, entries := [("c","3")] }`; a fake
  metadata source initially returning `metadata1` for `(A, ["meta"])` and later `metadata2`;
  `rendered1 = renderJson metadata1` and `rendered2 = renderJson metadata2`; a fake remote.
- **When:** register `putPolicy metadataStoragePath ["meta"] (.deny .perm)` and LOOKUP
  `.metadata.json`; restore policy `.mode` and LOOKUP, OPEN flags `0`, READ handle 1, OPENDIR
  and READDIR, RELEASEDIR; update the source to `metadata2`, call `putMetadata A ["meta"]
  metadata2`, GETATTR the metadata node, READ handle 1, OPEN flags `0`, READ the new handle;
  OPEN the metadata node with write-intent flags `0x1` and `0x201`; UNLINK `.metadata.json`;
  inspect stats, cache file bytes, source calls, and remote calls.
- **Then:** the deny policy makes LOOKUP return `.error .perm` with zero source calls, no
  metadata cache file, and stats `{ metadataLoads := 0, metadataPersists := 0,
  permissionRefusals := 1 }`; after restoring policy, LOOKUP returns a nonzero metadata node,
  records exactly one source call `(A, ["meta"])`, sets `metadataLoads = 1` and
  `metadataPersists = 1`, and writes exactly `rendered1` to `cachePath? config A
  ["meta",".metadata.json"]`; OPEN flags `0` returns fh `1` with `backingId = 0`; READ handle 1
  returns exactly `rendered1` with `metadataLoads = 2` and `metadataPersists = 1`; OPENDIR and
  READDIR include `.metadata.json` with dirent type `8` and leave `metadataLoads = 2`;
  `putMetadata` removes the stale cache file; GETATTR returns an `AttrOut` for the metadata
  entry; the cache file is rewritten to exactly `rendered2` with `metadataLoads = 3` and
  `metadataPersists = 2`; old handle 1 still reads `rendered1`; a new OPEN returns fh `2` with
  `backingId = 0` and reads `rendered2`, and after that open `metadataLoads = 4` with
  `metadataPersists = 2`; write-intent OPEN flags `0x1` returns `.error .rofs`, increments
  `metadataRefusals` by `1`, leaves metadata loads, persists, and `permissionRefusals`
  unchanged, leaves the cache file equal to `rendered2`, and performs no remote fetch or put;
  write-intent OPEN flags `0x201` returns `.error .rofs`, increments `metadataRefusals` by
  another `1` (total increase `2`), and leaves metadata loads unchanged; UNLINK `.metadata.json`
  returns `.error .rofs` and leaves the cache file equal to `rendered2`.
- **Why:** virtual metadata files must render deterministically, persist and refresh under the
  scoped cache, pin each open's snapshot, and refuse any write or removal through policy and
  metadata gates.

### WP6

- **Actor:** a caller changing policy via `putPolicy` and issuing opens, writes, and reads with
  owner, other, and group credentials through `Service.handleRequestAsync`.
- **Boundary:** `Service.putPolicy`/`putBaseEntry`/`putShadowEntry`,
  `Service.handleRequestAsync` open/write/read, `Fuse.Mem.openPath` fresh policy and mode
  decisions, `OpenPolicy` outcomes, `Stats.permissionRefusals`, and remote/cache/model state.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP6` with directory `["perm"]`
  (mode `0x1ed`, uid/gid `1000`, policy `.mode`); backing `["perm","bfile"]` with bytes
  `[1,2,3,4]`, `backingId = 5`, mode `0x180` (owner writable), uid/gid `1000`, policy `.mode`,
  and a seeded remote record; writable virtual `["perm","vfile"]` with bytes `[1,2,3]`, mode
  `0x180`, uid/gid `1000`, policy `.allow`; non-writable virtual `["perm","rovirt"]` with byte
  `[1]`, mode `0x1b6`, uid/gid `1000`, policy `.allow`; scopes A, scopeOther
  `{ uid := 2000, gid := 3000 }`, and scopeGroup `{ uid := 2000, gid := 1000 }`.
- **When:** deny `.rofs` on `bfile` and write-intent OPEN as A; allow and write-intent OPEN;
  deny `.acces` and WRITE on the opened handle; switch to `.mode` and read-OPEN as scopeOther;
  on `vfile`, deny `.perm` and write-intent OPEN; allow and write-intent OPEN; deny `.acces` and
  WRITE, then READ; allow and WRITE `[9]`; open read flags `0`, deny `.acces`, open read flags
  `0` again, and read held handle 3; switch to `.mode` and write-intent OPEN as scopeGroup;
  write-intent OPEN `rovirt` as A; inspect stats, remote records, cache files, and content.
- **Then:** the denied `bfile` write-intent open returns `.error .rofs`, increments
  `permissionRefusals` by `1`, performs no fetch, and leaves no cache file; after allowing,
  write-intent open returns fh `1` with `backingId = 0`, fetches once, persists exact bytes,
  and leaves `writeThroughs = 0`; the policy deny after open makes WRITE return `.error
  .acces`, increments `permissionRefusals` by `1`, and performs no write-through or remote put;
  switching to `.mode` makes scopeOther's read open return `.error .acces`, increments
  `permissionRefusals` by `1`, and performs no fetch; on `vfile`, the `.perm` deny makes
  write-intent open return `.error .perm`, increments `permissionRefusals` by `1`, and performs
  no write-through; allow grants fh `2` with `backingId = 0` and no cache file; a `.acces`
  deny after open makes WRITE return `.error .acces`, increments `permissionRefusals` by `1`,
  performs no write-through or remote put, and leaves content `[1,2,3]`; allow makes WRITE
  reply size `1`, put exactly `(A, ["perm","vfile"], [9,2,3])`, write that cache file, and set
  `writeThroughs = 1`; a new read open returns fh `3` with `backingId = 0`; denying `.acces`
  then makes the next read open return `.error .acces` and increments `permissionRefusals` by
  `1` while pinned handle 3 still reads `[9,2,3]`; under `.mode`, scopeGroup's write-intent
  open on the owner-only `vfile` returns `.error .acces` and increments `permissionRefusals` by
  `1`; write-intent open on `rovirt` returns `.error .rofs` and increments `permissionRefusals`
  by `1`.
- **Why:** authorization must be re-evaluated fresh for every open and mutation, and a denied
  request must leave remote, cache, model content, and write-through counters untouched.

### WP7

- **Actor:** a caller driving two `UserScope`s writing the same storage path, explicit and
  model-driven invalidation, scripted fake remote and cache failures, and close.
- **Boundary:** per-scope cache and remote keys, `Service.invalidate`/`invalidateScope`,
  `putBaseEntry` model-driven clearing, `RemoteStorage.put`/`delete`/`move` faults, cache-path
  failure (`EIO`), `Stats`, `Service.close` idempotence, and the post-close gate.
- **Given:** separate fresh Services under `WRITABLE_PROJECTION_CACHE_ROOT/WP7/{iso,inv,
  putfail,cachefail,delfail,movefail,policy,fetchfail,close}`:
  - `iso`: virtual writable `["iso","file"]` initial byte `[0]`, mode `0x1b6`, uid/gid `1000`,
    policy `.allow`;
  - `inv`: directory `["inv"]` and backing `["inv","blob"]` size `4`, `backingId = 9`, mode
    `0x1b6`, uid/gid `1000`, policy `.mode`, with identical 4-byte remote records seeded for A
    and B;
  - `putfail`: directory `["err"]`, virtual writable `["err","f"]` initial `[7]`, mode `0x1b6`,
    uid/gid `1000`, policy `.allow`, injectable put fault;
  - `cachefail`: directory `["err"]`, virtual writable `["err","f"]` initial `[1]`, mode
    `0x1b6`, uid/gid `1000`, policy `.allow`, with a directory placed at the expected cache path;
  - `delfail`: directory `["del"]` (uid/gid `1000`, mode `.mode`), virtual writable
    `["del","f"]` with bytes `[5]` and a seeded remote record, injectable delete fault;
  - `movefail`: directory `["mv"]` (uid/gid `1000`, mode `.mode`), virtual writable
    `["mv","old"]` with bytes `[6]` and a seeded remote record, injectable move fault;
  - `policy`: directory `["p"]` and backing `["p","b"]` size `2`, `backingId = 3`, mode
    `0x1b6`, uid/gid `1000`, policy `.mode`, with a seeded remote record;
  - `fetchfail`: directory `["f"]` and backing `["f","b"]` size `3`, `backingId = 4`, mode
    `0x1b6`, uid/gid `1000`, policy `.mode`, injectable fetch fault;
  - `close`: directory `["c"]` and virtual writable `["c","f"]` initial `[1]`, mode `0x1b6`,
    uid/gid `1000`, policy `.allow`.
- **When:** (A) write `[1]` as A and `[2]` as B to `iso/file`; (B) open `inv/blob` as A and B,
  then `invalidate A ["inv","blob"]` and reopen as A, `invalidateScope A` and reopen as A then
  B, replace the `inv/blob` base entry with mode `0x1b7` and reopen as A; (C) set put fault
  `.nospc`, write `[8,9]` on `err/f`, read, clear the fault, write `[4]` and read; (D) write
  `[3]` with a directory at the cache path, read, remove the directory, write `[4]`, read; (E)
  set delete fault `.io` and UNLINK `del/f`, then LOOKUP `f`; (F) set move fault `.io` and
  RENAME `mv/old` to `mv/new`, then LOOKUP `new`; (G) deny `.rofs` on `p/b` and write-intent
  open; (H) set fetch fault `.io` and open `f/b`; (I) open and write on `c/f`, close twice, then
  WRITE, UNLINK, and LOOKUP after close; inspect remote records, cache files, call ledgers, and
  stats throughout.
- **Then:** (A) the two writes reply size `1` each, leave A's remote record and cache file
  `[1]` and B's `[2]`, record exactly two put calls `(A, ["iso","file"], [1])` and
  `(B, ["iso","file"], [2])`, and set `writeThroughs = 2`; (B) the two opens return fh `1` and
  fh `2` with `backingId = 9`, write both cache files with exact bytes, record two fetches, and
  leave `writeThroughs = 0`; `invalidate A ["inv","blob"]` returns `.ok ()`, removes only A's
  cache file, leaves B's cache file intact, increments `invalidations` by `1`, and A's next open
  returns fh `3` with a third fetch and rewritten cache file; `invalidateScope A` returns
  `.ok ()`, removes A's scope tree, leaves B's cache file, increments `invalidations` by `1`,
  A's next open returns fh `4` with a fourth fetch, and B's next open returns fh `5` without
  fetching and increments `cacheHits` by `1`; replacing the base entry removes both scopes'
  cache files, increments `invalidations` by `1`, and A's next open returns fh `6` with a fifth
  fetch; (C) the faulted WRITE returns `.error .nospc`, increments `writeThroughFailures` by
  `1` without changing `writeThroughs`, leaves the remote record absent and cache file absent,
  and leaves model content `[8,9]`; the recovered WRITE replies size `1`, updates remote and
  cache to `[4,9]`, increments `writeThroughs` by `1`, keeps `writeThroughFailures` at its
  incremented value, and records two put calls; (D) the faulted WRITE returns `.error .io`,
  increments `writeThroughFailures` by `1` without changing `writeThroughs`, leaves the
  directory at the cache path with no temp file, updates the remote record to `[3]`, and leaves
  model content `[3]`; after removing the directory, the next WRITE replies size `1`, updates
  remote and cache to `[4]`, increments `writeThroughs` by `1`, keeps the failure count, and
  leaves no temp file; (E) the faulted UNLINK returns `.error .io`, increments
  `writeThroughFailures` by `1` without changing `writeThroughs`, leaves the remote record `[5]`
  and cache file intact, records one delete call, and leaves LOOKUP of `f` returning
  `.error .noent`; (F) the faulted RENAME returns `.error .io`, increments
  `writeThroughFailures` by `1` without changing `writeThroughs`, leaves the old remote record
  `[6]` and old cache file intact with the new remote and new cache absent, records one move
  call `(A, ["mv","old"], ["mv","new"])`, and leaves LOOKUP of `new` succeeding with an entry;
  (G) the denied write-intent open returns `.error .rofs`, increments `permissionRefusals` by
  `1`, performs no fetch, and leaves no cache file; (H) the faulted open returns `.error .io`,
  reports `fetches = 1` and `fetchFailures = 1`, leaves no cache file, and performs no remote
  mutation; (I) both closes succeed, post-close WRITE, UNLINK, and LOOKUP each return
  `.error .io`, and stats, remote put call count, and the cache file set under the close root
  are unchanged.
- **Why:** user scopes must stay isolated across invalidation and failure, explicit and
  model-driven invalidation must clear only the intended cache, and failures must be observable
  without corrupting unrelated state or bypassing the post-close gate.

### WP8

- **Actor:** a repository auditor and builder running the check executable and the focused
  audit script.
- **Boundary:** the package file set, `examples/writable-projection/lakefile.lean`,
  `lake-manifest.json`, `lean-toolchain`, `WritableProjection.lean` root imports,
  `tests/writable-example/{WritableProjectionCheck.lean,run.sh,audit.sh}`, the forbidden-token
  scan with affirmative and negative detector controls, and repository state relative to the
  base revision.
- **Given:** the example package files, the check source, `run.sh`, and `audit.sh`; the
  forbidden Lean-token list (`IO.asTask`, `Thread.create`, `pthread_create`, `sorry`,
  `native_decide`, `axiom`, `monoMsNow`, `monotonic`, `IO.sleep`, `System.time`,
  `IO.monoNanosNow`, `/dev/fuse`, `mount`, `network`, `Socket`, `IO.Process.{spawn,run,output,
  check,wait}`, `LeanIn.Net`, `IO.Ref`); affirmative control text containing every forbidden
  token and a safe control with none; the lowercased runner-token list (`sleep`, `timeout`,
  `flock`, `curl`, `wget`, `/dev/fuse`, `skip`); base revision
  `6f29202a51a36c50854e838c79f494f60e66fe84`.
- **When:** run the check executable, whose WP8 group inspects the file set and contents and
  scans the Lean sources; run `tests/writable-example/run.sh` and
  `tests/writable-example/audit.sh`.
- **Then:** every listed package/check file is present as a regular file; `lakefile.lean`
  contains exact `require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"`,
  `require fuse from "../.."`, and `lean_exe «writable-projection-check»` with
  `srcDir := "../../tests/writable-example"`; `lake-manifest.json` contains the exact LeanIn
  rev `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, inputRev `v0.34.0`, fuse dir `../..`, and
  package name `«writable-projection»`; `lean-toolchain` is `leanprover/lean4:v4.35.0`; the root
  module imports all four submodules and documents `Service.handleRequestAsync`; the check
  contains `Service.handleRequestAsync` and exactly one `LeanIn.Sched.Executor.new` occurrence;
  `run.sh` wires `pkg="$root/examples/writable-projection"`, the package build, the check-target
  build, `mktemp -d`, `export WRITABLE_PROJECTION_CACHE_ROOT="$cache_root"`,
  `lake exe writable-projection-check`, and `exit 1`, and contains no lowercased forbidden
  runner token; `audit.sh` contains `ok WPA/`, `FAIL WPA/`, `ok WPA (`, `exit 0`, and `exit 1`;
  the forbidden Lean-token detector matches the affirmative control and rejects the safe
  control, and finds no forbidden token in `WritableProjection.lean`, `Types.lean`,
  `Locks.lean`, `Files.lean`, `Service.lean`, or `WritableProjectionCheck.lean`; `run.sh` builds
  the package and check target and runs the executable to a green result; `audit.sh` prints
  per-check `ok WPA/<label>` lines and a final `ok WPA (<n> checks)` line, exits `0`, and
  confirms base-relative permitted-path confinement (`Fuse.lean`, `Fuse/`, root
  `README.md`/`AGENTS.md`/`ROADMAP.md`, and the `examples/`, `packages/`, and `tests/` trees),
  unchanged remaining non-owned surfaces (root flake/lake/toolchain files, `LICENSE`, `NOTICE`),
  package pins and imports, direct
  `Service.handleRequestAsync` composition, the write-through invariant, runner wiring, and its
  own read-only behavior.
- **Why:** the example must remain confined to its own package and check paths, pin the
  documented dependencies, and stay free of forbidden nondeterministic or external mechanisms,
  as verified by both the executable and the repository audit.

### WP9

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["links"]`, the in-memory fake remote and
  metadata sources, and the temporary cache root supplied by
  `WRITABLE_PROJECTION_CACHE_ROOT/WP9`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.symlink`, `readlink`, `open`,
  `rename`, and `unlink`; `RemoteStorage.put`/`delete`/`move` call ledgers and records;
  persistent cache files under `cachePath?`; `Stats.writeThroughs`, `writeThroughFailures`, and
  `permissionRefusals`; and the `MetadataSource` call ledger and metadata cache path.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP9` with a writable directory
  `["links"]` (mode `0x1ed`, uid/gid `1000`, policy `.mode`), a fake remote and metadata source,
  and scope A `{ uid := 1000, gid := 1000 }`.
- **When:** SYMLINK `["links","ln"]` to `"target/file"`; READLINK the new link node; read-intent
  and write-intent OPEN that node; install `.deny .perm` policy on `["links"]` and SYMLINK
  `"denied"`, then restore `.mode`; SYMLINK `".metadata.json"` under `["links"]`; SYMLINK `"mv"`
  to `"t"`, RENAME `"mv"` to `"renamed"`, and UNLINK `"renamed"`; then SYMLINK with an empty
  target, with a 4096-byte target, and a duplicate name `"ln"`.
- **Then:** the first SYMLINK returns `.ok (.entry ...)` with size `11`, symlink type bits and
  mode `0xA1FF`, nlink `1`, uid/gid `1000`, and logical-clock timestamps; it records exactly one
  `put` call `(A, ["links","ln"], "target/file")`, leaves the remote record equal to those
  target bytes, writes a regular cache file at `cachePath? config A ["links","ln"]` with those
  bytes, leaves no temporary cache file, and reports `writeThroughs = 1` and
  `writeThroughFailures = 0` with no metadata source call. READLINK returns
  `.ok (.data targetBytes)` with the exact target bytes and performs no additional remote
  put/delete/move, no metadata source call, and no stats change. Read-intent and write-intent
  OPEN on the link both return `.error .loop`, leaving remote, cache, and counters at their prior
  values. The denied SYMLINK returns `.error .perm`, increments `permissionRefusals` by `1`,
  performs no put or cache write, and makes no metadata source call with `writeThroughs`
  unchanged; the `.metadata.json` SYMLINK returns `.error .exist` with no metadata source load,
  no metadata cache file, no put or cache file, and unchanged `writeThroughs`. SYMLINK `"mv"`
  puts its target bytes and cache file; RENAME returns `.ok .empty`, records the move call
  `(A, ["links","mv"], ["links","renamed"])`, removes the old cache file and remote record,
  writes the new cache file with the exact target bytes, and increments `writeThroughs` by `1`;
  UNLINK returns `.ok .empty`, records the delete call `(A, ["links","renamed"])`, removes the
  cache file and remote record, performs no extra put, and increments `writeThroughs` by `1`.
  The empty-target SYMLINK returns `.error .inval`, the 4096-byte-target SYMLINK returns
  `.error .nametoolong`, and the duplicate SYMLINK returns `.error .exist`; each performs no
  put, cache write, remote mutation, metadata source call, or counter change, and the existing
  `"ln"` cache and remote bytes stay `"target/file"`.
- **Why:** symbolic links must compose with persistent write-through, metadata-name refusal, and
  fresh per-open policy without changing the existing cache, remote, or permission rules.

### WP11

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["nodes"]`, the in-memory fake remote and metadata
  sources, and the temporary cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP11`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.mknod`, `lookup`, and `getattr`;
  `RemoteStorage.put` call ledger and records; persistent cache files under `cachePath?`;
  `Stats.writeThroughs`, `writeThroughFailures`, and `permissionRefusals`; and the
  `MetadataSource` call ledger and metadata cache path.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP11` with a writable directory
  `["nodes"]` (mode `0x1ed`, uid/gid `1000`, policy `.mode`), a fake remote and metadata source,
  and scope A `{ uid := 1000, gid := 1000 }`.
- **When:** MKNOD `"reg"` with mode `0x81a4` (`0x8000 + 0o644`) and umask `0`; MKNOD `"reg2"`
  with mode `0x180` (`0o600`, type bits `0`) and umask `0`; MKNOD FIFO, character, block,
  directory, symlink, and socket special modes; MKNOD a duplicate `"reg"` and `".metadata.json"`;
  install `.deny .perm` policy on `["nodes"]` and MKNOD `"denied"`, then restore `.mode`; LOOKUP
  `"reg"` and GETATTR the `"reg"` node.
- **Then:** the first MKNOD returns `.ok (.entry ...)` with size `0`, regular mode `0x81a4`,
  nlink `1`, uid/gid `1000`, and logical-clock timestamps; it records exactly one `put` call
  `(A, ["nodes","reg"], empty bytes)`, leaves the remote record equal to empty bytes, writes a
  regular cache file at `cachePath? config A ["nodes","reg"]` with empty bytes, leaves no
  temporary cache file, and reports `writeThroughs = 1`, `writeThroughFailures = 0`, and no
  metadata source call. The second MKNOD returns regular mode `0x8180`, puts empty bytes, writes
  an empty cache file, and increments `writeThroughs` to `2`. Each unsupported special type
  returns `.error .notsupp` with no put, no cache file, no metadata source call, and unchanged
  `writeThroughs`. Duplicate `"reg"` and `".metadata.json"` MKNOD return `.error .exist` with no
  put, no cache file, no metadata source call, and no counter change. The denied MKNOD returns
  `.error .perm`, increments `permissionRefusals` by `1`, performs no put, cache write, or
  metadata source call, and leaves `writeThroughs` unchanged. LOOKUP and GETATTR on the created
  node report empty regular mode `0x81a4` attributes and perform no remote put, metadata work,
  or `writeThroughs` change.
- **Why:** node creation must compose with persistent write-through, special-type refusal,
  metadata-name refusal, and fresh parent policy without changing existing cache or remote
  rules.

### WP10

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["hard"]` (mode `0x1ed`, uid/gid `1000`, policy
  `.mode`), a writable virtual file `["hard","a"]` seeded with bytes `[10,20,30]` (mode
  `0x1b6`, uid/gid `1000`, policy `.mode`), a second seeded file `["hard","p"]` with bytes
  `[7,8,9]`, the in-memory fake remote and metadata sources, and the temporary cache root
  supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP10`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.link` (`LinkIn.oldnodeid`),
  `unlink`, `rename`, `open`, `write`, `read`, `lookup`, and `getattr`;
  `RemoteStorage.put`/`delete`/`move` call ledgers and records; persistent cache files under
  `cachePath?`; `Stats.writeThroughs`, `writeThroughFailures`, and `permissionRefusals`; and
  the `MetadataSource` call ledger and metadata cache paths.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP10` with the writable
  directory `["hard"]`, the seeded files `["hard","a"]` and `["hard","p"]`, resolved node ids
  for `["hard"]` and `["hard","a"]`, no remote puts, no cache file for `["hard","a"]`,
  `writeThroughs = 0`, and scope A `{ uid := 1000, gid := 1000 }`.
- **When:** LINK `"b"` under `["hard"]` to the source node of `["hard","a"]`; read-open
  `["hard","a"]`, write-intent open `["hard","b"]`, and WRITE `[99,20,30]` at offset `0`
  through `b`; SETXATTR `user.k` = `"v"` on `a`, GETXATTR through `b`, REMOVEXATTR through
  `b`, and GETXATTR on `a`; UNLINK `"b"`, then LOOKUP `"b"`, GETATTR and OPEN `a`; LINK `"c"`
  to `a`, RENAME `"c"` to `"d"`; LINK `"q"` to `["hard","p"]`, UNLINK `"p"`, install
  `.deny .perm` on `["hard","q"]`, write-intent OPEN `q`, write-intent OPEN `a`, restore
  `.mode` and write-intent OPEN `q`; install `.deny .perm` on `["hard"]` and LINK `"denied"`,
  restore, LINK `".metadata.json"`, LINK `"dirsrc"` from the directory node `["hard"]`, and
  LINK duplicate name `"a"`.
- **Then:** the first LINK returns `.ok (.entry ...)` with `nodeid` equal to the source node
  id and `attr.nlink = 2`, records exactly one new `put` call `(A, ["hard","b"], bytesA)`,
  leaves the remote record for `["hard","b"]` equal to bytesA, writes a regular cache file at
  `cachePath? config A ["hard","b"]` with bytesA, leaves no temporary cache file, and
  increments `writeThroughs` by exactly `1`; the put ledger contains no entry for
  `["hard","a"]`, no cache file is created for `a`, and no metadata source call occurs.
  Write-intent OPEN `b` grants a writable handle and WRITE reports size `3`; exactly two new
  puts carry the updated bytes `[99,20,30]`, one for `["hard","a"]` and one for
  `["hard","b"]`, both cache files hold `[99,20,30]`, `writeThroughs` increases by `2`, the
  previously pinned read handle on `a` still reads `[10,20,30]`, and the live write handle
  reads `[99,20,30]`. The shared xattr operations return `.empty` for SETXATTR and
  REMOVEXATTR, GETXATTR through `b` returns `"v"`, and GETXATTR on `a` after removal returns
  `.nodata`, with no put, remote-record, cache-byte, `writeThroughs`, or metadata-source
  change. UNLINK `"b"` returns `.ok .empty`, records `delete (A, ["hard","b"])`, removes `b`'s
  remote record and cache file, increments `writeThroughs` by `1`, performs no put for `a`,
  leaves `a`'s remote record and cache bytes unchanged, makes LOOKUP `"b"` return `.noent`,
  and leaves `a` resolvable as a regular file with `nlink = 1` and openable. LINK `"c"`
  returns the shared node id with `nlink = 2`, puts only `["hard","c"]` with the shared bytes,
  writes its cache file, and increments `writeThroughs` by `1`; RENAME `"c"` to `"d"` returns
  `.ok .empty`, records `move (A, ["hard","c"], ["hard","d"])`, removes `c`'s old remote
  record and cache file, writes `d`'s remote record and cache file with the shared bytes,
  performs no put, leaves `a`'s record and cache untouched, and increments `writeThroughs` by
  `1`. After UNLINK `"p"`, the link path `q` returns `.error .perm` for write-intent OPEN
  under `.deny .perm`, increments `permissionRefusals` by `1`, performs no put/delete/move or
  cache change, and leaves `q` and `a` bytes intact; OPEN on `a` under `.mode` still succeeds,
  and OPEN on `q` succeeds after restoring `.mode`, with `permissionRefusals` still at `+1`.
  The denied-parent LINK returns `.error .perm`, increments `permissionRefusals`, performs no
  put/delete/move, cache write, or metadata source call, and leaves `writeThroughs` unchanged;
  LINK `".metadata.json"` returns `.error .exist` with no metadata source call, metadata
  cache file, child cache file, put, or stats change; LINK from the directory node returns
  `.error .perm` with `permissionRefusals` incremented by `1` and no put/delete/move, cache
  file, metadata call, or `writeThroughs` change; duplicate LINK `"a"` returns `.error .exist`
  with unchanged stats and no put/delete/move; the metadata source call ledger is unchanged
  across all refusals.
- **Why:** hard links must compose shared content and xattr state with per-path write-through,
  nlink lifecycle reconciliation, metadata-name refusal, and fresh per-path policy without
  changing existing cache or remote rules.

### WP12

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["xattr"]` (mode `0x1ed`, uid/gid `1000`,
  policy `.mode`), a writable virtual file `["xattr","f"]` seeded with bytes `[0,0,0]` (mode
  `0x1a4`, uid/gid `1000`, policy `.mode`), a writable `["xattr","ro"]` file with mode `0x180`
  and seeded xattr `user.k` = `"v"`, a metadata directory `["xattr","meta"]` with a fake
  metadata source response, the in-memory fake remote and metadata sources, and the temporary
  cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP12`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.setxattr`, `getxattr`,
  `listxattr`, `removexattr`, `setattr`, `link`, `write`, `open`, and `lookup`;
  `Fuse.GetxattrOut`/data replies; `RemoteStorage.put`/`delete`/`move` ledgers and records;
  persistent cache files under `cachePath?`; `Stats.writeThroughs`, `writeThroughFailures`,
  `permissionRefusals`, `metadataRefusals`, `metadataLoads`, and `metadataPersists`; and the
  `MetadataSource` call ledger and metadata cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP12` with the directory and
  seeded files above, resolved node ids for `["xattr"]`, `["xattr","f"]`, and `["xattr","ro"]`,
  a metadata response for `(A, ["xattr","meta"])`, and scope A `{ uid := 1000, gid := 1000 }`.
- **When:** write-intent OPEN `["xattr","f"]` and WRITE `[1,2,3]` at offset `0`; SETXATTR
  `user.k` = `"v"`, GETXATTR size `0`/`1`, SETXATTR/GETXATTR/REMOVEXATTR on `user.tmp` with a
  short GETXATTR buffer, GETXATTR absent name, LISTXATTR size `0`/`6`/`7`, SETXATTR with
  `XATTR_CREATE` on an existing name and `XATTR_REPLACE` on an absent name, SETXATTR with
  non-zero `setxattrFlags`, invalid flags, empty name, overlong name, REMOVEXATTR existing and
  then absent, GETXATTR after removal; then SETXATTR `user.k` = `"v"` and a timestamp-only
  SETATTR with explicit `FATTR_ATIME`/`FATTR_MTIME`; LINK `"g"` to `f`, LOOKUP `"g"`,
  SETXATTR `user.h` = `"hv"` on `f`, GETXATTR and LISTXATTR through `g`, REMOVEXATTR through
  `g`, GETXATTR through `f`; SETXATTR `user.keep` = `"kv"`, install `.deny .perm` on
  `["xattr","f"]`, SETXATTR/REMOVEXATTR/GETXATTR/LISTXATTR, restore `.mode` and re-read;
  SETXATTR as scope `{ uid := 2000, gid := 3000 }`, GETXATTR as that scope on `f` and on `ro`,
  and GETXATTR as scope A on `ro`; LOOKUP `".metadata.json"` under `["xattr","meta"]`, then
  GETXATTR size `0` and nonzero, LISTXATTR size `0` and nonzero, SETXATTR, and REMOVEXATTR on
  the metadata node.
- **Then:** the baseline WRITE records exactly one put
  `(A, ["xattr","f"], [1,2,3])`, writes the remote record and a regular cache file with
  `[1,2,3]`, leaves no temporary cache file, and reports `writeThroughs = 1`,
  `writeThroughFailures = 0`, `permissionRefusals = 0`, `metadataLoads = 0`, and
  `metadataPersists = 0`. The xattr-only operations return `.empty` for SETXATTR/REMOVEXATTR,
  `.xattrSize { size := 1 }` for the size-`0` GETXATTR, `"v"` for the sized GETXATTR,
  `.error .range` for the short GETXATTR and short LISTXATTR, `.error .nodata` for absent and
  removed names, `.xattrSize { size := 7 }` and `"user.k\0"` for LISTXATTR size `0` and `7`,
  `.error .exist` for `XATTR_CREATE` on the existing name, `.error .nodata` for
  `XATTR_REPLACE` on the absent name, `.error .notsupp` for non-zero `setxattrFlags`,
  `.error .inval` for invalid flags and empty name, and `.error .nametoolong` for the
  256-byte name; their remote put/delete/move ledgers, remote record and cache bytes for `f`,
  `writeThroughs = 1`, `permissionRefusals = 0`, and metadata source calls remain unchanged.
  The coupled xattr plus timestamp-only SETATTR returns `.attr` with the requested times and
  leaves the remote `put` ledger exactly at its baseline list, the remote record and cache-f
  bytes unchanged, `writeThroughs` unchanged, no temporary cache file, and no metadata source
  call; a spurious content put, cache rewrite, or `writeThroughs` increment fails this
  expectation. LINK `"g"` returns the shared node id with `nlink = 2`, LOOKUP `"g"` returns
  that node id, and the shared xattr operations return `.empty`, `"hv"`, `"user.h\0user.k\0"`,
  and `.nodata` with no new remote put/delete/move, remote-record, cache-byte, or
  `writeThroughs` change. Denied SETXATTR/REMOVEXATTR/GETXATTR/LISTXATTR under `.deny .perm`
  each return `.error .perm`, increment `permissionRefusals` by `4` total, freeze
  remote/cache/write-through state, and leave `user.keep` = `"kv"` and `user.k` = `"v"`
  intact after restoring `.mode`. The mode-denied SETXATTR by the other scope returns
  `.error .acces`, increments `permissionRefusals` by `1`, adds no xattr, and freezes
  remote/cache/write-through state; other-scope GETXATTR on `f` returns `"kv"`, owner GETXATTR
  on `ro` returns `"v"`, and other-scope GETXATTR on `ro` returns `.error .acces` with
  `permissionRefusals` incremented by `1`, no remote put, no `ro` cache file, and unchanged
  `writeThroughs`. LOOKUP `".metadata.json"` binds a node, calls the metadata source once,
  persists the rendered metadata cache bytes, and reports `metadataLoads = 1` and
  `metadataPersists = 1`; GETXATTR on the metadata node at size `0` and nonzero returns
  `.error .nodata`, LISTXATTR size `0` returns `.xattrSize { size := 0 }`, LISTXATTR nonzero
  returns `.ok (.data ...)` with empty bytes, and SETXATTR/REMOVEXATTR
  return `.error .rofs`; those metadata xattr requests make no additional metadata source
  call, leave `metadataLoads`/`metadataPersists`/`metadataRefusals` unchanged, leave the
  metadata cache bytes and `f` cache bytes unchanged, perform no remote put/delete/move, leave
  `writeThroughs` unchanged, increment `permissionRefusals` by `2`, and leave no temporary
  cache file.
- **Why:** per-node xattrs must compose with content-only write-through, hard-link sharing,
  metadata virtual-file refusals, and fresh permission policy without changing existing cache
  or remote rules.

### WP13

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["falloc"]` (mode `0x1ed`, uid/gid `1000`,
  policy `.mode`), writable virtual files `["falloc","f"]` seeded with bytes `[1,2,3,4,5]`,
  `["falloc","h"]` seeded with bytes `[10,20,30,40,50]` for hard-link pairing, `["falloc","pd"]`
  seeded with bytes `[1,2,3,4]`, and `["falloc","nw"]` seeded with bytes `[5,6]` (all mode
  `0x1a4`, uid/gid `1000`, policy `.mode`), a backing entry `["falloc","b"]` (`backingId = 7`,
  size `1`, mode `0x1a4`, uid/gid `1000`, policy `.mode`) with seeded remote bytes `[42]`, a
  metadata directory `["falloc","meta"]` with a fake metadata response, the in-memory fake
  remote and metadata sources, and the temporary cache root supplied by
  `WRITABLE_PROJECTION_CACHE_ROOT/WP13`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.fallocate` (`FallocateIn`:
  `fh`, `offset`, `length`, `mode`, `padding`; mode bits `0` allocate, `1` keep-size,
  `2` punch-hole, `16` zero-range); `Fuse.RequestBody.open`, `read`, `link`, and `lookup`;
  `RemoteStorage.put`/`delete`/`move` call ledgers and records; persistent cache files under
  `cachePath?`; `Stats.writeThroughs`, `writeThroughFailures`, `permissionRefusals`,
  `metadataLoads`, and `metadataPersists`; and the `MetadataSource` call ledger and metadata
  cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP13` with the directory,
  seeded files, backing entry, and metadata directory above; resolved node ids for the
  directory and seeded files; a write-intent OPEN flags `0x1` on `["falloc","f"]` granting a
  writable handle with `backingId = 0`; no remote puts, no cache files for the seeded virtual
  files, `writeThroughs = 0`, and no metadata source calls; scope A `{ uid := 1000,
  gid := 1000 }` and scopeOther `{ uid := 2000, gid := 3000 }`.
- **When:** FALLOCATE mode `0` at offset `5`, length `2` on `f`; FALLOCATE keep-size mode `1`
  at offset `2`, length `3` and at offset `7`, length `2`; FALLOCATE punch-hole mode `3` at
  offset `2`, length `3` and at offset `7`, length `2`; FALLOCATE zero-range mode `16` at
  offset `1`, length `2` and at offset `6`, length `3`; FALLOCATE keep-size zero-range mode
  `17` at offset `0`, length `1` and at offset `9`, length `2`; FALLOCATE mode `0` with length
  `0`; LINK `"g"` to `h`, write-intent OPEN `h`, FALLOCATE allocate on `h` through the link
  group, then no-op punch-hole and invalid punch-without-keep FALLOCATE on `h`; write-intent
  OPEN `pd`, FALLOCATE content-changing mode `0` as scopeOther, install `.deny .perm` at
  `["falloc","pd"]` and FALLOCATE content-changing mode `16` as scope A; FALLOCATE on unknown
  handle `99999`, on a read-open snapshot handle of `h`, on a read-open passthrough handle of
  `b`, with punch-hole mode `2`, with unsupported modes `4`, `8`, `32`, and `19`, on a
  write-intent handle of `nw` after replacing `["falloc","nw"]` with a non-writable virtual
  entry, and with offset `2^64 - 1`, length `2`, mode `0`; LOOKUP `".metadata.json"` under
  `["falloc","meta"]`, read-open the metadata node, FALLOCATE that snapshot handle, FALLOCATE
  `pd` allocate mode `0` at offset `4`, length `2`, and no-op/refused FALLOCATE on `f`; inspect
  put/delete/move ledgers, remote records, cache files, stats, and the metadata ledger.
- **Then:** the first FALLOCATE returns `.ok .empty`, extends `f` to `[1,2,3,4,5,0,0]`, records
  exactly one new `put` `(A, ["falloc","f"], [1,2,3,4,5,0,0])`, leaves the remote record and a
  regular cache file at `cachePath? config A ["falloc","f"]` equal to those bytes, leaves no
  temporary cache file, increments `writeThroughs` by `1`, and makes no metadata source call.
  Keep-size calls return `.ok .empty` with unchanged put ledger, remote record, cache bytes,
  and `writeThroughs`. Punch-hole mode `3` at offset `2` length `3` returns `.ok .empty` and
  updates `f` to `[1,2,0,0,0,0,0]` with one new put, exact remote record, exact regular cache
  file, no temporary file, and `writeThroughs` +1; the offset-at-EOF call is a no-op leaving
  ledger, record, cache, and counter unchanged. Zero-range mode `16` at offset `1` length `2`
  zeroes the in-range bytes to `[1,0,0,0,0,0,0]` with one new put/cache/+1; zero-range at
  offset `6` length `3` zero-extends to `[1,0,0,0,0,0,0,0,0]` with one new put, exact remote
  record and cache bytes including the new size, and `writeThroughs` +1. Keep-size zero-range
  mode `17` at offset `0` length `1` zeroes the first byte to nine zero bytes size `9` with one
  new put, exact cache/remote bytes, and `writeThroughs` +1; the offset-at-EOF call is a no-op
  leaving ledger, record, cache, and counter unchanged. The length-`0` FALLOCATE returns
  `.ok .empty` with no put, remote, cache, or `writeThroughs` change. LINK `"g"` returns the
  shared node id with `nlink = 2`, puts exactly `["falloc","g"]` with `h`'s current bytes, and
  increments `writeThroughs` by `1`. FALLOCATE allocate on `h` through the link group extends
  `h` and `g` to `[10,20,30,40,50,0,0]`, records exactly one `put` for each of
  `["falloc","h"]` and `["falloc","g"]` with those bytes, leaves both remote records and both
  regular cache files equal to those bytes, increments `writeThroughs` by `2`, and leaves no
  temporary file; the following no-op and refused calls leave both paths' remote records,
  cache files, the put ledger, and `writeThroughs` unchanged. The other-scope content-changing
  FALLOCATE on `pd` returns `.error .acces` and the `.deny .perm` call returns `.error .perm`,
  each increments `permissionRefusals` by `1`, performs no put/cache/`writeThroughs` change,
  and leaves `pd` bytes and size intact. Every validation/refusal control leaves the put
  ledger, remote records, cache files, and `writeThroughs` unchanged: unknown handle returns
  `.badf`; read-open snapshot handle returns `.badf`; passthrough backing handle returns
  `.nosys`; mode `2` returns `.inval`; modes `4`, `8`, `32`, and `19` return `.notsupp`; the
  non-writable replacement entry returns `.rofs` and increments `permissionRefusals` by `1`;
  the overflowing offset/length returns `.fbig`. Metadata binding via LOOKUP calls the source,
  persists the rendered bytes, and read-open yields a pinned snapshot handle with
  `metadataLoads = 2` and `metadataPersists = 1`; FALLOCATE on that metadata snapshot handle
  returns `.badf`, and every FALLOCATE on regular paths after binding — content-changing,
  no-op, and refused — performs no additional metadata source call, leaves
  `metadataLoads`/`metadataPersists` and the metadata cache bytes unchanged, and records no
  put for the metadata path; the content-changing allocate on `pd` after binding still puts
  `(A, ["falloc","pd"], [1,2,3,4,0,0])`, writes its regular cache file, and increments
  `writeThroughs` by `1`.
- **Why:** FALLOCATE content mutations must compose with write-through reconciliation across
  hard-link groups, metadata isolation, parameter validation, and fresh per-operation write
  authorization without changing existing cache, remote, or metadata rules.

### WP14

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with a writable directory `["copy"]` and metadata directory
  `["copy","meta"]` (both mode `0x1ed`, uid/gid `1000`, policy `.mode`), writable virtual files
  `["copy","src"]` seeded with `[1,2,3,4,5]`, `["copy","dst"]` seeded with `[0,0,0]`,
  `["copy","ext"]` seeded with `[9,9]`, `["copy","live"]` seeded with `[5,6,7]`,
  `["copy","hd"]` seeded with `[1,1,1]`, `["copy","mdst"]` seeded with `[7,7,7,7,7,7]`,
  `["copy","pdst"]` seeded with `[1,2,3,4]`, `["copy","gone"]` seeded with `[1]`, and
  `["copy","dwr"]` seeded with `[2,2]` (all mode `0x1a4`, uid/gid `1000`, policy `.mode`), a
  non-writable virtual file `["copy","ro"]` seeded with `[11,22,33]`, a backing entry
  `["copy","b"]` (`backingId = 5`, size `1`, mode `0x1a4`, uid/gid `1000`, policy `.mode`) with
  seeded remote bytes `[42]`, a fake metadata response for `(A, ["copy","meta"])`, the
  in-memory fake remote and metadata sources, and the temporary cache root supplied by
  `WRITABLE_PROJECTION_CACHE_ROOT/WP14`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.copyFileRange`
  (`CopyFileRangeIn`: `fhIn`, `offIn`, `nodeidOut`, `fhOut`, `offOut`, `len`, `flags`);
  `Fuse.RequestBody.open`, `read`, `write`, `link`, `lookup`, and `fallocate`; `Fuse.WriteOut`
  replies; `RemoteStorage.put`/`delete`/`move` call ledgers and records; persistent cache files
  under `cachePath?`; `Stats.writeThroughs`, `writeThroughFailures`, `permissionRefusals`,
  `metadataRefusals`, `metadataLoads`, and `metadataPersists`; and the `MetadataSource` call
  ledger and metadata cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP14` with the entries above;
  resolved node ids for the directory and seeded files; a read-intent OPEN flags `0` on `src`
  granting a pinned source snapshot handle; a write-intent OPEN flags `0x1` on `dst` granting
  a writable destination handle with `backingId = 0`; no remote puts, no source or destination
  cache files, `writeThroughs = 0`, and no metadata source calls; scope A and scopeOther
  `{ uid := 2000, gid := 3000 }`.
- **When:** COPY_FILE_RANGE with source snapshot handle `src`, `offIn = 1`, destination handle
  `dst`, `offOut = 1`, `len = 3`, flags `0`; zero-byte copies from `src` past EOF and with
  length `0`; LOOKUP `".metadata.json"` under `["copy","meta"]`, OPEN flags `0` to pin a
  metadata snapshot handle, and COPY from that handle into `mdst` at offset `0` length `4`,
  then a zero-byte COPY past the metadata EOF; LINK `"hd2"` to `hd`, write-intent OPEN `hd`,
  and COPY from `src` into `hd`; read-open `ro` and COPY from it into `ext` at offset `4` to
  extend with a zero-filled gap; write-intent OPEN `live`, WRITE `[8,9]` at offset `1`, and
  COPY from the live writable `live` handle into `ext` at offset `0`; validation/refusal
  controls: non-zero flags with unknown handles, unknown `fhIn`, read-open passthrough `b` as
  source, unknown `fhOut`, passthrough `b` as destination, read-open snapshot `dst` as
  destination, `nodeidOut` mismatch, write-intent `gone` after replacing its entry with a
  non-writable virtual entry, write-intent `dwr` after replacing its entry with a non-writable
  virtual entry, write-intent `pdst` with COPY as scopeOther, `.deny .perm` policy on
  `["copy","pdst"]`, destination offset `2^64 - 1` with length `1`, write-intent OPEN
  `.metadata.json`, metadata snapshot handle as `fhOut`, and zero-byte COPY from `src` past
  EOF; inspect ledgers, records, cache files, stats, and metadata state throughout.
- **Then:** the first COPY returns `.ok (.write { size := 3, padding := 0 })`, leaves `dst`
  content `[0,2,3,4]`, records exactly one new `put` `(A, ["copy","dst"], [0,2,3,4])`, leaves
  the destination remote record and a regular cache file at
  `cachePath? config A ["copy","dst"]` equal to those bytes, leaves no temporary cache file,
  and increments `writeThroughs` by `1`; `src` receives no put, no cache file, and no remote
  record. Zero-byte copies reply size `0` with unchanged put ledger, remote record, cache
  bytes, and `writeThroughs`. Metadata LOOKUP and OPEN call the source twice, persist the
  rendered bytes, and leave `metadataLoads = 2` and `metadataPersists = 1`; COPY from the
  metadata snapshot handle into `mdst` replies with the copied prefix length, updates `mdst`
  remote and regular cache bytes to the exact prefix followed by the untouched existing tail,
  records exactly one put for `["copy","mdst"]`, and increments `writeThroughs` by `1`; no
  metadata source call occurs during the copy, `metadataLoads`/`metadataPersists` and the
  metadata cache bytes stay unchanged, no put is recorded for the metadata path, and the
  zero-byte metadata copy replies size `0` with no mutation. LINK `"hd2"` puts exactly
  `["copy","hd2"]` with `[1,1,1]` and increments `writeThroughs` by `1`; COPY from `src` into
  `hd` replies size `3`, puts exactly one `(A, ["copy","hd"], [1,2,3])` and one
  `(A, ["copy","hd2"], [1,2,3])`, leaves both remote records and both regular cache files
  `[1,2,3]`, increments `writeThroughs` by `2`, and leaves `src` untouched. COPY from read-open
  non-writable `ro` into `ext` replies size `2`, puts `(A, ["copy","ext"], [9,9,0,0,22,33])`
  and its cache file, and increments `writeThroughs` by `1`. After the live write-through on
  `live` (`[5,8,9]`), COPY from the live writable handle into `ext` replies size `2`, puts
  `(A, ["copy","ext"], [5,8,0,0,22,33])`, writes its cache file, increments `writeThroughs` by
  `1`, and performs no new put for `live`. Every validation/refusal control performs no put,
  cache, remote, or `writeThroughs` change and leaves `dst`, `pdst`, `dwr`, and `gone` content
  untouched: non-zero flags return `.inval` before handle lookup; unknown `fhIn` returns
  `.badf`; passthrough source returns `.nosys`; unknown `fhOut` returns `.badf`; passthrough
  destination returns `.nosys`; snapshot destination returns `.badf`; `nodeidOut` mismatch
  returns `.inval`; the non-writable source entry returns `.badf`; the non-writable
  destination entry returns `.rofs` and increments `permissionRefusals` by `1`; other-scope
  COPY returns `.acces` and policy-denied COPY returns `.perm`, each incrementing
  `permissionRefusals` by `1`; overflowing destination offset returns `.fbig`; write-intent
  OPEN on `.metadata.json` returns `.rofs` and increments `metadataRefusals` by `1` without a
  metadata source call; metadata snapshot handle as `fhOut` returns `.badf`; and zero-byte
  COPY replies size `0`. All COPY requests on regular paths perform no metadata source call
  and leave the metadata cache bytes, `metadataLoads`, and `metadataPersists` unchanged; the
  metadata path never receives a put.
- **Why:** COPY_FILE_RANGE destination updates must compose with write-through reconciliation
  across hard-link groups, source snapshots and live sources, metadata source isolation, and
  fresh per-operation write authorization without changing existing cache or remote rules.

### WP15

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`) and scopeOther (`{ uid := 2000, gid := 3000 }`), with writable directory
  `["dir"]` (mode `0x1c0`, uid/gid `1000`, policy `.mode`), metadata directory `["dir","meta"]`
  (mode `0x1ed`, uid/gid `1000`, policy `.mode`) with a scripted fake metadata response, the
  in-memory fake remote and metadata sources, and the temporary cache root supplied by
  `WRITABLE_PROJECTION_CACHE_ROOT/WP15`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.mknod`, `opendir`, `fsyncdir`,
  `releasedir`, and `readdir`; `Fuse.FsyncIn` (`fh`, `fsyncFlags`, `padding`); `RemoteStorage`
  call ledgers and records; persistent cache files under `cachePath?`;
  `Stats.writeThroughs`/`writeThroughFailures`/`permissionRefusals`/`metadataLoads`/
  `metadataPersists`; and the `MetadataSource` call ledger and metadata cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP15` with the directory and
  metadata directory above; scope A and scopeOther; no remote puts, no cache files, and
  `writeThroughs = 0`; metadata source response metadata1 for `(A, ["dir","meta"])` with
  `rendered1 = renderJson metadata1`.
- **When:** MKNOD `"f"` in `["dir"]` with mode `0x81a4`; OPENDIR `["dir"]`, READDIR on that
  handle, FSYNCDIR flags `0`, `1`, `2` on that handle, FSYNCDIR with unknown fh, RELEASEDIR the
  handle, and FSYNCDIR on the released fh; LOOKUP `".metadata.json"` under `["dir","meta"]`,
  OPENDIR `["dir","meta"]` and FSYNCDIR flags `0` on that handle, RELEASEDIR; install
  `.deny .perm` at `["dir"]` and OPENDIR `["dir"]` as scope A, restore `.mode`, then OPENDIR
  `["dir"]` as scopeOther; inspect ledgers, records, cache files, and stats throughout.
- **Then:** MKNOD replies `.entry` with a nonzero node, performs exactly one empty-byte `put`
  `(A, ["dir","f"], [])`, leaves the remote record and a regular cache file at
  `cachePath? config A ["dir","f"]` empty, leaves no temporary cache file, increments
  `writeThroughs` by `1`, and makes no metadata source call. OPENDIR returns a directory handle
  (`backingId = 0`); READDIR on that handle includes `"f"` and `".metadata.json"`; FSYNCDIR
  flags `0` and `1` reply `.ok .empty`, flags `2` reply `.inval`, unknown fh replies `.badf`,
  and FSYNCDIR after RELEASEDIR replies `.badf`; all FSYNCDIR requests perform no put, delete,
  or move, change no cache file, make no metadata source call, and leave `writeThroughs`,
  `metadataLoads`, `metadataPersists`, and `permissionRefusals` unchanged. LOOKUP
  `".metadata.json"` under `["dir","meta"]` returns a nonzero metadata node, records one source
  call `(A, ["dir","meta"])`, sets `metadataLoads = 1` and `metadataPersists = 1`, and writes
  `rendered1` to the metadata cache file; OPENDIR `["dir","meta"]` and FSYNCDIR flags `0`
  reply `.ok .empty` and leave the metadata source ledger, `metadataLoads`/`metadataPersists`,
  the metadata cache bytes, remote ledgers, and cache file set unchanged. Under `.deny .perm`
  at `["dir"]`, scope A's OPENDIR returns `.error .perm`, increments `permissionRefusals` by
  `1`, and performs no remote, cache, metadata, or `writeThroughs` work; after restoring
  `.mode`, scopeOther's OPENDIR returns `.error .acces`, increments `permissionRefusals` by
  `1`, and performs no remote, cache, metadata, or `writeThroughs` work.
- **Why:** FSYNCDIR must compose with open directory handles and metadata state while the
  paired MKNOD setup exposes the write-through composition and all read-side and denial
  controls remain isolated.

### WP16

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with writable directory `["dir"]` (mode `0x1ed`, uid/gid `1000`, policy
  `.mode`), a scripted fake metadata response for `(A, ["dir"])` changing from metadata1
  `{ version := 1, entries := [("a","1")] }` to metadata2 `{ version := 2, entries :=
  [("b","2"),("c","3")] }`, the in-memory fake remote and metadata sources, and the temporary
  cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP16`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.mknod`, `symlink`, `link`,
  `lookup`, `opendir`, `readdir`, `readdirplus`, and `releasedir`; `Fuse.Reply.readdirplus`
  `DirentPlus` records (`entry : EntryOut`, `ino`, `off`, `direntType`, `name`); `RemoteStorage`
  ledgers, records, and cache files; `Stats.writeThroughs`/`metadataLoads`/`metadataPersists`;
  and the metadata source ledger and metadata cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP16` with the writable
  directory; metadata1 and metadata2 with byte renderings `rendered1` and `rendered2`; no
  remote puts, no cache files, `writeThroughs = 0`, and no metadata source calls.
- **When:** MKNOD `"reg"` mode `0x81a4`, SYMLINK `"ln"` to `"t"`, and LINK `"peer"` to `reg`;
  OPENDIR `["dir"]` before any metadata resolution and READDIRPLUS on that handle; LOOKUP
  `".metadata.json"` under `["dir"]`, then a new OPENDIR + READDIRPLUS + READDIR on that
  handle; update the fake metadata response to metadata2 and call `Service.putMetadata A
  ["dir"] metadata2`, READDIRPLUS on the old handle, RELEASEDIR the old handle, and a new
  OPENDIR + READDIRPLUS; then packing/error controls (buffer size `1`, large buffer, offset
  cookie `1`, unknown handle, RELEASEDIR then READDIRPLUS, RELEASEDIR unknown fh, OPENDIR on
  the regular file) and read-side state snapshots.
- **Then:** MKNOD puts exactly one empty-byte `(A, ["dir","reg"], [])`, writes a regular empty
  cache file, and increments `writeThroughs` by `1`; SYMLINK puts exactly one
  `(A, ["dir","ln"], ["t"])`, writes a regular `"t"` cache file, and increments `writeThroughs`
  by `1`; LINK replies with the shared node identifier and `nlink = 2`, puts exactly one new
  `(A, ["dir","peer"], [])` (no extra put for `"reg"`), writes a regular empty `"peer"` cache
  file, and increments `writeThroughs` by `1`; all three make no metadata source call. Before
  metadata resolution, READDIRPLUS on the OPENDIR handle returns DirentPlus records for
  `".metadata.json"`, `"ln"`, `"peer"`, and `"reg"` in name order: `".metadata.json"` has
  dirent type `8`, a nonzero child nodeid, and placeholder attributes with `size = 0`, zero
  permission bits in `mode` with virtual type bits (`0x8000`), `uid = 0`, and `gid = 0`;
  `"ln"` has dirent type `10`, mode `0xA1FF` (`S_IFLNK` + `0o777`), and size `1`; `"peer"`
  and `"reg"` share the same nonzero child nodeid and both carry `nlink = 2`; `"reg"` has
  empty size `0` and mode `0x81a4`; no metadata source call occurs during OPENDIR or
  READDIRPLUS. LOOKUP `".metadata.json"` records one source call `(A, ["dir"])`, sets
  `metadataLoads = 1` and `metadataPersists = 1`, and writes `rendered1` to the metadata cache
  file; a new OPENDIR + READDIRPLUS includes `".metadata.json"` with size `rendered1.size`,
  mode `0x8124`, `nlink = 1`, uid/gid `1000`, and `mtime = metadata1.version`, and READDIR on
  the same handle lists the same name generation with dirent type `8`. After updating to
  metadata2 and `putMetadata`, the metadata cache file is absent, READDIRPLUS on the old
  handle still returns the pinned metadata1 attributes with no source call, mutation, or cache
  change, and a new OPENDIR + READDIRPLUS observes metadata2 attributes with size
  `rendered2.size` and `mtime = metadata2.version` without a source load. A buffer too small
  for the first record replies `.readdirplus []`; a large buffer returns the four records in
  order with offsets `1` through `4`; offset `1` returns the last three records with offsets
  `2` through `4`; unknown fh and the released handle return `.badf`; RELEASEDIR of an unknown
  fh returns `.ok .empty`; OPENDIR on the regular file returns `.notdir`; every READDIR/
  READDIRPLUS control performs no put, delete, move, cache-file change, metadata source call,
  or `writeThroughs`/`metadataLoads`/`metadataPersists` change beyond the explicit setup.
- **Why:** READDIRPLUS must compose pinned directory streams with the virtual metadata entry,
  symlink and hard-link attributes, and write-through reconciliation without any read-side
  mutation or metadata-source side effect.

### WP17

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with writable directory `["ls"]` (mode `0x1ed`, uid/gid `1000`, policy
  `.mode`), writable virtual files `["ls","f"]` seeded `[1,2,3,4,5]`, `["ls","src"]` seeded
  `[1,2,3,4,5]`, and `["ls","dst"]` seeded `[0,0,0]` (all mode `0x1a4`, uid/gid `1000`,
  policy `.mode`), metadata directory `["ls","meta"]` (mode `0x1ed`, uid/gid `1000`, policy
  `.mode`) with a fake metadata response metadata1 `{ version := 1, entries := [("k","m")] }`,
  a backing entry `["ls","b"]` (`backingId = 9`, size `1`, mode `0x1a4`, uid/gid `1000`,
  policy `.mode`) seeded with fake remote bytes `[42]`, the in-memory fake remote and metadata
  sources, and the temporary cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP17`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.open`, `read`, `write`,
  `fallocate`, `copyFileRange`, `lookup`, and `lseek`; `Fuse.LseekIn` (`fh`, `offset` UInt64
  interpreted signed, `whence`, `padding`) and `Reply.lseek { offset }`; `RemoteStorage`
  ledgers, records, and cache files; `Stats.writeThroughs`/`metadataLoads`/`metadataPersists`;
  and the metadata source ledger and metadata cache file.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP17` with the directory,
  virtual files, backing entry, and metadata directory above; read-open snapshot handles for
  `f` and `dst` opened before mutation; write-intent handles for `f` and `dst`; a read-open
  snapshot handle for `src`; metadata1 and `rendered1 = renderJson metadata1`; no remote puts,
  no cache files for the virtual files, `writeThroughs = 0`, and no metadata source calls.
- **When:** FALLOCATE allocate mode `0` at offset `5`, length `2` on `f`; COPY_FILE_RANGE from
  `src` offset `1` into `dst` offset `1` length `3` flags `0`; LSEEK on the live writable `f`
  handle for SEEK_SET, SEEK_CUR, SEEK_END (zero, positive, negative, negative-result, and
  overflow), SEEK_DATA (before size, at size, past size), SEEK_HOLE (at, before, after size),
  invalid whence, negative supplied offsets, and unknown fh; LSEEK on the pinned read handles
  of `f` and `dst`; LOOKUP `".metadata.json"` under `["ls","meta"]`, OPEN flags `0` to pin the
  metadata handle, and LSEEK on it; read-open backing `["ls","b"]` and LSEEK on that handle;
  inspect all ledgers, cache files, metadata state, and stats around the LSEEK battery.
- **Then:** FALLOCATE returns `.ok .empty`, extends `f` to `[1,2,3,4,5,0,0]`, records exactly
  one `put` `(A, ["ls","f"], [1,2,3,4,5,0,0])`, writes the regular cache file with those bytes,
  leaves no temporary file, increments `writeThroughs` by `1`, and makes no metadata source
  call. COPY replies `.write { size := 3, padding := 0 }`, leaves `dst` as `[0,2,3,4]`, records
  exactly one `put` `(A, ["ls","dst"], [0,2,3,4])`, writes the regular cache file with those
  bytes, leaves no temporary file, increments `writeThroughs` by `1`, records no put or cache
  file for `src`, and makes no metadata source call. On the live writable handle of size `7`,
  LSEEK SEEK_SET `0` returns `0`, SEEK_CUR `3` returns `3` without a per-handle cursor,
  SEEK_END `0` returns `7`, SEEK_END `2` returns `9`, SEEK_END two's-complement `-2` returns
  `5`, SEEK_END `-8` returns `.inval`, SEEK_END `Int64` max returns `.overflow`, SEEK_DATA
  before size returns the supplied offset, SEEK_DATA at and past size return `.nodata`,
  SEEK_HOLE at or before size returns `7`, SEEK_HOLE past size returns `.nodata`, invalid
  whence `5` returns `.inval`, negative supplied offsets for SET/CUR/DATA/HOLE return `.inval`,
  and unknown fh returns `.badf`. The pinned read handle of `f` returns SEEK_END `5` while the
  live writable handle returns `7`; the pinned read handle of `dst` returns SEEK_END `3` while
  the live writable handle returns `4`. LOOKUP calls the metadata source once, sets
  `metadataLoads = 1` and `metadataPersists = 1`, and writes `rendered1`; OPEN flags `0`
  returns a snapshot handle with `backingId = 0`, reloads the source (`metadataLoads = 2`,
  `metadataPersists = 1`), and keeps `rendered1`; LSEEK on that handle returns
  `rendered1.size` for SEEK_END `0` and SEEK_HOLE `0`, `.nodata` for SEEK_DATA at or past EOF,
  and the supplied offsets for SEEK_SET/CUR. Read-open of backing `["ls","b"]` returns a
  passthrough handle with `backingId = 9`, and LSEEK on it returns `.nosys`. LSEEK itself
  performs no remote put, delete, or move, changes no cache file or metadata cache bytes, makes
  no metadata source call, and leaves every `Stats` field unchanged.
- **Why:** LSEEK must report the right snapshot, live, metadata, and passthrough sizes and
  errors while the paired FALLOCATE/COPY mutations expose write-through composition and every
  seek remains read-only.

### WP18

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`), with writable directory `["st"]` and metadata directory `["st","meta"]`
  (both mode `0x1ed`, uid/gid `1000`, policy `.mode`), writable virtual files `["st","f"]`
  seeded `[1,2,3,4,5]`, `["st","src"]` seeded `[1,2,3,4,5]`, `["st","dst"]` seeded `[0,0,0]`,
  and `["st","reg"]` seeded `[10,20,30,40,50]` (all mode `0x1a4`, uid/gid `1000`, policy
  `.mode`), a scripted fake metadata response for `(A, ["st","meta"])` changing from metadata1
  `{ version := 1, entries := [("a","1")] }` to metadata2 `{ version := 2, entries :=
  [("b","2"),("c","3")] }`, the in-memory fake remote and metadata sources, and the temporary
  cache root supplied by `WRITABLE_PROJECTION_CACHE_ROOT/WP18`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.lookup`, `statx`, `open`,
  `fallocate`, `copyFileRange`, `link`, and `symlink`; `Fuse.StatxIn` (`getattrFlags`, `fh`,
  ...) and `Reply.statx` (`mask`, `blksize`, `nlink`, `uid`, `gid`, `mode`, `ino`, `size`,
  times); the `MetadataSource` call ledger; the metadata cache file under `cachePath?`; and
  `Stats.metadataLoads`/`metadataPersists`/`permissionRefusals`/`writeThroughs`.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP18` with the entries above;
  LINK `"peer"` to `reg` and SYMLINK `"ln"` to `"t"`; write-intent open of `f` followed by
  FALLOCATE allocate at offset `5` length `2` (live size `7`); read-open `src` and write-intent
  open `dst` followed by COPY of `src` offset `1` into `dst` offset `1` length `3` (live size
  `4`); metadata1, metadata2, and their byte renderings `rendered1` and `rendered2`.
- **When:** LOOKUP `".metadata.json"` under `["st","meta"]`; update the fake source to
  metadata2 and call `Service.putMetadata A ["st","meta"] metadata2`; STATX on the metadata
  node with flags `0`; install `.deny .perm` at `metadataStoragePath ["st","meta"]` and STATX
  the metadata node; restore `.mode`; STATX an unbound nodeid; STATX `f`, `dst`, `reg`, `peer`,
  and `ln`; validation controls with `getattrFlags = 2`, `FUSE_GETATTR_FH` with unknown fh,
  `FUSE_GETATTR_FH` with a handle belonging to a different node, matching fh, and an unknown
  nodeid; inspect ledgers, cache files, metadata state, and stats throughout.
- **Then:** metadata LOOKUP binds a nonzero node, calls the source once `(A, ["st","meta"])`,
  sets `metadataLoads = 1` and `metadataPersists = 1`, and writes `rendered1`; `putMetadata`
  removes the metadata cache file. STATX on the metadata node replies `.ok (.statx ...)` with
  `size = rendered2.size`, `mode = 0x8124`, `nlink = 1`, uid/gid `1000`, `mtime.sec =
  metadata2.version`, and `ino` equal to the metadata nodeid; it makes one fresh source call
  `(A, ["st","meta"])`, sets `metadataLoads = 2` and `metadataPersists = 2`, rewrites the
  metadata cache file to exact `rendered2`, and performs no remote put, delete, or move and no
  other cache-file change. Under `.deny .perm`, STATX returns `.error .perm`, increments
  `permissionRefusals` by `1`, changes no other `Stats` field, makes no source call, writes no
  metadata cache file, and leaves remote and cache state unchanged; `.mode` is restored after.
  STATX on an unbound nodeid returns `.error .noent` with no source call or state change.
  STATX on `f` reports live size `7`, on `dst` live size `4`, on `reg` and `peer` the shared
  `ino` with `nlink = 2`, on `ln` mode `0xA1FF` and target size `1`, each with mode `0x81a4`
  for regular nodes and uid/gid `1000`; statx on regular nodes makes no metadata source call
  and no byte write-through, leaving remote, cache, metadata, and stats unchanged. Validation
  controls return `.inval` for `getattrFlags = 2`, `.badf` for unknown fh, `.inval` for a fh
  bound to a different node, the same `.statx` reply for a matching fh as for flags `0`, and
  `.noent` for an unknown nodeid, all without remote, cache, metadata, or stats change.
- **Why:** STATX must follow the synthetic `.metadata.json` metadata flow and policy precheck
  while reporting extended node attributes and keeping every validation and attribute query
  free of writes.

### WP19

- **Actor:** a fake kernel driving `Service.handleRequestAsync` as scope A (`{ uid := 1000,
  gid := 1000 }`) and scopeOther (`{ uid := 2000, gid := 3000 }`), with writable directory
  `["prom"]` (mode `0x1ed`, uid/gid `1000`, policy `.mode`), backing entry `["prom","bfile"]`
  (`backingId = 7`, size `4`, mode `0x1a4`, uid/gid `1000`, policy `.mode`,
  `xattrs := [(user.k, "v")]`, `linkGroup := some 77`) and companion backing entry
  `["prom","peer"]` (`backingId = 8`, size `4`, mode `0x1a4`, uid/gid `1000`, policy `.mode`,
  `xattrs := []`, `linkGroup := some 77`), both seeded with fake remote bytes `[1,2,3,4]`;
  additional backing entries `["prom","bdeny"]` (`backingId = 9`, size `4`, mode `0x1a4`,
  uid/gid `1000`, policy `.mode`, later overridden `.deny .perm`) and `["prom","bmode"]`
  (`backingId = 10`, size `4`, mode `0x1a4`, uid/gid `1000`, policy `.mode`), both seeded
  `[1,2,3,4]`; writable directory `["iso"]` (mode `0x1ed`, uid/gid `1000`, policy `.mode`)
  with writable virtual files `["iso","f"]` seeded `[1,2,3,4]` and `["iso","src"]` seeded
  `[5,6,7]` (mode `0x1a4`, uid/gid `1000`, policy `.mode`); metadata directory `["iso","meta"]`
  (mode `0x1ed`, uid/gid `1000`, policy `.mode`) with fake metadata response metadata1
  `{ version := 1, entries := [("k", "m")] }`; writable policy-denial directory `["deny"]`
  (mode `0x1ed`, uid/gid `1000`, policy `.mode`); writable mode-denial directory `["priv"]`
  (mode `0x1c0`, uid/gid `1000`, policy `.mode`); the existing in-memory fake remote and
  metadata sources; and the temporary cache root supplied by
  `WRITABLE_PROJECTION_CACHE_ROOT/WP19`.
- **Boundary:** `Service.handleRequestAsync`; `Fuse.RequestBody.open` (write-intent promotion
  and read snapshots), `getxattr`/`listxattr`/`setxattr`/`removexattr`, `write`,
  `symlink`/`readlink`, `link`, `mknod`, `fallocate`, `copyFileRange`, `fsyncdir`,
  `readdirplus`, `lseek`, `statx`, `lookup`, `unlink`/`rmdir`/`rename`, and the closed-gate
  path; `RemoteStorage` ledgers and records; persistent cache files under `cachePath?`; all
  `Stats` fields; the `MetadataSource` ledger and metadata cache file under
  `metadataStoragePath`; and reply types.
- **Given:** a fresh Service over `WRITABLE_PROJECTION_CACHE_ROOT/WP19` with the entries above;
  owner-write `["iso","f"]` and snapshot handles for `["iso","src"]`; metadata1, its rendering
  `rendered1 = Provider.Metadata.renderJson metadata1`, and its cache path
  `cachePath? config A (metadataStoragePath ["iso","meta"])`; no remote put, delete, or move
  calls; no cache files; `writeThroughs = 0`; and no metadata source calls.
- **When:** write-intent OPEN `["prom","bfile"]`; GETXATTR `user.k` on the promoted node;
  SETXATTR `user.g = "gv"` on the promoted node; GETXATTR `user.g` on `["prom","peer"]`; WRITE
  `[9,9,9,9]` at offset `0` through the promoted handle; write-intent OPEN `["prom","bdeny"]`
  under `.deny .perm` and `["prom","bmode"]` as scopeOther; SYMLINK, LINK, and MKNOD under
  `["deny"]` under `.deny .perm` and under `["priv"]` as scopeOther with LOOKUP checks; SETXATTR
  `user.keep = "kv"` on `["iso","f"]`, then SETXATTR/REMOVEXATTR/FALLOCATE/COPY destination on
  `["iso","f"]` under `.deny .perm` and under mode denial as scopeOther, followed by GETXATTR
  checks after restoring `.mode`; LOOKUP `".metadata.json"` under `["iso","meta"]` and
  read-intent OPEN of the metadata node; write-intent OPEN of the metadata node; SETXATTR,
  REMOVEXATTR, SYMLINK/LINK/MKNOD named `".metadata.json"` under `["iso"]`, UNLINK/RMDIR/RENAME
  of `".metadata.json"` under `["iso","meta"]`, GETXATTR/LISTXATTR/READLINK on the metadata node,
  FALLOCATE on the metadata snapshot handle, and COPY with the metadata snapshot handle as
  destination; representative extended requests against a separate closed service; inspect all
  ledgers, cache files, metadata state, and stats throughout.
- **Then:** write-intent OPEN `["prom","bfile"]` returns a writable handle (`backingId = 0`),
  fetches exactly once `(A, ["prom","bfile"], 4)`, persists a regular cache file with exact
  bytes `[1,2,3,4]`, performs no put, leaves `writeThroughs = 0`, and makes no metadata source
  call; GETXATTR `user.k` on the promoted node returns exact `"v"`; SETXATTR `user.g = "gv"`
  returns `.empty` and GETXATTR `user.g` on the companion `peer` returns `"gv"`; the xattr
  operations perform no additional fetch, put, cache-file, metadata-source, or stats change.
  WRITE `[9,9,9,9]` at offset `0` through the promoted handle replies
  `.write { size := 4, padding := 0 }`; the shared link group changes both `["prom","bfile"]`
  and `["prom","peer"]`, so exactly two puts occur with written bytes once for each path, both
  remote records and both regular cache files contain written bytes, no temporary file remains,
  `writeThroughs` increases by `2`, and no other stats field changes. Under `.deny .perm`
  promotion returns `.perm` and under mode denial as scopeOther returns `.acces`, incrementing
  `permissionRefusals` by `2` and changing no other stats field, with no fetch, put, cache file,
  or metadata call and no backing cache file; `.mode` is restored. Under parent `.deny .perm`,
  SYMLINK, LINK, and MKNOD each return `.perm` with `permissionRefusals` +`3` and no other
  change, and LOOKUP of each new name returns `.noent`; under parent mode denial as scopeOther
  on mode `0o700` the same three return `.acces` with `permissionRefusals` +`3` and identical
  isolation. Successful SETXATTR `user.keep = "kv"` returns `.empty` and leaves stats, remote
  calls, cache files, and metadata calls unchanged. Under target `.deny .perm` at `["iso","f"]`,
  SETXATTR, REMOVEXATTR, FALLOCATE, and COPY destination each return `.perm` with
  `permissionRefusals` +`4` and no other stats change, no fetch/put/delete/move, no cache or
  metadata change, and content remains `[1,2,3,4]`; after restoring `.mode`, GETXATTR `user.keep`
  returns `"kv"`, GETXATTR `user.extra` returns `.nodata`, and stats are unchanged; under mode
  denial as scopeOther on mode `0o644` the same four return `.acces` with `permissionRefusals`
  +`4`, identical isolation, and unchanged content. LOOKUP `".metadata.json"` binds a nonzero
  node, calls the source once `(A, ["iso","meta"])`, increments `metadataLoads` and
  `metadataPersists` by `1`, and writes a regular cache file with exact `rendered1`;
  read-intent OPEN of the metadata node returns a snapshot handle, reloads the source once,
  increments only `metadataLoads` by `1`, and leaves metadata cache bytes unchanged.
  Write-intent OPEN of the metadata node returns `.rofs`, increments only `metadataRefusals`
  by `1`, and makes no source call or cache-file change. The refusal matrix returns `.rofs`
  for SETXATTR and REMOVEXATTR on the metadata node, `.exist` for SYMLINK, LINK, and MKNOD
  named `".metadata.json"`, `.rofs` for UNLINK, RMDIR, and RENAME of `".metadata.json"`,
  `.nodata` for GETXATTR metadata, `.xattrSize { size := 0 }` for LISTXATTR metadata size `0`
  and empty `.data` for nonzero size, `.inval` for READLINK metadata, `.badf` for FALLOCATE on
  the metadata snapshot handle, and `.badf` for COPY with the metadata snapshot handle as
  destination; it increments `permissionRefusals` by `5` and changes no other stats field,
  leaves `metadataLoads`/`metadataPersists` at baseline, makes no metadata source call, leaves
  metadata cache bytes unchanged, and performs no remote fetch/put/delete/move or cache-file
  change. On the separate closed service, SYMLINK, LINK, MKNOD, SETXATTR, REMOVEXATTR,
  FALLOCATE, COPY_FILE_RANGE, FSYNCDIR, READDIRPLUS, LSEEK, and STATX each return `.error .io`,
  with empty remote and metadata ledgers, no cache files, and every `Stats` field zero. After
  all cases, no `.~tmp` file remains under the WP19 root; final stats are `fetches = 1`,
  `cacheHits = 0`, `fetchFailures = 0`, `writeThroughs = 2`, `writeThroughFailures = 0`,
  `metadataLoads = 2`, `metadataPersists = 1`, `invalidations = 3`, `permissionRefusals = 21`,
  and `metadataRefusals = 1`; final remote fetch calls are exactly the promotion fetch, put
  call count is `2` with one call for each of `["prom","bfile"]` and `["prom","peer"]`, delete
  and move calls are empty, metadata source calls are exactly the lookup and snapshot open,
  and the cache file set is exactly the bfile, peer, and metadata cache files.
- **Why:** a write-intent promotion must preserve extended entry fields so xattrs and hard-link
  group propagation survive the shadow installation, while permission refusals, metadata
  refusals, closed-gate requests, and final counters stay isolated from remote, cache,
  metadata, and model state.
