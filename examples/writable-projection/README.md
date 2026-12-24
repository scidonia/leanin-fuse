# `writable-projection`

A consumer reference example that composes the public `Fuse` library (`Fuse.Provider`,
`Fuse.Mem`, `Fuse.Projection`) with LeanIn v0.34.0 blocking, runtime, task, and sync primitives
into a user-scoped writable cached projection. It adds a persistent per-user cache, a virtual
`.metadata.json` per directory, fresh per-open permission evaluation, and a `RemoteStorage`
write-through flow while keeping `Fuse/`, `packages/`, `tests/example/`, and
`examples/cached-projection/` unchanged. No cache, download, metadata, permission, or write-through
backend API is added to the library.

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
   work (`metadataRefusals`). Otherwise the policy override at the metadata storage path is checked
   (`permissionRefusals` on denial), `MetadataSource.load` is called freshly, the metadata is
   rendered with `Provider.Metadata.renderJson` and persisted under the scope cache when missing or
   different, and the model cache marker is updated. A read open pins the rendered virtual content
   as an immutable snapshot; later metadata updates are visible to new opens while old handles keep
   their snapshot. `READDIR` lists `.metadata.json` as a virtual entry.
3. **Write-intent promotion on a backing path.** A write-intent `.open` whose target is a backing
   entry is authorized freshly against its effective policy and mode bits before any fetch. On
   grant, the backing path is downloaded and cached if needed, and a writable virtual shadow entry
   carrying the fetched bytes is installed (preserving path, attributes, and the entry's default
   policy; policy overrides still apply). Delegation then opens it through the public
   `Fuse.Mem` writable-virtual path.
4. **Read open and miss handling.** A read open resolves policy freshly through
   `Fuse.Mem.openPath`, fetches only on a cache miss or invalid persistent file, verifies the
   declared size, and atomically persists the per-user cache file. A denied open performs no fetch
   or cache write and increments `permissionRefusals`.
5. **Delegation.** All other operations, and the write-intent open after promotion, are delegated
   to `Fuse.Mem.handleRequest` under the service state mutex.
6. **Write-through reconciliation.** After a successful mutating request, the pre- and
   post-request effective provider entries are compared. Created or changed virtual files are
   written through with `RemoteStorage.put` and an atomic cache-file write, updating the cache
   marker and `writeThroughs`. Removed files call `RemoteStorage.delete` and remove the persistent
   cache file; removed directories remove their persistent cache tree. `RENAME`/`RENAME2` call
   `RemoteStorage.move` for each moved file and move or remove the persistent cache files and
   metadata cache files for the moved subtree. Any remote or cache failure increments
   `writeThroughFailures` and returns its typed error; the model change is already applied, as
   described in the library gaps below.

Request headers supply both the `UserScope` used for cache and remote keys and the `Credential`
used for authorization. `FLUSH` and `FSYNC` delegate to `Fuse.Mem` (no-op success on open handles,
invalid fsync flags refused). All timestamps come from `Fuse.Mem`'s deterministic logical clock; no
wall-clock or monotonic clock is read.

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
- `RemoteStorage` (`fetch`, `put`, `delete`, `move`, all keyed by `UserScope × Provider.Path`)
- `MetadataSource` (`load`)
- `Stats` (`fetches`, `cacheHits`, `fetchFailures`, `writeThroughs`, `writeThroughFailures`,
  `metadataLoads`, `metadataPersists`, `invalidations`, `permissionRefusals`,
  `metadataRefusals`)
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

`WritableProjectionCheck.lean` runs deterministic groups `WP1`–`WP8`, printing `ok`/`FAIL` per
group and per failing case and exiting nonzero on any failure. On the delivered tree the observed
run is 384 passing cases: WP1 26, WP2 32, WP3 52, WP4 79, WP5 33, WP6 38, WP7 92, and WP8 32;
`audit.sh` observes 7 passing checks (WPA/A1–A7).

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

`audit.sh` is a read-only audit relative to base `6f29202a51a36c50854e838c79f494f60e66fe84`:
`WPA/A1` permitted-path confinement (including the landed write-support and documentation
surfaces) and unchanged remaining non-owned surfaces, `WPA/A2` package requirements
and pins, `WPA/A3` imports/module set, `WPA/A4` forbidden tokens with detector controls, `WPA/A5`
no bridge/second executor, direct `Service.handleRequestAsync` composition, and the writable
write-through invariant, `WPA/A6` runner integration, and `WPA/A7` audit self read-only behavior.
It prints `ok`/`FAIL` per check and a final `ok WPA (7 checks)` summary.
