# cached-projection

A consumer example package under `examples/cached-projection/` that composes the public pure
`Fuse.Provider`, `Fuse.Mem`, and `Fuse.Projection` primitives with LeanIn `v0.34.0` runtime, task,
sync, and blocking-pool primitives into a user-scoped, read-only projection with a persistent
per-user local cache.

The example adds no cache, download, metadata, permission, or extended-operation backend API to the
`Fuse` library. The public `Fuse.Provider` model exposes the extended entry fields `symlinkTarget`,
`xattrs`, and `linkGroup` and the declarative `Fuse.Provider.setAliasGroup` helper; the read-only
example adds no wrapper or backend over them and delegates extended requests to `Fuse.Mem`. It
shows that the public primitives suffice for:

- download-on-miss into a persistent per-user cache directory through LeanIn's `BlockingPool`;
- metadata records rendered as virtual `.metadata.json` files with stable per-open content and
  per-open snapshot pinning;
- a changing permission policy evaluated fresh on every open against the request credential;
- explicit invalidation and model-driven cache clearing with generation-checked persistence;
- read-only refusal of write-intent opens before any resolution, metadata load, cache read, or
  fetch;
- direct asynchronous request handling through `Service.handleRequestAsync`, awaited on the
  caller's LeanIn runtime (for example a pump handler or a custom executor) with no separate
  executor or carrier set of its own.

Root `Fuse/`, root `tests/`, and `packages/` are unchanged by this example. The mounted device,
kernel passthrough, and mounted verification live in `../../packages/leanin-fuse-device/` and
`../../tests/mounted/` (see `../../ROADMAP.md` for the delivery record). This example is the
static per-user composition; the dynamically refreshed reference composition, with
`StateCell.ofMutex`, `RefreshReport` mapping, and layout-generated `.metadata.json`, lives in
`../dynamic-projection/`, and the integration guidance for the three dynamic patterns lives in
`../../tests/dynamic/README.md`.

## Package layout and requirements

| path | role |
| --- | --- |
| `lakefile.lean` | package `«cached-projection»`, requires `fuse` from `../..` and LeanIn `v0.34.0`; default `CachedProjection` library and non-default `cached-projection-check` executable |
| `lean-toolchain` | `leanprover/lean4:v4.35.0` |
| `lake-manifest.json` | path pin for `fuse` (`../..`) and git pin for LeanIn `v0.34.0` (rev `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, with inherited `leanin-core`) |
| `CachedProjection.lean` | root module importing the submodules below |
| `CachedProjection/Types.lean` | `Config`, cache path layout and component encoding, `Fetcher`, `MetadataSource`, `Stats`, `ServiceError` |
| `CachedProjection/Locks.lean` | `KeyedLocks` over `Task.Sync.Mutex` and `CacheAdmin` generation lock |
| `CachedProjection/Files.lean` | blocking directory creation, atomic write, regular-file checks, byte reads, and file/tree deletion through `Runtime.spawnBlockingE` |
| `CachedProjection/Service.lean` | `Service` construction/lifecycle, setup and invalidation operations, and `handleRequestAsync` |
| `../../tests/example/CachedProjectionCheck.lean` | deterministic check executable source (built by `cached-projection-check`), groups CP1–CP15 |
| `../../tests/example/run.sh` | builds the package and check target and runs the check under a temporary cache root |
| `../../tests/example/audit.sh` | read-only repository audit over permitted change paths, package requirements, imports, forbidden mechanisms, direct composition, and absence of the removed bridge |
| `../../tests/example/cached-projection.contract.md` | behavior contract for groups CP1–CP16 |

The package uses `fixedToolchain := true` and `precompileImports := true`. It requires only the
public `fuse` library and LeanIn `v0.34.0`; it does not import or require `packages/leanin-fuse` or
`packages/leanin-fuse-device`. The `cached-projection-check` executable takes its source from
`../../tests/example` (root `CachedProjectionCheck`) and links with LeanIn's `-L` build
directories plus `-lnetuv -luv`.

## Public API

All modules live under the `CachedProjection` namespace.

### Configuration, layout, and injected dependencies (`Types`)

- **`Config`** — `cacheRoot : System.FilePath` (must be non-empty) and
  `blockingWorkers : Nat := 2` (must be positive). `Config.valid` checks both conditions;
  `Service.new` refuses an invalid configuration with an `IO.Error.userError` whose text is
  `CachedProjection: invalid configuration: blockingWorkers must be positive (got <n>)` or
  `CachedProjection: invalid configuration: cacheRoot must not be empty`, before creating any
  cache directory or calling injected dependencies.
- **Layout helpers** — `Config.usersDir` is `<cacheRoot>/users`; `scopeDir config scope` is
  `<cacheRoot>/users/<decimal uid>/<decimal gid>/`; `percentEncodeComponent` percent-encodes
  every UTF-8 byte outside `[A-Za-z0-9._-]` as uppercase `%XX`; `encodeStoragePath?` returns the
  encoded component list for a normal non-root path and `none` for the root path or any
  non-normal path; `cachePath? config scope path` joins the encoded components under
  `scopeDir`; `metadataStoragePath dir` is `dir ++ [".metadata.json"]`.
- **`Fetcher`** — `fetch : UserScope → Provider.Path → UInt64 → IO (Except Fuse.Errno ByteArray)`.
  Called with the exact request scope, storage path, and declared backing size, only after the
  open is authorized and no valid cache file/model cache marker is present.
- **`MetadataSource`** — `load : UserScope → Provider.Path → IO (Except Fuse.Errno (Option Provider.Metadata))`. Called for a metadata directory in a user scope; `none` leaves installed
  metadata unchanged, and `some metadata` replaces it when different.
- **`Stats`** — `fetches`, `cacheHits`, `fetchFailures`, `metadataLoads`, `metadataPersists`, and
  `readOnlyRefusals` counters maintained under the service state mutex:
  - `fetches` counts calls to `Fetcher.fetch`, including failed attempts.
  - `cacheHits` counts backing opens and metadata hits satisfied without invoking the fetcher or
    rewriting a metadata file: backing opens with an existing model cache marker, coalesced
    same-key opens, fresh-service backing-file size hits, and metadata-file hits whose bytes
    already match. A backing open satisfied from the model marker increments it; a metadata
    request that still loads `MetadataSource` while the model marker is current does not.
  - `fetchFailures` counts fetch attempts that did not produce valid bytes (fetcher error,
    blocking failure, or declared-size mismatch).
  - `metadataLoads` counts calls to `MetadataSource.load`, including failed attempts.
  - `metadataPersists` counts successful atomic writes of metadata cache files.
  - `readOnlyRefusals` counts write-intent `.open` and `.opendir` requests refused with `EROFS`
    before resolution or miss work.
- **`ServiceError`** — `invalidConfig detail` and `closed`, with `message` and
  `toIOError` (`IO.userError "CachedProjection: <message>"`); `mapIOError` maps an outer
  `IO.Error` to `Fuse.Errno.io`.

### Persistent cache layout and file behavior

- Cache files live under `<cacheRoot>/users/<uid>/<gid>/<encoded storage path components>`. The
  user scope is `(uid, gid)` from the request header (`Provider.UserScope.ofHeader`). Component
  encoding is injective and no encoded component contains `/`, so a storage path cannot escape
  its scope directory or collide with another path; non-normal paths and the root path have no
  cache path (`cachePath?` is `none`).
- Every blocking filesystem action (directory creation, temporary write, rename, existence and
  size check, byte read, deletion, scope-tree deletion) runs through `Runtime.spawnBlockingE` on
  the service's `BlockingPool`; no blocking file call runs on a carrier step. An outer `IO.Error`
  from a blocking job maps to `Fuse.Errno.io`.
- Writes create parent directories, write `<final>.~tmp` in the same directory, rename it
  atomically over the final path, and remove the temporary file on failure. The `~` byte is never
  produced by component encoding, so the temporary name cannot collide with a final cache path;
  the name is deterministic for a key under its keyed lock.
- File checks use `System.FilePath.symlinkMetadata` and accept only regular files: a missing file
  is absent, while a directory or symbolic link at a cache path is an I/O error rather than a
  followed target. Deletion never follows symbolic links and leaves structural path directories
  in place when deleting one cache file; scope-tree and all-scope deletion remove only the tree
  rooted at the named path. A deletion failure surfaces `EIO` after the model state update and
  cache generation bump have been applied.

### `Service`

- **`Service.new config fetcher metadataSource : IO Service`** — validates `config`, creates the
  blocking pool, hooks, keyed locks, cache administration lock/generation, and model state starting
  from `Fuse.Mem.empty`. A fresh service has empty stats and empty provider state; register the
  provider tree with setup operations before issuing requests.
- **`Service.close : IO Unit`** — idempotent; the first call marks the service closed and shuts
  down and waits for the blocking pool. Subsequent requests and setup/invalidation operations
  return `.error .io` without cache, fetcher, or metadata work (stats and files unchanged).
- **`Service.stats : IO Stats`** — current counters.
- **Setup and invalidation operations** — each returns
  `LeanIn.Task.Async (Except Fuse.Errno Unit)` and must be awaited on a LeanIn carrier runtime:
  `putBaseEntry`, `putShadowEntry`, `putRemap`, `putPolicy`, `putMetadata`, `invalidate`,
  `invalidateScope`.
- **`Service.handleRequestAsync service request : LeanIn.Task.Async (Except Fuse.Errno Fuse.Reply)`** — handles one decoded FUSE request on LeanIn tasks using the request header's
  `UserScope` for cache keys and fetcher/metadata calls and `Credential` for policy evaluation.
  The caller awaits it directly on its own LeanIn runtime; the example defines no bridge, second
  executor, or carrier set. `Service` owns only its blocking pool for cache file work.

## Request behavior

`Service.handleRequestAsync` handles each request in this order:

1. **Closed gate.** A closed service returns `.error .io` immediately without incrementing
   counters or touching state/files. This precedes the read-only gate.
1. **Read-only write-intent gate.** For `.open` and `.opendir`, the flags are inspected for
   write intent: access mode `flags &&& 0x3 != 0` (`O_WRONLY`/`O_RDWR`), truncate
   `flags &&& 0x200 != 0` (`O_TRUNC`), or append `flags &&& 0x400 != 0` (`O_APPEND`). A
   write-intent request returns `.error .rofs` and increments `readOnlyRefusals` before any state
   resolution, metadata load, cache check, or fetch.
1. **Metadata resolution.** For a metadata target — a `.lookup` of `.metadata.json` under an
   existing directory, `.getattr`/`.open`/`.opendir` on a resolved metadata node, or `.access`
   whose mask has no write bit (`mask &&& 2 == 0`) — the logical path is remapped with
   `Provider.applyRemap` and the storage path is checked for an exact policy override; a stored
   `.deny errno` returns that errno before any metadata load or cache work. Otherwise the
   metadata source is loaded for `(scope, metadataDir)` on the blocking pool under the keyed lock
   for `(scope, metadataStoragePath)`:
   - `metadataLoads` increments for every load attempt, including failures. A source error passes
     through; an outer `IO.Error` maps to `.io`; `.ok none` leaves installed metadata unchanged.
   - `.ok (some metadata)` installs the record with `Fuse.Mem.putMetadata` only when it differs
     from the stored record, then ensures the rendered `.metadata.json` cache file is present:
     if the model metadata cache marker matches the metadata version, no file work occurs; else
     the persistent file's bytes are compared with `Provider.Metadata.renderJson metadata`. Equal
     bytes mark the model cache without rewriting and increment `cacheHits`; a missing or
     different file is written atomically, marks the model cache, and increments
     `metadataPersists`.
   - The load runs under the keyed lock; installing the record and persisting the file run under
     the cache administration lock with the generation check, and an invalidation that bumped the
     generation during the load causes the attempt to retry.
1. **Open.** For `.open`, the node id is mapped to its logical path (`Enoent` if unknown) and
   `Fuse.Mem.openPath` freshly resolves the provider state and evaluates the current open policy
   against the request credential (`uid`, `gid`, `pid`). A denied open returns the policy errno
   and consumes no handle and performs no miss work. An allowed open reports a miss action:
   - `.none` needs no file work; a passthrough open satisfied by the model cache increments
     `cacheHits`.
   - `.fetchBacking storagePath backingId size` runs under the keyed lock for
     `(scope, storagePath)`: if the model cache marker exists, `cacheHits` increments; otherwise
     the persistent file's regular size is checked. A matching size marks the model cache and
     increments `cacheHits`; a missing file or wrong size sets `fetches += 1` and calls
     `Fetcher.fetch scope storagePath size` on the blocking pool. A fetcher error increments
     `fetchFailures` and passes the typed errno through; an `IO.Error` maps to `.io`; a returned
     byte length different from the declared size increments `fetchFailures` and returns `.io`.
     Valid bytes are written atomically under the cache administration lock and generation check
     (if an invalidation bumped the generation after the fetch, the cache attempt retries),
     marked cached, and the open reply is returned with `openFlags := 0` and the backing id.
   - `.generateMetadata` uses the same metadata persistence path.
   - If the miss fails, the allocated handle is released and the error is returned. A successful
     virtual open (including `.metadata.json`) pins its content snapshot in the handle.
1. **Other read-only and delegated operations** — `lookup`, `getattr`, `read`, `release`,
   `opendir`, `readdir`, `releasedir`, `access`, `statfs`, and the extended read-side operations
   (`READLINK`, `GETXATTR`/`LISTXATTR`, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, `STATX`) are delegated
   to `Fuse.Mem.handleRequest` under the short state mutex and keep `Fuse.Mem` behavior: backing
   `READ` returns `ENOSYS` (backing data is a kernel-side passthrough concern); virtual `READ` is
   bounded by the pinned snapshot; `.access` with a write mask is refused `EROFS` on non-writable
   entries (this example's entries are non-writable), while writable `Fuse.Mem` entries evaluate
   the write mask against their policy and mode. Extended mutations delegated to `Fuse.Mem`
   (`SYMLINK`, `LINK`, `MKNOD`, `SETXATTR`, `REMOVEXATTR`, `FALLOCATE`, `COPY_FILE_RANGE`) remain
   refused with `EROFS` or the applicable policy/mode errno because the example's entries and
   directories are non-writable and `.metadata.json` is read-only. `init`, `forget`, `batchForget`,
   `interrupt`, `destroy`, and unknown bodies return `EINVAL` from `Mem` and are handled by the
   session/pump layer.

### Concurrency

Shared model state is accessed in short non-awaiting `Std.Mutex` sections; waiting uses LeanIn
`Task.Sync.Mutex` and `Task.Async`, so no carrier thread blocks on a lock, and blocking work uses
`BlockingPool` and `Runtime.spawnBlockingE`. `KeyedLocks` maps `(UserScope, storagePath)` to a
`Task.Sync.Mutex` created under a short `Std.Mutex` section and releases it on every settlement
path. Same-key opens serialize on the key lock and re-check model/persistent cache state after
acquiring it, so concurrent opens of one key fetch once while distinct keys proceed concurrently.
`CacheAdmin` serializes persistent cache checks, writes, deletions, and model-driven invalidation
with the cache administration mutex paired with a generation counter; invalidation bumps the
generation so an in-flight download or metadata load detects the invalidation before writing or
marking cached. Locks and model state are per `Service` instance; separate services sharing one
cache root rely on atomic file replacement and the size/bytes checks, not shared locks.

## `.metadata.json` files and snapshot pinning

A directory's synthetic `.metadata.json` resolves to a virtual regular file built from the
`Provider.Metadata` record for the request scope:

- The content is `Provider.Metadata.renderJson`: compact UTF-8 JSON
  `{"version":<decimal>,"entries":[["<key>","<value>"],...]}` with entries sorted ascending by
  key (`String.compare`) and backslashes and double quotes escaped; equal metadata renders to
  byte-identical arrays.
- The virtual node's size is the rendered byte length, `mtime` is the metadata version, `uid`/`gid`
  follow the request scope, and its permission bits are read-only (`0444`). A missing metadata
  record resolves to `.pending`/not-found behavior (`.noent` on open).
- OPEN pins the rendered snapshot in the handle; later metadata updates do not mutate existing
  handles. A new OPEN after an update returns the new content and size.
- Listing a directory (`READDIR`) includes the `.metadata.json` entry without invoking the
  metadata source.

## Setup and invalidation semantics

A fresh service reconstructs its provider state from `Fuse.Mem.empty`; registering entries on a
fresh model preserves existing persistent cache files. Model-driven operations clear persistent
files only when they actually invalidate or replace model state, while `invalidate` and
`invalidateScope` clear unconditionally. All operations check the closed gate and run under the
cache administration lock; a deletion failure returns `.io` after the model update and generation
bump.

| operation | model update | persistent file clearing |
| --- | --- | --- |
| `putBaseEntry entry` | replaces the base entry at `entry.path` | clears that path's files across all scopes and bumps the generation when a model cache entry exists at the path, or when the effective stored entry (shadow over base) existed before and differs after; fresh registration clears nothing |
| `putShadowEntry entry` | replaces the shadow entry at `entry.path` | same condition as `putBaseEntry` |
| `putRemap rule` | appends a remap rule | clears every scope's cache tree (`<cacheRoot>/users`) and bumps the generation when the model cache was non-empty; an empty model cache clears nothing |
| `putPolicy path policy` | replaces the policy override at `path` | clears files at that exact path across all scopes and bumps the generation when a model cache entry exists at the path, or when an existing policy record at `path` differs from the new policy; a first policy on a fresh model clears nothing |
| `putMetadata scope dir metadata` | replaces the metadata record for `(scope, dir)` | clears that scope's file for `dir ++ [".metadata.json"]` and bumps the generation when a model cache entry exists at that metadata path or an existing metadata record for `(scope, dir)` differs; fresh registration clears nothing |
| `invalidate scope path` | removes the model cache entry for `(scope, path)` | unconditionally removes the persistent file for `(scope, path)` and bumps the generation |
| `invalidateScope scope` | removes all of the scope's model cache entries | unconditionally removes that scope's entire cache tree, leaves other scopes untouched, and bumps the generation |

## Error mapping

- Write-intent `.open`/`.opendir` → `.rofs` (and `readOnlyRefusals` increments); `.access` write
  masks on non-writable entries → `.rofs` through `Fuse.Mem` (writable entries evaluate policy and
  mode bits); delegated extended mutations on non-writable entries → `.rofs` or the policy/mode
  errno from `Fuse.Mem`.
- Policy denials keep the exact `OpenPolicy.deny` errno; denied or cross-scope requests perform
  no fetcher/metadata call and expose no cached data.
- `Fuse.Mem` errors (`noent`, `isdir`, `notdir`, `badf`, `rofs`, `acces`, `inval`, etc.) pass
  through; fetcher and metadata-source typed errors pass through.
- Outer `IO.Error` from fetcher, metadata source, blocking file work, or a cache path that is not
  a regular file → `.io`; a fetched byte length not equal to the declared size → `.io`; service
  closed → `.io`.

## Limits and known gaps

- **Backing reads stay kernel-side.** A backing open downloads/persists the file and returns the
  passthrough open reply with the backing id; `Fuse.Mem` answers a passthrough `READ` with
  `ENOSYS`. Kernel passthrough data paths, a mount, and the mounted multi-user verification are
  provided by `packages/leanin-fuse-device` and `tests/mounted/`.
- **No extended-operation backend API.** The read-only example delegates extended read-side
  requests (`READLINK`, `GETXATTR`/`LISTXATTR`, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, `STATX`) to
  `Fuse.Mem` and keeps its entries non-writable, so delegated mutations remain refused
  `EROFS`/policy; no extended-operation backend API is added to the library or example.
- **Metadata source loads on every metadata-target request.** The source is called for each
  metadata-target request (`metadataLoads` counts every attempt), even while the model cache
  marker is current; persistence is skipped when the marker is current, or when the persistent
  file bytes already equal the rendered metadata.
- **No persistent-file revalidation while a model marker is live.** Once a model cache marker
  exists in a service, backing opens hit on the marker without re-checking the persistent file
  size or bytes. A fresh service checks the backing file's regular size against the declared size
  and the metadata file's bytes against the rendered JSON; backing files have no content hash.
- **Fresh-model registration preserves files.** Setup operations on a newly constructed service
  preserve existing persistent files unless the operation replaces differing model state or the
  model already has a cache entry (see the table above), so a fresh service can reuse a
  persistent cache written by an earlier service over the same cache root.
- **Per-service locking.** `KeyedLocks` and `CacheAdmin` are scoped to one `Service`. Concurrent
  services sharing a cache root do not share locks or generation state; each relies on atomic
  rename per file and its own size/bytes checks.
- **Keyed lock table lifetime.** `KeyedLocks` never evicts entries; the key map grows with the
  distinct `(scope, storagePath)` keys seen by a long-lived service.
- **Retry under invalidation.** Generation-checked persistence retries when an invalidation
  changes the generation between read/fetch and write; the retry recursion is bounded by
  invalidation churn and has no starvation guarantee.
- **Close race.** `resolveMetadataAttempt` checks the closed flag at the request gate and again
  under the cache administration lock before persisting, but a request that passed the closed
  gate concurrently with `Service.close` may still have started a metadata load or fetch;
  persistence re-checks closed and returns `.io` without writing.
- **No removal wrappers in `Fuse.Mem`.** `Fuse.Provider` exposes removal operations
  (`removeMetadata`, `removePolicy`, `removeRemap`), but `Fuse.Mem` offers no wrapper requests for
  record removal; the example composes replacement operations (`putMetadata`, `putPolicy`) and
  cache invalidation and does not add removal operations to the library or example.
- **`tests/example/audit.sh` needs the base commit.** The audit compares the worktree
  against its recorded base revision `6f29202a51a36c50854e838c79f494f60e66fe84` and checks that the
  worktree status does not change during its run.

## Build and checks

Run toolchain commands through the flake dev shell from the repository root:

```sh
nix develop "path:$PWD" -c bash -c 'cd examples/cached-projection && lake build'
```

The default target builds the `CachedProjection` library. The deterministic check executable is a
non-default target and is built on demand:

```sh
nix develop "path:$PWD" -c bash -c 'cd examples/cached-projection && lake build cached-projection-check'
```

`tests/example/run.sh` builds the package and check target and runs the check:

```sh
nix develop "path:$PWD" -c bash tests/example/run.sh
```

`run.sh` creates a temporary cache root with `mktemp -d`, installs exit/signal traps to remove it
on every path, exports it as `CACHED_PROJECTION_CACHE_ROOT`, runs the package build, the check
target build, and the check executable, prints `ok <step>` or `FAIL <step>` per step, and exits
nonzero on any failure without silently skipping a step. If `lake` is not on `PATH`, it
re-executes itself through `nix develop "path:<worktree>"`; if neither `lake` nor `nix` is
available it fails nonzero. The check executable itself requires `CACHED_PROJECTION_CACHE_ROOT`
to be an absolute existing directory and prints a `FAIL` line and exits nonzero when it is unset,
empty, relative, or missing.

The check runs groups CP1–CP15 (866 cases total) with deterministic fake fetchers/metadata sources
and coordinates concurrency with LeanIn `Task.Join`/`Std.Mutex`/`Std.Condvar` gates only: no
network, clock, sleep, timeout, mount, `/dev/fuse`, foreign thread, or `IO.asTask`. The
`handleRequestAsync` path is composed directly on the check's single LeanIn executor, with no
bridge or second carrier set. Each group prints one `ok`/`FAIL` result with a case count, and the
process exits `0` only when every case passes.

Run the read-only repository audit on a settled tree:

```sh
nix develop "path:$PWD" -c bash tests/example/audit.sh
```

`audit.sh` prints one `ok CP16/<label>` or `FAIL CP16/<label>: <detail>` line for each of seven
checks — permitted-path confinement and unchanged non-owned surfaces relative to base
`6f29202a51a36c50854e838c79f494f60e66fe84`, package requirements and `v0.34.0` manifest pins,
imports and the module set without a bridge, forbidden source mechanisms, absence of
`CachedProjection.Bridge`/second executor tokens with affirmative detector controls plus direct
`Service.handleRequestAsync` composition and the read-only invariant, runner integration and
preserved base bytes, and its own read-only behavior — and a final `ok CP16 (7 checks)` on
success. It needs `git`, `grep`, and coreutils available and does not build the package.

The behavior contract for groups CP1–CP16 lives at
`../../tests/example/cached-projection.contract.md`.

The dynamic refresh example and its checks live in `../dynamic-projection/` and
`../../tests/dynamic-example/`; run its deterministic check and audit with
`nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh` (577 cases plus 7 audit checks).

See `../../README.md` for the repository overview, `../../ROADMAP.md` for the roadmap steps, and
`../../AGENTS.md` for repository-wide build and verification conventions.
