# dynamic-projection

A consumer example package under `examples/dynamic-projection/` that composes the public
`Fuse.Provider.Snapshot`, `Fuse.Mem`, `Fuse.Projection`, and `Fuse` request primitives with
`LeanInFuse.Dynamic` (`StateCell`, `Refresher`, `Sink`, `RefreshOutcome`) and
`LeanInFuseDevice` (`Pump`, `ScriptedSource`, `Pump.Hooks`) on LeanIn `v0.34.0`. It demonstrates
a per-scope, dynamically refreshed cached projection over one shared
`Std.Mutex Fuse.Mem.State`.

The example adds no new Fuse or adapter API; all types and functions live in the example's
`DynamicProjection` namespace and compose existing public primitives. It shows that the public
primitives suffice for:

- per-scope layouts keyed by `UserScope` `(uid, gid)`, with a pure layout-to-provider-state plan;
- deterministic percent-encoded content-cache keys and atomic cache-file writes under a
  configured cache root;
- generation-checked cache fills that reject stale fills without changing the snapshot or
  writing files;
- refresh reports mapped onto external backing specs, metadata specs, content-cache keys,
  pending fill targets, open-handle retirement, and exactly-once backing-resource retirement;
- layout-generated `.metadata.json` paths rendered as versioned synthetic metadata files, with
  pinned content surviving refresh retirement;
- a request handler and a server-side `Pump` composition wired through `Pump.Hooks.onPump` and
  `Pump.toSink`, with dynamic invalidations emitted as kernel notification frames.

Root `Fuse/`, `packages/`, `examples/cached-projection/`, and the mounted-device verification
surfaces are unchanged by this example. A mounted device, kernel passthrough, and mounted
verification live in `../../packages/leanin-fuse-device/` and `../../tests/dynamic/`.

## Package layout and requirements

| path | role |
| --- | --- |
| `lakefile.lean` | package `«dynamic-projection»`, requires `leanin` at tag `v0.34.0`, `fuse` from `../..`, `«leanin-fuse»` from `../../packages/leanin-fuse`, and `«leanin-fuse-device»` from `../../packages/leanin-fuse-device`; default `DynamicProjection` library and non-default `dynamic-projection-check` executable |
| `lean-toolchain` | `leanprover/lean4:v4.35.0` |
| `lake-manifest.json` | path pins for `fuse` (`../..`), `«leanin-fuse»` (`../../packages/leanin-fuse`), and `«leanin-fuse-device»` (`../../packages/leanin-fuse-device`), plus git pin for LeanIn `v0.34.0` (rev `49e73fd50da0d53ab2f9dbf07b659b24ef84397d`, with inherited `leanin-core`) |
| `DynamicProjection.lean` | root module importing the five submodules below |
| `DynamicProjection/Types.lean` | `Config`, cache path layout and component encoding, `DirSpec`, `BackingSpec`, `MetadataSpec`, `Layout`, `Fetcher`, `MetadataSource`, `BackingResources`, `ProjectorError`, `Stats`, `OpenRecord`, `RefreshEffects`, `FillResult` |
| `DynamicProjection/ProviderPlan.lean` | pure conversion of a `Layout` into a per-scope `Fuse.Provider.State` via `ProviderPlan.ofLayout` and `ProviderPlan.rootEntry` |
| `DynamicProjection/Cache.lean` | `CacheKey` encoding and atomic content-cache file read/write/remove helpers under `Cache` |
| `DynamicProjection/Projector.lean` | `Projector` over one shared `Std.Mutex Fuse.Mem.State` wrapped by `StateCell.ofMutex`, with install/refresh, refresh effects, generation-checked fills, metadata reload, open/release, and request handling |
| `DynamicProjection/Server.lean` | `Server` composition over a `Projector` and a `LeanInFuseDevice.Pump` wired through `Pump.Hooks.onPump` and `Pump.toSink` |
| `../../tests/dynamic-example/DynamicProjectionCheck.lean` | deterministic check executable source (built by `dynamic-projection-check`) |
| `../../tests/dynamic-example/run.sh` | builds the package and check target and runs the check under a temporary cache root |
| `../../tests/dynamic-example/audit.sh` | read-only repository audit over owned paths, package requirements, imports, forbidden mechanisms, contract/check integration, runner integration, and README documentation |
| `../../tests/dynamic-example/dynamic-projection.contract.md` | behavior contract for groups DP1–DP8 and audit checks A1–A7 |

The package uses `fixedToolchain := true` and `precompileImports := true`. The
`dynamic-projection-check` executable takes its source from `../../tests/dynamic-example`
(root `DynamicProjectionCheck`) and links with LeanIn's `-L` build directories plus
`-lnetuv -luv`.

## Public API

All modules live under the `DynamicProjection` namespace.

### Configuration, layout, and injected dependencies (`Types`)

- **`Config`** — `cacheRoot : System.FilePath` (must be non-empty) and
  `blockingWorkers : Nat := 2` (must be positive). `Config.valid` checks both conditions;
  `Projector.new` and `Server.new` refuse an invalid configuration with a `ProjectorError`
  thrown as `IO.Error` text `DynamicProjection: invalid configuration: cacheRoot must be
  non-empty and blockingWorkers positive (blockingWorkers=<n>)` before creating any resource.
- **Layout helpers** — `Config.usersDir` is `<cacheRoot>/users`;
  `Config.scopeDir config scope` is `<cacheRoot>/users/<decimal uid>/<decimal gid>/`;
  `percentEncodeComponent` percent-encodes every UTF-8 byte outside `[A-Za-z0-9._-]` as
  uppercase `%XX`; `contentCachePath? config scope path version` yields
  `<scopeDir>/content/<encoded parent components...>/<encoded leaf>~v<version>` for a normal
  non-root path and `none` for the root or a non-normal path.
- **Specs** — `DirSpec` (`path`, `mode := 0o755`, `openPolicy := .allow`), `BackingSpec`
  (`path`, `backingId`, `size`, `version := 1`, `mode := 0o444`, `openPolicy := .allow`),
  `MetadataSpec` (`dir`, `version`, `fields`), and `Layout` (`dirs`, `backings`, `metadata`,
  `remaps`). `Layout.metadataPaths` yields `dir.path ++ [".metadata.json"]` for every directory;
  `metadataSpec?`, `dirSpec?`, and `backingSpec?` look up a spec by path or directory.
- **`Fetcher`** — `fetch : UserScope → Provider.Path → UInt64 → IO (Except Fuse.Errno ByteArray)`,
  called with the request scope, storage path, and declared backing size on a cache miss.
- **`MetadataSource`** —
  `load : UserScope → Provider.Path → IO (Except Fuse.Errno (Option Provider.Metadata))`;
  `none` leaves installed metadata unchanged and `some metadata` replaces the scope's layout
  metadata spec when absent or different.
- **`BackingResources`** — `acquire : UserScope → Provider.Path → Int32 → UInt64 → IO Nat` mints
  a resource handle for an opened backing file, and `retire : Nat → IO Unit` releases it; each
  acquired resource is retired exactly once, either at release or at refresh retirement.
- **`ProjectorError`** — `invalidConfig detail` and `closed`, with `message` and `toIOError`
  (`IO.userError "DynamicProjection: <message>"`).
- **`Stats`** — `fetches`, `cacheHits`, `cacheWrites`, `staleFills`, `metadataLoads`,
  `retiredHandles`, `retiredBackings`, `refreshes`, `opens`, and `releases` counters.
- **`OpenRecord`** — one granted open: `scope`, `fh`, `nodeId`, logical and storage `path`s,
  opened `version`, optional `backingId` and `resource`, and `resourceRetired`/`retired`
  markers.
- **`RefreshEffects`** — mapped refresh effects: `generation`, `changed`, `removed`,
  `invalidatedCache`, `invalidatedCacheKeys`, `changedBackings`, `removedBackings`,
  `metadataChanged`, `metadataUpdated`, `metadataRemoved`, `pendingFills`,
  `pendingFillGeneration`, `retiredHandles`, and `retiredBackings`.
- **`FillResult`** — `accepted`, observed `generation`, `written`, and `cachePath`.

### Provider plan and cache (`ProviderPlan`, `Cache`)

- **`ProviderPlan.rootEntry`** — the root directory entry (inode `1`, mode `0o755`, link count
  `2`, owner root, mode-based open policy).
- **`ProviderPlan.ofLayout layout scope`** — a `Fuse.Provider.State` containing the root entry,
  one base entry per non-empty non-metadata `DirSpec` and `BackingSpec` with scope `uid`/`gid`,
  the layout remap rules, one scope-keyed metadata record per `MetadataSpec`, and an empty cache.
  No stored `.metadata.json` entry is ever emitted; those paths are generated by
  `Layout.metadataPaths` and resolved by the provider's virtual metadata semantics.
- **`CacheKey`** — `{ scope, path, version }`; `CacheKey.encode` yields
  `users/<uid>/<gid>/content/<encoded...>/<leaf>~v<version>` or `none` for a root or non-normal
  path.
- **`Cache`** — `path?`, `write`, `read?`, `size?`, and `remove` over a cache key, plus
  `atomicWriteFile`, `fileExists?`, `readFile?`, `fileSize?`, and `removeFile`: writes create
  parent directories, write a deterministic `<final>.~tmp`, atomically rename it over the final
  path, and remove the temporary file on failure. A directory or symbolic link is not a cache
  file.

### `Projector`

- **`Projector.new config layout fetcher metadataSource resources (sink := Sink.noop)`** —
  validates `config`, creates one `Std.Mutex Fuse.Mem.State`, wraps it with
  `LeanInFuse.Dynamic.StateCell.ofMutex`, creates a `LeanInFuse.Dynamic.Refresher` on the sink
  with `config.blockingWorkers` blocking workers, and stores the default layout and
  administration lock. The projector owns that blocking pool.
- **`Projector.close`** — idempotent; the first call marks the projector closed and closes the
  refresher's blocking pool.
- **`Projector.stats`**, **`Projector.layoutFor`**, **`Projector.openRecords`**, and
  **`Projector.openRecord?`** — observe counters, a scope's layout (per-scope override or
  default), and open records.
- **`Projector.setLayout scope layout`** — sets only that scope's layout.
- **`Projector.installScope scope : IO RefreshOutcome`** — installs the scope's snapshot from its
  layout at generation zero through `StateCell.refresh` and increments `refreshes`.
- **`Projector.refreshScope scope`** — refreshes the scope's snapshot through the shared
  `Refresher`, maps the `RefreshReport` onto `RefreshEffects` (backing specs, metadata specs,
  content-cache keys, pending fills, retired handles, retired backing resources), deletes only
  the invalidated content-cache files, and retires affected open handles and backing resources
  exactly once. A closed projector returns `.error (.blockingFailed "projector is closed")`.
- **`Projector.reloadMetadata scope dir`** — loads metadata through `MetadataSource`, increments
  `metadataLoads`, and updates only that scope's layout metadata spec when the returned record
  differs; returns `.ok true` when changed and `.ok false` for `none` or unchanged.
- **`Projector.fillCache scope observedGeneration path version bytes`** — a generation-checked
  fill through `StateCell.fillCache`: an accepted fill writes the content-cache file and
  increments `cacheWrites`; a stale fill leaves the snapshot and files unchanged, increments
  `staleFills`, and returns `accepted = false`.
- **`Projector.openFile scope cred path`** — authorizes through `Fuse.Mem.openPath` under the
  shared mutex before any fetch or resource acquisition; on a backing miss fetches through the
  injected fetcher, fills at the observed generation, and rejects a stale fill with `.again`
  before writing or acquiring; a granted backing open writes the cache file only on acceptance
  and acquires one backing resource, while a virtual open pins its content and acquires no
  resource.
- **`Projector.releaseFh fh`** — releases the handle through the shared mutex and retires its
  recorded backing resource exactly once.
- **`Projector.handleRequest request`** — handles one FUSE request under the shared mutex via
  `Fuse.Mem.handleRequest`, retiring the recorded backing resource when the request releases a
  handle.
- **`RefreshResult`** — `report : Provider.RefreshReport`, `invalidations : List Fuse.Invalidation`,
  `emission : LeanInFuse.Dynamic.EmissionSummary`, and `effects : RefreshEffects`.

Shared model state is accessed in short non-awaiting `Std.Mutex` sections; waiting uses LeanIn
tasks, and blocking work uses the refresher's blocking pool. The one `Std.Mutex Fuse.Mem.State`
is wrapped by `StateCell.ofMutex`, so the dynamic snapshot refresher and static request handling
observe one atomic state. Locks and layouts are per `Projector` instance.

### `Server`

- **`Server.new config layout fetcher metadataSource resources`** — creates empty `IO.Ref` slots
  for the pump sink and pump, passes a forwarding `Sink` (which returns an empty emission summary
  until a pump sink is installed) to `Projector.new`, and builds base `Pump.Hooks` whose `onPump`
  stores `Pump.toSink pump` and captures the pump.
- **`Server.handlerOf projector`** — the pump request handler: `.open` resolves the request node
  to its logical path and calls `Projector.openFile`, returning an `open` reply with the granted
  handle and backing id; all other requests go through `Projector.handleRequest`.
- **`Server.newPump server fuse stop (hooks := {}) (pumpConfig := {})`** — constructs the pump
  over the injected fuse/stop sources with the server's capture-and-install `onPump` followed by
  the supplied `hooks.onPump` exactly once, and captures the pump so `Server.runAsync` and
  `Server.pump?` can reach it.
- **`Server.sink`**, **`Server.sink?`**, **`Server.sinkReady`**, **`Server.pump?`** — observe the
  forwarding sink, the installed pump sink, whether `onPump` has installed it, and the captured
  pump.
- **`Server.runAsync`** — runs the constructed pump on the current LeanIn runtime; returns
  `.error (.invalidDescriptor "Server.runAsync called before Server.newPump")` when no pump has
  been constructed.
- **`Server.installScope`**, **`Server.refreshScope`**, **`Server.close`** — delegate to the
  projector.

## Checks, runner, and audit

The deterministic check executable runs groups through `DynamicProjectionCheck`:

| group | cases | focus |
| --- | --- | --- |
| DP1 | 53 | configuration, layout/metadata paths, per-scope plans, cache keys, invalid-config and denied-open behavior |
| DP2 | 39 | shared-mutex `StateCell.ofMutex`, static handler vs projector state visibility, retirement and lookup allocation |
| DP3 | 89 | two-scope layout/install/refresh isolation, scope cache paths, open records and retirement |
| DP4 | 51 | generation-checked fills, stale fills, invalidation, cache-file removal |
| DP5 | 92 | backing and virtual metadata opens, refresh retirement, pinned reads, exactly-once resource retirement |
| DP6 | 82 | directory listing, `.metadata.json` attributes and renders, metadata reload and refresh effects |
| DP7 | 39 | `Server` pump seam, hooks, request routing, invalidation notification frames |
| DP8 | 132 | end-to-end two-scope server lifecycle, refresh, release, close refusals, runner/audit integration |

Total: 577 cases. Each group prints `ok <group> (<count> cases)` or a failure line, and the
process exits nonzero on any failure.

The read-only audit `bash tests/dynamic-example/audit.sh` prints `ok DP8/A1` through `ok DP8/A7`
and `ok DP8 (7 checks)` when all checks pass:

- **A1** — owned-path confinement, unchanged non-owned surfaces, and declarations staying in the
  `DynamicProjection` namespace.
- **A2** — package requirements, manifest pins, and toolchain pin.
- **A3** — allowed imports and the five root-module imports, `DynamicProjection.Server` included.
- **A4** — no forbidden Lean or shell mechanism in the owned sources and scripts.
- **A5** — contract headings `### DP1`–`### DP8` and check group registrations.
- **A6** — runner integration, temp-dir cleanup, output/exit paths, and audit self-behavior.
- **A7** — README documentation content and unchanged `git status --porcelain` during the audit.

Run the full check and audit from the worktree root inside the flake dev shell:

```bash
bash tests/dynamic-example/run.sh
```

or through Nix when the dev shell is not active:

```bash
nix develop "path:$PWD" -c bash tests/dynamic-example/run.sh
```

`run.sh` re-executes itself through `nix develop` if `lake` is not on `PATH`. It builds the
package and the `dynamic-projection-check` target, creates a temporary directory with `mktemp -d`,
exports it as `DYNAMIC_PROJECTION_CACHE_ROOT`, runs `lake exe dynamic-projection-check`, runs the
audit, and removes the temporary root on every exit path, exiting nonzero on the first failing
step. For a focused run, build and execute the check target directly with
`DYNAMIC_PROJECTION_CACHE_ROOT` set to an absolute existing directory, for example:

```bash
cache_root="$(mktemp -d)"
trap 'rm -rf "$cache_root"' EXIT
(cd examples/dynamic-projection && lake build dynamic-projection-check && \
  DYNAMIC_PROJECTION_CACHE_ROOT="$cache_root" lake exe dynamic-projection-check)
```

## Deterministic boundaries

The check executable and runner use no network, socket, clock, sleep, timeout, mount,
`/dev/fuse`, process spawn, or thread. All boundaries are injected:

- fake fetcher, metadata-source, and backing-resource ledger types record calls and return fixed
  bytes or fixed metadata;
- `ScriptedSource` fuse and stop sources drive the pump in DP7 and DP8;
- the cache root is supplied through `DYNAMIC_PROJECTION_CACHE_ROOT` and each group writes only
  under its own subdirectory;
- metadata and content-cache files are written under that cache root, and no temporary file is
  left behind;
- the pump is driven in-process by scripted frames rather than a mounted device.

## Limits and notes

- **No mounted device or native FUSE passthrough.** This example does not mount a filesystem. The
  pump seam is driven by `ScriptedSource` in the checks; mounted verification lives in
  `../../tests/dynamic/` and the device package.
- **Backing `READ` returns `ENOSYS`.** Through `Fuse.Mem`, a backing open grants the handle and
  backing id from the passthrough reply, while a backing `READ` returns `ENOSYS`; kernel passthrough
  data paths are a device-layer concern. Virtual metadata reads are served from pinned snapshots.
- **The refresher owns a blocking pool.** `Projector.new` creates a `BlockingPool` with
  `config.blockingWorkers` workers inside its `Refresher`; `Projector.close` (and `Server.close`)
  shuts it down. After close, layout installation, layout setting, opens, cache fills, metadata
  reloads, releases, and request handling throw a `ProjectorError` as `IO.Error` text
  `DynamicProjection: projector is closed`; `refreshScope` returns
  `.error (.blockingFailed "projector is closed")`.
- **Refresh itself does not fetch.** Refresh maps changed paths to pending fill targets; a
  subsequent open or explicit `fillCache` performs the fetch and generation-checked fill.
- **Retirement preserves pinned virtual content.** Refresh retires affected handles and node
  bindings and deletes invalidated content-cache files, while an already-open metadata handle
  keeps reading its pinned rendered bytes; a new open sees the new metadata version's content.
- **A fresh projector starts with an empty snapshot cache.** `installScope` builds provider
  state from the layout and does not read pre-existing content-cache files; cache state in the
  snapshot comes from fills accepted by that projector, and content-cache files are written only
  on accepted fills.
- **Per-projector locking.** The shared state mutex, layouts, open records, and counters belong
  to one `Projector`; separate projectors sharing a cache root rely on atomic file replacement
  and their own state rather than shared locks.
- **Cross-channel refresh busy flag (consumer guidance, not implemented here).** This example
  drives refresh only through `Refresher` (`Projector.refreshScope`). A service that also exposes
  a synchronous `Service` refresh alongside an asynchronous `Refresher` has two separate channel
  mutexes, so per-channel locking alone does not stop one channel's refresh from overlapping the
  other's. Use one shared busy flag claimed before refresh on both channels, reject a second
  refresh with a typed error instead of waiting or interleaving, and clear the flag only after
  the snapshot install and invalidation handling finish; on the async exception path, release
  both the busy flag and the channel mutex in a cleanup handler before propagating so a failed
  refresh cannot leave either stuck. The example's checks do not cover a synchronous channel or
  this flag; a service adding one should test its rejection and cleanup paths.
- **Cache-root scope (consumer guidance).** Provider snapshots, node bindings, metadata records,
  and generation-checked snapshot cache entries are per `UserScope` `(uid, gid)` (and consumer
  page spans or buffered page caches derived from them inherit that scope), while this example's
  content-cache files already live under `<cacheRoot>/users/<uid>/<gid>/content/...` via
  `CacheKey.encode` (checked by DP3/DP4). A downstream consumer cache may be keyed more coarsely
  (for example authorization scope plus resource) when the cached bytes are identical across
  uids; if per-uid content can differ, give each `UserScope` a separate cache root or include
  `(uid, gid)` in every cache key. A coarser key scheme is outside the example and is not
  verified by its checks.
