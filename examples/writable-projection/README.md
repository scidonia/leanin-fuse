# `writable-projection`

A consumer reference example that composes the public `Fuse` library (`Fuse.Provider`,
`Fuse.Mem`, `Fuse.Projection`) with LeanIn v0.34.0 blocking, runtime, task, and sync primitives
into a user-scoped writable cached projection. It adds a persistent per-user cache, a virtual
`.metadata.json` per directory, fresh per-open permission evaluation, and a `RemoteStorage`
write-through flow, and it composes the extended operation surface — `SYMLINK`/`READLINK`, hard
links (`LINK`), `MKNOD`, per-node xattrs, `FALLOCATE`, `COPY_FILE_RANGE`, `FSYNCDIR`,
`READDIRPLUS`, `LSEEK`, and `STATX` — over those public primitives without changing `Fuse/`,
`packages/`, `tests/example/`, or `examples/cached-projection/`; the library itself carries the
extended-operation model and provider primitives, and this example adds no cache, download,
metadata, permission, extended-operation, or write-through backend API to the library.

## Package layout

- `lakefile.lean`, `lean-toolchain`, `lake-manifest.json` — package `«writable-projection»`;
  requires `leanin` at `v0.34.0` and `fuse` from `../..`; default library `WritableProjection`
  and non-default executable `writable-projection-check` rooted at `../../tests/writable-example`.
- `WritableProjection.lean` — root module importing the four submodules.
- `WritableProjection/Types.lean` — `Config`, cache layout/encoding, injected `RemoteStorage` and
  `MetadataSource`, `Stats`, and `ServiceError`/error mapping.
- `WritableProjection/Locks.lean` — `KeyedLocks`, `CacheAdmin`, and `withTaskLock`.
- `WritableProjection/Files.lean` — blocking cache file operations through `Runtime.spawnBlockingE`:
  atomic `<path>.~tmp` writes, symlink-safe regular-file checks, cache file/tree removal, scope
  tree removal, and cache-path moves for rename write-through.
- `WritableProjection/Service.lean` — composed `Service` over `Fuse.Mem.State`.

## Design

### User-scoped cache layout

`Config` carries `cacheRoot` and `blockingWorkers`. The cache root contains a `users` directory;
one user scope owns `<cacheRoot>/users/<decimal uid>/<decimal gid>/`. Storage path components are
appended below that scope directory, with every UTF-8 byte outside `[A-Za-z0-9._-]` percent-encoded
in uppercase (`percentEncodeComponent`). The encoding is injective and slash-free, so a storage
path cannot escape its scope directory or collide with another path or scope. Non-normal paths and
the root path have no cache file. `.metadata.json` is unchanged by the encoding.

Cache writes create parent directories, write `<path>.~tmp` in the same directory, rename it
atomically over the final path, and remove the temporary file on failure. File checks use
`symlinkMetadata` and accept only regular files; a directory or symbolic link at a cache file path
is an `EIO` error rather than a followed target.

### Request order

Every decoded request handled by `Service.handleRequestAsync` follows this order:

1. **Closed gate.** A request to a closed service returns `EIO` before any cache, remote, metadata,
   or counter work. `Service.close` is idempotent and shuts down and waits for the blocking pool.
2. **Metadata-target resolution for `.metadata.json`.** For a target resolving to a directory's
   synthetic metadata file, a write-intent `.open` or `.opendir` is refused `EROFS` before metadata
   work (`metadataRefusals`). Otherwise a policy override at the metadata storage path with
   `.deny` is checked (`permissionRefusals` on denial; `.mode` has no `STATX` authorization),
   `MetadataSource.load` is called freshly, the metadata is rendered with
   `Provider.Metadata.renderJson` and persisted under the scope cache when missing or different,
   and the model cache marker is updated. `GETATTR` and `STATX` on a bound `.metadata.json` node
   follow this flow; other extended read-side operations (`READLINK`, xattr reads, `LSEEK`,
   `FSYNCDIR`, `READDIRPLUS`) keep using the bound node and existing snapshot without loading the
   metadata source. A read open pins the rendered virtual content as an immutable snapshot; later
   metadata updates are visible to new opens while old handles keep their snapshot. `READDIR` and
   `READDIRPLUS` list `.metadata.json` as a virtual entry.
3. **Write-intent promotion on a backing path.** A write-intent `.open` whose target is a backing
   entry is authorized freshly against its effective policy and mode bits before any fetch. On
   grant, the backing path is downloaded and cached if needed, and a writable virtual shadow entry
   carrying the fetched bytes is installed, preserving the backing entry's path, attributes,
   `symlinkTarget`, `xattrs`, and `linkGroup` in addition to its default policy; policy overrides
   still apply. Delegation then opens it through the public `Fuse.Mem` writable-virtual path.
4. **Read open and miss handling.** A read open resolves policy freshly through
   `Fuse.Mem.openPath`, fetches only on a cache miss or invalid persistent file, verifies the
   declared size, and atomically persists the per-user cache file. A denied open performs no fetch
   or cache write and increments `permissionRefusals`.
5. **Delegation.** All other operations, and the write-intent open after promotion, are delegated
   to `Fuse.Mem.handleRequest` under the service state mutex.
6. **Write-through reconciliation (content-only classifier).** After a successful mutating
   request, including `SYMLINK`, `LINK`, `MKNOD`, `SETXATTR`, `REMOVEXATTR`, `FALLOCATE`, and
   `COPY_FILE_RANGE`, the pre- and post-request effective provider entries are compared by a
   content projection: regular virtual file bytes, symlink target bytes tagged as a distinct
   content kind, or no content payload (directories, backing entries). An added content-bearing
   path and a changed path whose content tag or bytes changed call `RemoteStorage.put` with those
   bytes, perform an atomic regular cache-file write, update the cache marker, and increment
   `writeThroughs`. A symlink's payload is its raw target bytes written as regular cache-file
   bytes, never a symbolic link; a hard-link content mutation puts each changed group path to its
   own key and cache file; metadata-only changes (`nlink`, `ctime`, xattrs, `linkGroup`,
   timestamps including a timestamp-only `SETATTR`, policy, and writability) perform no byte put,
   no cache rewrite, and no `writeThroughs` increment. Removed files call `RemoteStorage.delete`
   and remove the persistent cache file; removed directories remove their persistent cache tree.
   `RENAME`/`RENAME2` call `RemoteStorage.move` for each moved file and move or remove the
   persistent cache files and metadata cache files for the moved subtree. Any remote or cache
   failure increments `writeThroughFailures` and returns its typed error; the model change is
   already applied, as described in the library gaps below.

Request headers supply both the `UserScope` used for cache and remote keys and the `Credential`
used for authorization. `FLUSH` and `FSYNC` delegate to `Fuse.Mem` (no-op success on open handles,
invalid fsync flags refused). All timestamps come from `Fuse.Mem`'s deterministic logical clock; no
wall-clock or monotonic clock is read.

### Extended-operation composition

All fourteen extended operations delegate their state change and error semantics to `Fuse.Mem` and add
only example-level composition through the same write-through classifier, metadata target flow,
and fresh per-open/per-operation policy accounting. Read-side extended operations
(`READLINK`, xattr reads, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, `STATX` on regular nodes) never
write through or rewrite cache files; extended mutations are reconciled only when content bytes
changed.

- **`SYMLINK` / `READLINK`.** `SYMLINK` creates a non-writable virtual symlink entry carrying the
  target bytes; its added path is written through as raw target bytes to `RemoteStorage.put` and
  a regular cache file, incrementing `writeThroughs`. `READLINK` returns the target bytes from the
  model with no fetch, cache write, metadata load, or counter change. Opens on a symlink deny
  `.loop`. A refused creation (parent policy/mode/writability, empty or overlong target, existing
  or `.metadata.json` name) leaves model, remote, cache, metadata source, and stats (other than
  `permissionRefusals`) untouched; `UNLINK`/`RENAME`/`RENAME2` use the existing file
  delete/move reconciliation on the target bytes.
- **`LINK` (hard links).** `LINK` adds a path sharing the source's node, `linkGroup` content,
  attributes, xattrs, symlink target, and policy; the new path is added content-bearing and puts
  the shared content bytes (or symlink target bytes) to its own key and cache file with
  `writeThroughs` +1, while untouched group paths whose only change is `nlink`/`ctime` are not
  rewritten. A later content mutation (`WRITE`, truncating `SETATTR`, `FALLOCATE`,
  `COPY_FILE_RANGE` destination) updates every changed group path once; xattr changes update the
  group without a byte write-through. `UNLINK` deletes only that path's key and cache file;
  `RENAME` moves that path's key and cache file. Refused links (directory or synthetic source,
  existing or `.metadata.json` name, parent denial) mutate nothing. The public
  `Fuse.Provider.setAliasGroup` helper declaratively sets or replaces a group's member list from
  logical paths: every member is validated before mutation (non-normal `.inval`, synthetic
  `.metadata.json` `.rofs`, missing `.noent`, directories `.isdir`), duplicate storage paths
  deduplicate in declaration order, the first member is canonical, stale prior effective group
  members are cleared to `linkGroup := none` and `nlink := 1`, an empty list clears the group, and
  affected cache entries are dropped across scopes; membership is leaf-only and directories are
  never group members, and clearing the last alias returns `linkGroup` to `none` and `nlink` to
  `1`. On read-only projected entries, `LINK`, `UNLINK`, `RENAME`/`RENAME2`, and write-intent
  requests keep their `EROFS`/policy refusals unchanged.
- **`MKNOD`.** `MKNOD` creates a writable empty regular virtual entry and returns `.entry`. The
  added path puts empty bytes, writes an empty regular cache file, and increments `writeThroughs`
  by one. Unsupported special type bits, duplicate or `.metadata.json` names, invalid names, and
  parent policy/writability refusals mutate nothing and perform no remote, cache, or metadata
  work.
- **`SETXATTR` / `GETXATTR` / `LISTXATTR` / `REMOVEXATTR`.** Xattr changes are per effective entry
  and synchronize across hard-link group paths through `Fuse.Mem`; they are metadata-only for the
  example, so `SETXATTR`/`REMOVEXATTR` perform no byte put, no cache rewrite, and no
  `writeThroughs` change (including when coupled with a timestamp-only `SETATTR`). Reads, size
  probes, `ERANGE`, `ENODATA`, and empty lists come from the bound node or snapshot with no remote,
  cache, or metadata-source work. Promotion of a backing entry preserves its xattrs so they remain
  readable after promotion. On a `.metadata.json` node, xattr reads return `ENODATA`/an empty list,
  while `SETXATTR`/`REMOVEXATTR` refuse `EROFS` and count toward `permissionRefusals` with no
  metadata source, cache, or remote change.
- **`FALLOCATE`.** `FALLOCATE` mutates a live writable virtual handle (and its link group) through
  `Fuse.Mem`. When content bytes change, each changed path is put with the updated bytes, an
  atomic cache file, and `writeThroughs` per path. No-op modes (zero length, keep-size no-ops,
  in-range no-ops), refusals (`EBADF`, `ENOSYS`, `EROFS`, `EINVAL`, `EOPNOTSUPP`, policy/mode
  denial), and overflow (`EFBIG`) leave remote, cache, model, and counters (other than
  `permissionRefusals`) untouched. A backing read handle is passthrough (`ENOSYS`) and requires
  write-intent promotion; a `.metadata.json` snapshot handle is refused `EBADF` with no metadata,
  cache, or remote work.
- **`COPY_FILE_RANGE`.** The destination is a writable virtual handle (updating its hard-link
  group); the source may be a pinned virtual or `.metadata.json` snapshot handle or a live
  writable handle. The reply carries the copied size. Changed destination paths are put with the
  updated bytes and cache files (`writeThroughs` per path); the source path is never written
  through, zero-byte copies perform no put, and copying from a metadata snapshot adds no metadata
  source call. Refusals (`EINVAL`, `EBADF`, `ENOSYS`, `EROFS`, policy/mode denial, `EFBIG`) leave
  remote, cache, model, and counters (other than `permissionRefusals`) untouched; passthrough
  backing handles as source or destination return `ENOSYS`, and a `.metadata.json` destination
  handle returns `EBADF`.
- **`FSYNCDIR`.** Delegates to `Fuse.Mem`: flags `0`/`1` on an open directory handle reply
  `.empty`, invalid flags reply `.inval`, and unknown handles reply `.badf`. No write-through,
  reconciliation, metadata load, cache write, or counter change occurs; directory-open
  authorization is evaluated at `OPENDIR`, not re-evaluated per `FSYNCDIR`.
- **`READDIRPLUS`.** Serves the pinned directory stream from `Fuse.Mem`, including the synthetic
  `.metadata.json` entry (rendered metadata attributes when already resolved for that scope,
  placeholder attributes otherwise), symlinks with dirent type 10, and hard links sharing a child
  node id, with offset and size packing and `EBADF` errors. Directory `OPENDIR` and `READDIRPLUS`
  perform no metadata source load, remote call, cache write, or counter change; opening the
  `.metadata.json` node itself follows the metadata-target flow of step 2 and then returns
  `ENOTDIR`. Existing streams retain their generation while new opens observe metadata updates.
- **`LSEEK`.** Delegates to `Fuse.Mem` over pinned virtual/metadata snapshot sizes or live
  writable content sizes, with `SEEK_SET`/`SEEK_CUR`/`SEEK_END`/`SEEK_DATA`/`SEEK_HOLE` and its
  error table. Passthrough backing handles return `ENOSYS`; there is no per-handle cursor.
  `LSEEK` performs no remote, cache, metadata-source, or counter work and does not re-evaluate
  policy.
- **`STATX`.** Reports bound-node attributes (type bits including symlink, `nlink`,
  `uid`/`gid`/`ino`/`size`, timestamps), live sizes after `FALLOCATE`/`COPY_FILE_RANGE`/truncate,
  and shared attributes for hard-link groups. On a bound `.metadata.json` node it follows the
  metadata-target flow of step 2 (policy override denial, fresh source load, render/persist under
  the cache, and timestamp/counter accounting matching the rendered metadata); an unbound node
  returns `ENOENT` without metadata work. `STATX` performs no content write-through and, apart
  from the metadata-cache persistence of step 2 on `.metadata.json`, writes no cache bytes.

### Invalidation

`Service.invalidate` and `Service.invalidateScope` clear the model cache entries and the
corresponding persistent cache file or scope tree. Model-driven setup operations clear persistent
cache state, bump the cache generation, and count an invalidation when they replace differing model
state or when prior model cache entries exist at the affected path (`putRemap` clears every scope's
cache tree when the model cache is non-empty); a fresh registration preserves existing persistent
files. A cache generation check makes an in-flight download or metadata load retry when it was
invalidated before persistence.

## Public API

- `Config`, `Config.valid`, `Config.usersDir`, `scopeDir`, `percentEncodeComponent`,
  `encodeStoragePath?`, `cachePath?`, `metadataStoragePath`
- `RemoteStorage` (`fetch`, `put`, `delete`, `move`, all keyed by `UserScope × Provider.Path`;
  `put`, `delete`, and `move` operate on content-bearing paths, where a symlink's content is its
  raw target bytes stored as regular cache-file bytes)
- `MetadataSource` (`load`)
- `Stats` (`fetches`, `cacheHits`, `fetchFailures`, `writeThroughs`, `writeThroughFailures`,
  `metadataLoads`, `metadataPersists`, `invalidations`, `permissionRefusals`,
  `metadataRefusals`; `writeThroughs` counts successful content write-throughs — regular or
  symlink add/change, each changed hard-link path, `MKNOD` empty file, `FALLOCATE`/`COPY_FILE_RANGE`
  destination, and file delete/move — and excludes metadata-only xattr/nlink/ctime changes;
  `permissionRefusals` includes delegated extended-operation policy/mode/`EROFS` refusals;
  `metadataRefusals` remains write-intent opens of `.metadata.json` only)
- `ServiceError`, `ServiceError.message`, `ServiceError.toIOError`, `mapIOError`
- `KeyedLocks` (`new`, `mutexFor`, `withLock`), `LockKey`, `CacheAdmin` (`new`, `withLock`,
  `current`, `bump`), `withTaskLock`
- `Files.atomicWrite`, `regularFileSize?`, `readFileBytes?`, `removeCacheFile`,
  `removeCacheFileForScope`, `removeCacheFileAcrossScopes`, `moveCacheFileForScope`,
  `removeCacheTreeForScope`, `removeScopeTree`, `removeAllScopeTrees`
- `Service.new`, `close`, `stats`, `putBaseEntry`, `putShadowEntry`, `putRemap`, `putPolicy`,
  `putMetadata`, `invalidate`, `invalidateScope`, and
  `handleRequestAsync : Service → Fuse.Request → LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply)`

Composition internals (miss resolution, metadata loading/rendering, promotion, and write-through
reconciliation) are private to `WritableProjection.Service`; their effects are observable through
replies, `Stats`, persistent cache files, and `RemoteStorage` calls.

## Fake remote and metadata flow

The check executable injects in-memory fakes implementing `RemoteStorage` and `MetadataSource`.
The fake remote keeps per-`(UserScope, storage path)` records and call ledgers for `fetch`, `put`,
`delete`, and `move` with exact scope, path, target path, declared size, and bytes, and supports
injected per-operation error faults. The fake metadata source keeps per-`(UserScope, directory)`
responses and a call ledger with an optional error fault. Neither fake performs external I/O,
spawns work, or reads a clock.

The check runs under one LeanIn executor with its single carrier set, uses `Std.Mutex` for fake and
service state, and creates no second executor. `Service` runs blocking cache/remote/metadata work on
its own `BlockingPool` through `Runtime.spawnBlockingE`. The persistent cache root is supplied
through `WRITABLE_PROJECTION_CACHE_ROOT`, an absolute existing directory created by `run.sh` with
`mktemp -d` and removed on every exit path.

## Limits and library gaps

1. **No mutation/change notification in `Fuse.Mem`.** `Fuse.Mem.handleRequest` returns the updated
   `State` and reply but no dirty-path or write-intent event, so the example diffs public provider
   entries before and after a mutating request to decide what to write through.
2. **No backing-to-writable promotion primitive.** `Fuse.Mem`/`Fuse.Projection` refuse write-intent
   opens and writes on backing and non-writable entries with `EROFS`; the example installs a
   writable virtual shadow entry after downloading. There is no atomic `promoteBacking` or
   writable-backing representation in the library.
3. **No write-through or cache-reconciliation hook for namespace mutations.** `create`, `mkdir`,
   `unlink`, `rmdir`, `rename`, and `rename2` mutate only in-memory provider entries. The example
   reconciles by diffing entries and chooses a flat keyed remote store (directories are virtual
   prefixes), limiting remote namespace operations to `put`, `delete`, and `move`.
4. **No transactional rollback after model mutation.** `Fuse.Mem.handleRequest` applies a model
   change before returning; if the subsequent remote or cache write fails, the example reports the
   typed error and increments `writeThroughFailures` while the model remains updated. A durable
   transactional store would need a library-level protocol.
5. **No fsync durability semantics.** `flush`/`fsync` in `Fuse.Mem` are observable no-op successes
   on open handles with invalid-flag refusal; there is no durability barrier or deferred dirty-write
   queue. The example writes through eagerly per mutating request.
6. **No service-level record removal and no persistent-file revalidation while a model cache marker
   is live.** `WritableProjection.Service` exposes `putMetadata`/`putPolicy`/`putRemap` but no
   record-removal operations, and `Fuse.Mem` exposes no removal wrappers over
   `Fuse.Provider.removeMetadata`/`removePolicy`/`removeRemap`; a fresh service relies on size
   checks for backing cache files while a live model marker skips re-reading the persistent file.
7. **No persistent-content hash.** Persistent backing files are validated by declared size only;
   written-through files are updated directly, and a fresh service relies on size checks as in the
   read-only example.
8. **No extended-operation change event in `Fuse.Mem`.** Gap 1 applies to extended mutations:
   entries are diffed before and after each mutating request and the example classifies content
   changes against metadata-only changes itself (tagged regular bytes versus symlink target bytes).
9. **No remote/cache representation for symlink, hard-link, or xattr metadata.** `RemoteStorage`
   has only byte `fetch`/`put`/`delete`/`move`. A symlink is represented by its raw target bytes as
   the path's payload and a regular cache file (never an operating-system symbolic link); each
   hard-link path has its own key and cache file sharing the content bytes; xattrs and `linkGroup`
   are model-only with no remote persistence, so a fresh service over a new cache root cannot
   reconstruct them from remote/cache alone.
10. **Promotion remains per-path and non-atomic for link groups.** Gap 2 applies to extended
    nodes: a write-intent open shadows only the opened backing path and preserves its
    `symlinkTarget`, `xattrs`, and `linkGroup`, while other backing paths in a shared link group
    remain individually served as backing entries until each is promoted. An atomic grouped
    promotion would need a library primitive. `Fuse.Provider.setAliasGroup` supplies declarative
    alias-group membership (directory exclusion, `.inval`/`.rofs`/`.noent`/`.isdir` validation,
    stale-member clearing, and cache invalidation) but does not change per-path promotion or
    grant write access to read-only projected entries, whose `LINK`, `UNLINK`, `RENAME`/`RENAME2`,
    and write requests remain `EROFS`/policy refusals.
11. **Read-side extended policy and cursor gaps.** `Fuse.Mem` does not re-evaluate policy/mode
    after open for `READLINK`, `FSYNCDIR`, `LSEEK`, `STATX`, or `READDIRPLUS`; `LSEEK` has no
    per-handle cursor (`SEEK_CUR` returns the supplied offset); and passthrough backing handles
    answer `LSEEK` and `COPY_FILE_RANGE` with `ENOSYS` (promotion makes new opens virtual while
    already-open backing handles remain passthrough).
12. **No durability or xattr/symlink-copy barriers.** Gaps 4 and 5 apply to extended mutations:
    write-through is eager per mutating request with no deferred dirty queue, and `FLUSH`,
    `FSYNC`, and `FSYNCDIR` remain no-op successes on open handles without a durability barrier.
13. **Metadata cache is per-directory rendered JSON, not a general xattr protocol.**
    `MetadataSource` loads one `Provider.Metadata` per `(scope, directory)`; `.metadata.json` stays
    a non-writable synthetic virtual file with no xattrs or link-group state, so extended xattrs
    cannot be persisted through it without a new backend API.
14. **No revalidation change and no added `Fuse` API.** Gaps 6 and 7 remain for cache-file
    revalidation and service-level record removal, and no cache, download, metadata, permission,
    or extended-operation backend API is added to the `Fuse` library.

## Checks

Run from the worktree root inside the dev shell:

```sh
nix develop "path:$PWD" -c bash -c 'cd examples/writable-projection && lake build'
nix develop "path:$PWD" -c bash -c 'cd examples/writable-projection && lake build writable-projection-check'
nix develop "path:$PWD" -c bash tests/writable-example/run.sh
nix develop "path:$PWD" -c bash tests/writable-example/audit.sh
```

`run.sh` builds the package and check target, creates and exports the temporary cache root, runs
`writable-projection-check`, prints `ok`/`FAIL` per step, and fails nonzero on any failure; if
`lake` is not on `PATH` it re-executes through `nix develop "path:<worktree>"`.

`WritableProjectionCheck.lean` runs deterministic groups `WP1`–`WP19`, printing `ok`/`FAIL` per
group and per failing case and exiting nonzero on any failure. On the delivered tree the observed
run is 1489 passing cases: WP1 26, WP2 32, WP3 52, WP4 79, WP5 33, WP6 38, WP7 92, WP8 32,
WP9 62, WP10 107, WP11 42, WP12 108, WP13 157, WP14 136, WP15 57, WP16 115, WP17 82, WP18 68,
and WP19 171; `audit.sh` observes 7 passing checks (WPA/A1–A7).

- `WP1` — configuration, cache layout/encoding, zeroed initial stats, idempotent close, closed
  gate, and no work after close.
- `WP2` — user-scoped download-on-miss, cache reuse, per-scope cache isolation, size mismatch,
  fetch failure, and wrong-size cache repair.
- `WP3` — write-intent promotion, WRITE overwrite/gap/append, empty write, O_TRUNC open, SETATTR
  truncate, write-through bytes and counters, and pinned read snapshots.
- `WP4` — CREATE, MKDIR, UNLINK, RMDIR, RENAME/RENAME2, FLUSH, FSYNC, namespace write-through,
  refused mutations, and directory rename propagation.
- `WP5` — `.metadata.json` rendering, persistence, READDIR, snapshot pinning, metadata updates,
  read-only write-intent refusal, and policy denial.
- `WP6` — fresh per-open policy/mode authorization, policy changes after open, denied writes with
  no remote/cache mutation, and `Fuse.Mem` writable/non-writable/backing refusals.
- `WP7` — two-scope write isolation, explicit and model-driven invalidation, remote put/delete/move
  failures, cache failure, policy refusal, fetch failure, and close idempotence.
- `WP8` — package/pin/import/check-file audit controls, runner wiring, and forbidden-token detection
  with affirmative and negative controls.
- `WP9` — `SYMLINK` and `READLINK` write-through and cache bytes, open `.loop` denial, metadata-name
  refusal, policy denial, rename/unlink reconciliation, and invalid-target controls.
- `WP10` — hard-link creation and shared-node semantics, per-path write-through on content mutation,
  shared xattr mutation with no byte write-through, unlink/rename lifecycle, per-path policy
  overrides, and metadata-name/directory/duplicate refusals.
- `WP11` — `MKNOD` empty-file write-through, mode/umask handling, unsupported special-type
  refusals, duplicate and metadata-name refusals, parent policy denial, and lookup/getattr
  consistency.
- `WP12` — per-node xattr read/write/remove/list semantics, flags and range errors, content-only
  metadata isolation including coupled timestamp-only `SETATTR`, hard-link sharing, policy/mode
  denials, and metadata-node xattr refusals.
- `WP13` — `FALLOCATE` allocate/keep-size/punch-hole/zero-range content write-through, hard-link
  group puts, parameter and handle validation refusals, policy/mode denials, and metadata-snapshot
  isolation.
- `WP14` — `COPY_FILE_RANGE` destination write-through, snapshot/live/metadata source copies,
  hard-link destination puts, zero-byte and validation refusals, policy/mode denials, and
  metadata-snapshot isolation.
- `WP15` — `FSYNCDIR` flag and handle replies with no write-through or metadata-source side
  effects, paired `MKNOD` write-through, metadata directory handling, and `OPENDIR` policy/mode
  denials.
- `WP16` — `READDIRPLUS` pinned streams with the `.metadata.json` entry, symlink dirent type,
  shared hard-link node ids, offset/size packing and errors, and metadata-generation stability
  without read-side metadata loads.
- `WP17` — `LSEEK` over live writable, pinned snapshot, metadata snapshot, and passthrough backing
  handles with the seek/error table, paired `FALLOCATE`/`COPY_FILE_RANGE` write-through, and no
  read-side side effects.
- `WP18` — `STATX` metadata-target flow and policy precheck, node attribute reporting across
  extended mutations and hard links, validation controls, and no byte write-through.
- `WP19` — promotion preserving `symlinkTarget`/`xattrs`/`linkGroup` with shared-group
  write-through, cross-operation permission/mode and metadata refusal isolation, closed-gate
  isolation for all extended operations, and stats/temporary-file hygiene.

`audit.sh` is a read-only audit relative to base `6f29202a51a36c50854e838c79f494f60e66fe84`:
`WPA/A1` permitted-path confinement (including the landed write-support and documentation
surfaces) and unchanged remaining non-owned surfaces, `WPA/A2` package requirements
and pins, `WPA/A3` imports/module set, `WPA/A4` forbidden tokens with detector controls, `WPA/A5`
no bridge/second executor, direct `Service.handleRequestAsync` composition, and the writable
write-through invariant, `WPA/A6` runner integration, and `WPA/A7` audit self read-only behavior.
It prints `ok`/`FAIL` per check and a final `ok WPA (7 checks)` summary.
