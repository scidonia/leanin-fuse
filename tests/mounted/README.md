# mounted cached-projection verification

`tests/mounted/` is a nested Lake package and end-to-end verification suite for the
user-scoped cached read-only projection served on a real FUSE mount. The writable counterpart is
`tests/writable-mounted/`; this suite keeps the read-only mount and behavior checks. It composes the public
`CachedProjection.Service` from `examples/cached-projection` directly with
`LeanInFuseDevice.Device.runMountedAsync` and its `MountOptions`, `Pump`, `Source`,
`Backing.Adapter`, and `Shim` from `packages/leanin-fuse-device` on one explicit caller-owned
entry `LeanIn.Sched.Executor` carrier loop (`withCarrierLoop`/`runOn`), awaiting
`Service.handleRequestAsync` on the single pump runtime, and proves the mounted path twice:
honest unprivileged-host blocker evidence for `FUSE_DEV_IOC_BACKING_OPEN` (`EPERM`) and a
privileged NixOS QEMU VM end-to-end pass with kernel FUSE passthrough.

The suite adds no dedicated reader or writer thread, no foreign-thread workaround, and no
userspace fallback for backing data: backing reads are handled by the kernel through
`FOPEN_PASSTHROUGH`, and virtual files and `.metadata.json` are answered in userspace through
the cached-projection service.

## Layout

| path | role |
| --- | --- |
| `lakefile.lean` | nested package `mounted-projection` requiring root `fuse`, `cached-projection`, and `leanin-fuse-device` by relative path and LeanIn `v0.34.2`; builds `MountedProjection` and the default `leanin-fuse-mounted-projection` executable |
| `lean-toolchain`, `lake-manifest.json` | pinned Lean `v4.35.0` and manifest with LeanIn `v0.34.2` |
| `MountedProjection.lean` | root module importing the submodules below |
| `MountedProjection/Fixture.lean` | deterministic fixture tree, backing id bindings, fetcher, and metadata source |
| `MountedProjection/Platform.lean` | per-user-scope `Backing.Adapter` registry, backing file open, ioctl transport, negotiation propagation, close-all, and aggregated counters |
| `MountedProjection/Handler.lean` | thin async `Pump.Handler` over `CachedProjection.Service.handleRequestAsync`: control lookup read on the handler `BlockingRunner`, backing-open reply rewrite and rollback, virtual direct-I/O rewrite, release routing, and handler counters |
| `MountedProjection/Control.lean` | asynchronous control-channel command grammar and application through public `Service` setup operations awaited on the pump runtime |
| `MountedProjection/Server.lean`, `ServerMain.lean` | mounted server: explicit entry executor and caller-owned carrier loop, stop-descriptor signal handlers, `Device.runMountedAsync` with `MountOptions` single pump runtime, fixture setup in `Pump.Hooks.onStart`, device-owned stop close and unmount once, report protocol, and exit status |
| `c/mounted_abi.c` | header-derived `FOPEN_DIRECT_IO` accessor compiled against the active `<linux/fuse.h>` as `extern_lib mounted_abi` |
| `client_driver.py` | client verification suite driving the built server over the mount |
| `host_blocker.sh` | unprivileged-host blocker probe for backing registration |
| `run.sh` | top-level self-contained gate: builds prerequisites, host evidence, VM pass, scope audit |
| `vm/flake.nix`, `vm/flake.lock` | nested NixOS QEMU VM flake pinned to root nixpkgs rev `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4` |
| `vm/guest_test.sh` | guest-side runner executed as root inside the VM |
| `scope_audit.sh` | read-only scope, unchanged-surface, flake-pin, absence-detector, and runtime-evidence audit |
| `stale_api_census.sh` | read-only whole-tree stale-entry and stale-claim census across the mounted and dynamic server paths |
| `mounted.contract.md`, `contracts/p7s1_*.sh` … `contracts/p7s7_*.sh` | behavior contract and scenario scripts, including the P7S7 single-runtime composition and blocking-placement composition check |

## Running

From the worktree root inside the flake dev shell:

```sh
nix develop "path:$PWD" -c bash tests/mounted/run.sh
```

`run.sh` re-executes itself through `nix develop "path:<root>"` when `lake` is absent from
`PATH`; if neither `lake` nor `nix` is available it prints
`FAIL tests/mounted/run.sh: lake is unavailable and nix is unavailable` and exits nonzero.
It prints `ok <step>` or `FAIL <step>` for each step — build the cached-projection example,
build the `leanin-fuse-device` package, build the nested server package, host evidence,
privileged VM passthrough, and scope audit — and exits `0` only when every step passes and
prints `ok tests/mounted/run.sh`. Missing tools, missing `/dev/kvm`, guest failure, timeout, or
missing evidence is an explicit nonzero failure, never a skip. Temporary trees are created
outside the repository and removed by the exit trap; no external lock helper is invoked by the
committed scripts.

Direct entry points from the worktree root inside the flake dev shell (build the server first
with `(cd tests/mounted && lake build)` for the standalone scripts):

```sh
bash tests/mounted/run.sh
bash tests/mounted/host_blocker.sh
bash tests/mounted/scope_audit.sh
bash tests/mounted/scope_audit.sh --runtime <host-evidence-log> <guest-log> <report>
bash tests/mounted/contracts/p7s7_composition.sh
```

`host_blocker.sh` is only the unprivileged-host path; it fails explicitly when the caller is
root with `CAP_SYS_ADMIN`. `client_driver.py` accepts `--server <exe>`, `--workdir <dir>`,
optional `--lib-dir <dir>`, `--loader <ld.so>`, `--report-out <path>`, and `--label <name>`
(default `mounted-vm`); it prints `ok <label>: ...` evidence lines and exits nonzero with a
loud `FAIL <label>: ...` diagnostic on any failed assertion or watchdog expiry.

## Host evidence

`run.sh` treats the host as unprivileged when `id -u` is not `0` or `CapEff` lacks
`CAP_SYS_ADMIN` (bit `0x200000`):

- **Unprivileged host** — runs `host_blocker.sh`, which re-executes itself inside
  `unshare -Urm`, starts the built server over a temporary mountpoint, cache root, control file,
  and report path, and validates the `READY` fields: `mountTool=fusermount3`, dotted-numeric
  `mountToolVersion`, negotiated `protocol=7.<minor>`, numeric `flags`/`flags2` with the
  `FUSE_PASSTHROUGH` bit (32), `maxStackDepth=1`, `passthrough=negotiated`,
  `pump=leanin-iosource`, and the reported mountpoint. A read of `backing.bin` triggers a
  backing open; the kernel refuses `FUSE_DEV_IOC_BACKING_OPEN` without initial-namespace
  `CAP_SYS_ADMIN` with `EPERM` (`errno=1`), so the server must emit
  `BLOCKED phase=backing-open errno=1 detail=<...> mountTool=fusermount3 protocol=<7.x> mountpoint=<mnt>`,
  stop, and report `DONE status=error cleanUnmount=ok` with `STATS opensBacking=0`,
  `registerFailures>=1`, and `kernelOpens=0`. The server exits nonzero, the mountpoint is
  absent from `/proc/self/mountinfo`, and no success is claimed.
- **Privileged host** — runs `client_driver.py` directly with label `mounted-host` and
  requires `READY`, `STATS` with `readsBacking=0`, `DONE status=ok cleanUnmount=ok`, and
  mountpoint-gone evidence.

The unprivileged blocker result shows the backing-open failure is reported honestly and no
success is claimed; together with the handler's direct async `Service.handleRequestAsync` path
and the absence of a `memHandler`/`Passthrough.handlerWithStats` fallback in the mounted server,
no userspace backing fallback is present, and a backing open is never served from userspace when
the ioctl fails.

## Privileged NixOS QEMU VM

The nested flake under `vm/` pins nixpkgs to the revision in root `flake.lock` and builds a
NixOS `qemu-vm` system (`virtualisation.qemu.forceAccel = true`, no disk image, 2 GiB, 2 cores,
`boot.kernelModules = [ "fuse" ]`) whose `/etc/kernel-config` is the actual booted kernel's
config file. A systemd oneshot service copies the staged guest runner and executes it as root.

`run.sh` requires `/dev/kvm` to exist and be readable and writable (there is no TCG fallback),
builds the nested flake, and stages the built server, `client_driver.py`, `vm/guest_test.sh`,
and the `ldd`-resolved shared libraries (including the dynamic loader and `libnetuv.so`) into a
host shared directory that the guest service mounts as its share. It runs the generated VM
runner under a 300-second watchdog with `LD_LIBRARY_PATH` unset.

Inside the guest, `guest_test.sh` asserts:

- `python3` and `fusermount3` are available;
- `/etc/kernel-config` has `CONFIG_FUSE_FS=(m|y)` and `CONFIG_FUSE_PASSTHROUGH=y`;
- `/dev/fuse` is a character device, `/sys/module/fuse` exists, and `fuse` is listed in
  `/proc/modules`;
- the staged server's usage preflight exits `2`;
- the staged `client_driver.py --label mounted-vm` suite passes as root over the staged dynamic
  loader and libraries.

The guest writes `status` as `0` only on success and copies the server report and log back to
the share on every path, then powers off. The host `run.sh` parses the guest
`GUEST-KERNEL-CONFIG`, `GUEST-DEVICE`, `GUEST-MODULE`, and `GUEST-PASS` markers, the
`ok mounted-vm:` `READY`/`STATS`/`DONE`/`clean-unmount` lines, and the raw report lines, and
fails on any mismatch or timeout.

## Server and report protocol

The server executable is invoked as:

```
leanin-fuse-mounted-projection <mountpoint> <cache-root> <control-path> <report-path>
```

Any other argument list prints the usage line and exits `2`. The server mounts inside
`Device.runMountedAsync` through `MountOptions` (`mountpoint`, `fsname :=
"leanin-fuse-mounted-projection"`, `writable := false`) and `fusermount3` with the package's
fixed read-only options `ro,nosuid,nodev,fsname=<fsname>`. Every report line is printed to
stdout and appended to the report file. It emits:

- `READY pid=<pid> mountTool=fusermount3 mountToolVersion=<ver> protocol=7.<minor> flags=<n> flags2=<n> maxStackDepth=1 passthrough=negotiated mountpoint=<mnt> pump=leanin-iosource` after `INIT` negotiation when `Backing.passthroughEnabled` holds; if passthrough is not negotiated, it emits `BLOCKED phase=negotiate errno=95 detail=passthrough-not-negotiated ...` and signals stop;
- `BLOCKED phase=mount ...` on mount failure, or `BLOCKED phase=backing-open errno=1 detail=<...> mountTool=fusermount3 protocol=<7.x> mountpoint=<mnt>` on the first `EPERM` backing registration failure (then signals stop);
- `CONTROL seq=<n> status=<ok|error> detail=<token>` after one control lookup;
- `COUNTERS seq=<n> <counter fields>` for the `counters` control command;
- `STATS pid=<pid> <counter fields>` with handler counters (`opensBacking`, `opensVirtual`, `readsBacking`, `readsVirtual`, `metadataRequests`, `releases`, `deniedOpens`, `registerFailures`, `releaseFailures`, `controlApplied`), aggregated per-scope adapter counters (`scopes`, `scopesNegotiated`, `kernelOpens`, `reuses`, `kernelCloses`, `closeFailures`, `adapterRegisterFailures`, `adapterReleases`, `activeEntries`, `activeHandles`), and service stats (`fetches`, `cacheHits`, `fetchFailures`, `metadataLoads`, `metadataPersists`, `readOnlyRefusals`);
- `DONE pid=<pid> status=<ok|error> cleanUnmount=<ok|failed> mountTool=fusermount3 mountToolVersion=<ver> protocol=<7.x> mountpoint=<mnt>`;
- `ERROR phase=<phase> ...` and `ERROR-DETAIL ...` startup/teardown diagnostics.

The server exits `0` only when the pump finished cleanly, the mountpoint is absent from
`/proc/self/mountinfo`, no blocker was reported, and no recorded error remains. On startup it
creates the `CachedProjection.Service` (2 blocking workers for cache work), the fixture metadata
store, the per-scope backing registry, a handler-owned `Pump.BlockingRunner` (2 workers), and the
thin async handler; it registers the fixture through public `Service` setup operations awaited
on the pump runtime in `Pump.Hooks.onStart` (a failure there is `Pump.Error.startupFailed`), and
drives the pump with `Device.runMountedAsync` on one explicit entry `LeanIn.Sched.Executor`
inside a caller-owned `LeanIn.Runtime.withCarrierLoop` / `runOn` block over the passthrough
session configuration (`FUSE_INIT_EXT`, `FUSE_PASSTHROUGH` in `flags2`, `maxStackDepth = 1`, no
writeback cache). `LeanIn.Runtime.Io.stop` stops the carrier runtime immediately after the
block, and the device owns closing the stop descriptor and unmounting once. No `Bridge`, control
executor, or second executor/carrier set exists. Control-file reads and backing adapter
open/ioctl/release callbacks run on the handler's `BlockingRunner`; pure bookkeeping and service
state steps stay inline. Pre-mount setup failure closes the stop descriptor once, uninstalls the
signal handlers, and reports `ERROR phase=startup|handler-create` without unmounting; a mount
failure reports `BLOCKED phase=mount` once and exits nonzero after shutting down the server-owned
blocking runner and service. Other teardown shuts down the handler blocking runner and closes the
service idempotently; the device has already closed the stop descriptor and unmounted.

## Fixture and control channel

`MountedProjection.Fixture` builds the tree through public `Service.putBaseEntry`,
`putShadowEntry`, and `putRemap` operations. Root entries are `.metadata.json`, `alias`,
`backing.bin`, `broken-metadata`, `docs`, `fail-fetch.bin`, `perm.txt`, `shadowed.txt`,
`small.bin`, and `virtual.txt`; `docs` lists `.metadata.json` and `readme.txt`.

| entry | kind / behavior |
| --- | --- |
| `backing.bin` | backing file, logical id `1`, declared size `262144` bytes |
| `small.bin` | backing file, logical id `2`, declared size `64` bytes |
| `fail-fetch.bin` | backing file, logical id `3`, size `64` bytes; fetcher returns typed `.io` (`EIO`, errno 5) |
| `shadowed.txt` | base backing entry logical id `4` (128 bytes) overridden by a virtual shadow containing `shadowed virtual content\n` |
| `virtual.txt` | virtual file containing `mounted projection virtual file\n`, mode `0444` |
| `docs/readme.txt` | virtual file containing `mounted projection docs readme\n` |
| `broken-metadata/.metadata.json` | directory whose metadata source returns typed `.io` (`EIO`, errno 5) |
| `perm.txt` | virtual file containing `permission controlled virtual content\n`; base mode `0o400`, uid `1000`, gid `100`; control presets `a` (same) and `b` (`0o444`, uid `2000`, gid `200`) |
| `alias/...` | remap rule `alias -> docs`, so `alias/readme.txt` and `alias/.metadata.json` resolve to the `docs` entries |
| `*/.metadata.json` | per-directory synthetic virtual file rendered from per-scope metadata at version `1` with entries `directory`, `generated-for` (`uid=<uid>,gid=<gid>`), and `metadata-version` |

Fetched backing bytes are deterministic for a request scope `(uid, gid)`, storage path, and
declared size: byte `i` is `(seed + 17*i + 1) % 251`, where `seed` folds the scope and storage
path label. There is no network, clock-dependent content, or external service.

The control channel is a host file. A client writes one non-empty command line to
`<control-path>` and then looks up a unique name `.control-apply-<seq>` in the mount root; the
handler intercepts that lookup, reads the file on its blocking pool, applies exactly one command
through public `Service` setup operations awaited on the pump runtime (no dedicated executor),
emits `CONTROL seq=<n> status=<ok|error> detail=<token>`, and replies `ENOENT`.
Commands:

- `policy-allow <path>`, `policy-deny <path> <errno>`, `policy-mode <path>` — replace the open policy override at a logical path through `Service.putPolicy`; `<errno>` is one of the `Fuse.Errno` constructor names;
- `shadow-perm <path> a|b` or `shadow-perm <path> <mode> <uid> <gid>` — replace a fixture virtual path's attributes while preserving its content (`<path>` is one of `virtual.txt`, `docs/readme.txt`, `shadowed.txt`, `perm.txt`);
- `metadata <uid> <gid> <dir> <version>` — set the deterministic metadata version for `(scope, dir)` through `Service.putMetadata`;
- `invalidate <uid> <gid> <path>`, `invalidate-scope <uid> <gid>` — call the service invalidation operations;
- `counters` — emit a `COUNTERS seq=<n> ...` snapshot without incrementing `controlApplied`.

The `CONTROL` detail token is the command name on success or one of `parse-error`,
`unknown-command`, `bad-path`, `bad-argument`, `wrong-arity`, `shadow-path-unsupported`,
`control-file-empty`, `control-file-multiple-commands`, `control-file-unreadable`, or
`service-error-<errno>` on failure. The root path is written `/`. Unique lookup names avoid
stale negative dentries; control is applied only between client steps, never during the
measurement phase.

## Client driver scenarios

`client_driver.py` starts the server over a work directory (`mnt`, `cache`, `control`, `report`,
`server.log`), waits with a bounded timeout for `READY`, and drives the tree as distinct user
scopes through libc `setfsuid`/`setfsgid` as guest root. Users are `a` (`1000:100`), `b`
(`2000:200`), `c` (`3001:3001`), `d` (`4001:4001`), `e` (`5001:5001`), and `f`
(`6001:6001`). It verifies:

- **Fixture and userspace paths** — root/`docs`/`alias` listings, exact backing, virtual,
  shadow, docs, and remapped bytes, and per-scope version-1 metadata bytes for `docs` and
  `alias` with distinct users seeing their own `uid`/`gid`;
- **Permissions between opens** — `perm.txt` and policy transitions through the control
  channel change allow/deny between opens without restarting the server; denied opens perform
  no fetch, metadata load, or cache work;
- **Per-user metadata snapshots** — updating metadata between opens gives new opens the new
  bytes while an already-open virtual handle still reads its pinned snapshot; a held fd from
  one user cannot observe another user's metadata content;
- **Shadowed and remapped userspace entries** — shadow and remap paths return the same virtual
  content for every user and are counted as virtual opens, never backing opens;
- **Cache misses, hits, and scope isolation** — a backing miss runs the fixture fetcher on the
  service's blocking pool and persists under `<cacheRoot>/users/<uid>/<gid>/...`; a second open
  in the same scope is a cache hit with no new fetch; another scope fetches independently and
  never sees the first scope's bytes or cache file; failed fetches and broken metadata return
  `EIO` and leave no valid cache entry or per-scope tree; write-intent opens fail with
  client-visible `EROFS` (errno 30) because the mount is read-only, with unchanged bytes;
  missing paths return `ENOENT` (errno 2) with no counter side effects;
- **Concurrency** — same-scope concurrent backing opens (8 threads) coalesce to one fetch and
  all read exact bytes; concurrent virtual and metadata opens across users succeed; held
  cross-scope backing opens follow the kernel rule described below; counters and active
  entries/handles stay balanced;
- **Clean shutdown** — `SIGTERM` stops the server, `STATS` reports `readsBacking=0`,
  `kernelCloses == kernelOpens`, zero active entries/handles, and `DONE` reports
  `status=ok cleanUnmount=ok`; the mountpoint is gone from `/proc/self/mountinfo`;
- **Measurements** — a dedicated measurement phase with no control lookups (its control sequence
  is unchanged across the phase, and every `METRIC` record carries `control-delta=0`) emits
  `ok <label>: METRIC` records:
  - `kind=latency phase=measurement` for `target=virtual-operation` (`method=stat`),
    `target=virtual-userspace` (`method=open-read-close`), `target=metadata`
    (`method=open-read-close`), and `target=backing-passthrough` (`method=open-close`), with
    `samples`, `p50_us`, `p95_us`, `mean_us`, and `max_us`;
  - `kind=throughput phase=measurement` for `target=backing-passthrough` and
    `target=virtual-userspace`, with `bytes`, `iterations`, `elapsed_ns`, `mib_per_sec`
    (`method=os.read`), and `exact=1`;
  - `kind=control-throughput phase=measurement` for `target=virtual` and `target=backing`,
    with `ops`, `elapsed_ns`, and `ops_per_sec` (`method=open-close`).

  The phase's counter deltas are checked against the expected open/release/virtual-read/cache
  relations, with no fetch, metadata, or denial changes, balanced kernel open/close counts, zero
  active entries/handles, and no leaked file descriptors. No absolute performance threshold is
  asserted.

Each scenario prints one `ok <label>: ...` line after its assertions pass, so any assertion
failure prints `FAIL <label>: ...` and exits nonzero. Client-side `threading.Thread` is used
only to issue concurrent client opens; the server and device shim create no threads.

## Kernel and platform behavior

- **Initial-namespace capability.** `FUSE_DEV_IOC_BACKING_OPEN` and
  `FUSE_DEV_IOC_BACKING_CLOSE` require `CAP_SYS_ADMIN` in the initial user namespace. An
  unprivileged host or user namespace therefore observes `EPERM` (`errno=1`), reported in the
  exact `BLOCKED phase=backing-open errno=1 detail=...` line; the suite never masks the errno
  and never serves backing bytes from userspace.
- **One active backing handle per inode.** Kernel FUSE passthrough allows only one active
  backing handle (backing id) per FUSE inode at a time. Because each user scope has its own
  cached backing file and adapter, holding one scope's backing handle open on a node and opening
  the same node from another scope deterministically returns `EIO` (errno 5) to the second
  client open (the kernel also issues the rejected-open release); the daemon's registrations
  and releases remain balanced, no cross-scope bytes are returned, same-scope opens reuse the
  backing id and succeed, and a retry after the first handle closes succeeds. The suite asserts
  this kernel behavior rather than hiding it with a fallback or lifetime serialization.
- **Virtual direct I/O.** Successful virtual opens are rewritten to
  `openFlags = FOPEN_DIRECT_IO`, read from `<linux/fuse.h>` through the local `mounted_abi`
  fixture, and keep `backingId = 0`. Direct I/O bypasses the shared kernel inode page cache so
  each open handle's pinned virtual snapshot and each user's `.metadata.json` content are read
  through the service handle instead of an inode page cache shared across opens or users.
  Backing opens reply `openFlags = FOPEN_PASSTHROUGH` with the kernel backing id and their data
  reads stay in the kernel (`readsBacking=0`).
- **Per-scope backing adapters.** `Backing.Adapter` keys registrations per FUSE node, so the
  harness creates one adapter per `(uid, gid)` scope lazily. Its `Platform.openBacking` maps the
  fixture's logical-id key to the storage path and opens that scope's persistent cached file
  through `CachedProjection.cachePath? config scope storagePath` and `Shim.openReadOnly`; its
  `ioctl` uses the live fuse `Source` captured in `Pump.Hooks.onFuseSource`. Negotiation is
  propagated from `onNegotiated` to existing and later adapters, `onBeforeClose` calls `closeAll`
  on every adapter while the fuse source is live, and releases route through a handler-held
  fh-to-scope mapping. A failed registration rolls back the service handle through a synthetic
  release request, counts `registerFailures`, and returns the mapped errno.
- **Mount options.** The server passes `MountOptions` (`fsname :=
  "leanin-fuse-mounted-projection"`, `writable := false`) to `Device.runMountedAsync`, which
  mounts read-only through `fusermount3` with
  `ro,nosuid,nodev,fsname=leanin-fuse-mounted-projection`; the read-only option is behaviorally
  checked by client-visible `EROFS` refusals.

## Library gaps recorded by this suite

The suite stays inside `tests/mounted/` and works around the remaining missing or under-specified
public primitives without modifying the library or example packages:

1. **Generic service handler with per-scope adapters.** `LeanInFuseDevice.Passthrough.handlerWithStats`
   wraps a `Fuse.Mem.State` and one `Backing.Adapter`; it cannot compose a
   `CachedProjection.Service` with per-user backing adapters. The suite implements its own thin
   async `Pump.Handler` over `Service.handleRequestAsync` and a per-scope adapter registry.
2. **No user-scope dimension in backing adapters.** `Backing.Adapter` keys registrations per
   `nodeId` and `Platform.openBacking` receives only the logical-id key, so the adapter API
   cannot select a per-scope cached file; one adapter per `(uid, gid)` scope plus an fh-to-scope
   map and protocol propagation live in the harness.
3. **No scope-selection hook or automatic per-inode backing arbitration.** The adapter surface now
   documents the kernel rule that only one active backing handle is allowed per FUSE inode and
   that overlapping different-scope backing opens on a held node return `EIO`; `Backing.Adapter`
   still keys per node with no user-scope dimension, so the suite creates one adapter per scope,
   accepts the `EIO` behavior, and checks balance, isolation, and retry after close instead of
  adding a fallback.

   The earlier lack of a header-derived `FOPEN_DIRECT_IO` accessor is closed in the device package
   (`Shim.Abi.fopenDirectIo`); this suite keeps its independent `c/mounted_abi.c` fixture against
   the active `<linux/fuse.h>` and rewrites successful virtual opens to `openFlags =
   FOPEN_DIRECT_IO` with `backingId = 0`.

## Scope audit

`scope_audit.sh` is read-only and runs from the worktree root (`bash tests/mounted/scope_audit.sh`).
Static mode (44 checks) verifies that base revision
`6f29202a51a36c50854e838c79f494f60e66fe84` (the main v0.3.1 integration base) is reachable,
every changed or untracked path relative to base is inside the combined permitted change
prefixes (the core `Fuse/` modules, package and example surfaces, the write-support example and
test suites, the dynamic and integration surfaces, mounted extended-operation verification in
`tests/extended-mounted/`, the shared `tests/dynamic.contract.md` and
`tests/projection.contract.md` contracts, and the documentation and audit files),
remaining shared surfaces (`Fuse.lean`, unchanged paths outside the permitted prefixes, flake
files, Lake files, LICENSE/NOTICE, and toolchain) are byte-unchanged, the nested
VM flake ref and lock equal the root nixpkgs rev, and symmetric detectors with affirmative
controls confirm no server/package thread mechanisms, no `memHandler`/`Passthrough.handlerWithStats`
fallback in the server, an async `Service.handleRequestAsync` handler read branch with no cache
reads, no bridge, control-module executor, `Runtime.Handle.submit`, or `startCarriers` in the
mounted server or example, no `Sched.Executor` in the mounted example, no P7 names in packages or
examples, no masked `EPERM`, no external lock token in runner scripts, no skip commands, no
critical `|| true` masking, no `eprintln` in runner scripts, no server sleep or `/dev/fuse`
access, the guest `/dev/fuse` check, and the server composition anchors (exactly one
`LeanIn.Sched.Executor.new`, `withCarrierLoop`, `runOn`, `Io.stop`, `Device.runMountedAsync`,
`MountOptions`, `stop.installSignalHandlers`, `Pump.Hooks` `onStart`/`onBeforeClose`,
`onFuseSource`, `Backing.passthroughSessionConfig`/`Enabled`, `Pump`/`Source`, the async
`Service.handleRequestAsync` handler, and no removed mount/source/descriptor/pump/adapter entry
points or direct mount/unmount or post-run stop close). It also confirms `git status` is
byte-identical before and after the audit.

`--runtime <host-log> <guest-log> <report>` adds 18 runtime-evidence checks (62 total) against
the current run's files: host blocker or privileged-host outcome, guest kernel config, guest
device/module, guest `READY` fields and `flags2` passthrough bit, guest `STATS` safety and
kernel balance, required `METRIC` record shapes with zero control deltas and unchanged
measurement control sequence, guest `DONE`/clean-unmount/`GUEST-PASS`, and report `READY`/
`STATS`/`DONE` fields, safety, and release balance. It exits `0` with `ok SCOPE (<n> checks)`
only when every check passes and leaves the repository unchanged.

`contracts/p7s7_composition.sh` is the read-only P7S7 composition check. It verifies through
file scans and affirmative/clean detector controls that the mounted handler, control module, and
server compose `Service.handleRequestAsync` on the pump runtime with exactly one explicit entry
`LeanIn.Sched.Executor` and caller-owned carrier loop (`withCarrierLoop`/`runOn`/`Io.stop`) and
no second executor or carrier set, that `Device.runMountedAsync` and `MountOptions` drive the
mount and pump with `Pump.Hooks.onStart` registering the fixture, that control-file reads and
backing adapter open/ioctl/release run through the handler's `BlockingRunner`, and that no
bridge, control-module executor, removed mount/source/descriptor/pump/adapter entry point, or
direct mount/unmount appears.

`stale_api_census.sh` is the read-only whole-tree stale-entry and stale-claim census. Run
`bash tests/mounted/stale_api_census.sh` from the worktree root; set
`LEANIN_FUSE_CENSUS_ROOT` to scan another tree such as an extracted base archive and
`LEANIN_FUSE_CENSUS_BASE` to select the base revision for the affirmative base observation
(default `09ad16e`). It scans the tree excluding `.git`, `.lake`, and build artifacts, requires
zero matches for removed mount/source/descriptor/pump/adapter entry points and stale
documentation count/range claims in `tests/mounted/`, `tests/writable-mounted/`,
`tests/extended-mounted/`, and `tests/dynamic/`, reports outside matches against a narrow
approved-context allowlist, runs affirmative and clean controls for every detector, and checks
explicit-runtime anchors in all six server files (exactly one `LeanIn.Sched.Executor.new`,
`withCarrierLoop`, `LeanIn.Runtime.runOn`, `LeanIn.Runtime.Io.stop`,
`Device.runMountedAsync`, `Device.MountOptions`, `stop.installSignalHandlers`, no post-run
`stop.close`, no control-module executor, and no extra carrier set). Its temporary fixtures live
outside the repository and its git status is unchanged; it is standalone and leaves the
`scope_audit.sh` check counts unchanged.

Mounted extended-operation verification lives in `tests/extended-mounted/` and shares these
privilege semantics: the unprivileged host reports the exact `CAP_SYS_ADMIN`/`EPERM`
backing-registration blocker while continuing userspace extended operations, and the privileged
NixOS QEMU guest-root run proves kernel read and write passthrough with the host-visible backing
bytes unchanged on the blocked path.
