# Mounted dynamic projection behavior scenarios

Behavior of the mounted dynamic projection server and verification runner in `tests/dynamic/`,
expressed through the public boundary of `bash tests/dynamic/run.sh` and
`tests/dynamic/client_driver.py` driving the built `leanin-fuse-dynamic-mount` server executable
over a live `/dev/fuse` mount via `fusermount3` and the deterministic fixture provider in
`DynamicMounted.Fixture`.

Each scenario names its actor, the external boundary it crosses, the observable state and actions,
the relation that must hold, and the requirement intent. All scenarios are classified `new
surface` at the nominated pre-slice revision `c494d6c`, which has no script, driver, server, or
mounted dynamic package under `tests/dynamic/`; no reconstruction cut is staged.

---

### DYNMNT1

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) running
  the committed mounted dynamic verification runner from the worktree root inside the flake dev
  shell.
- **Boundary:** `bash tests/dynamic/run.sh` (its `unshare -Urm` self-wrap for unprivileged
  callers, the built `tests/dynamic/.lake/build/bin/leanin-fuse-dynamic-mount` server, the live
  FUSE mount through `fusermount3`, the server's machine-readable `READY`/`STATS`/`DONE` report
  lines, `/proc/self/mountinfo`, and the runner's exit status and cleanup trap).
- **Given:** the `tests/dynamic` nested package built with its server executable and deterministic
  contract check executable; a host with `/dev/fuse`, `fusermount3`, and working
  `unshare -Urm`; the caller unprivileged in the initial namespace; temporary run directory,
  mountpoint, control file, and report under `${TMPDIR:-/tmp}` outside the repository.
- **When:** run `bash tests/dynamic/run.sh` from the worktree root inside the flake dev shell.
- **Then:**
  1. the runner exits `0` and prints `ok` for each step (`build leanin-fuse package`,
     `build leanin-fuse-device package`, `build dynamic mounted package`,
     `deterministic dynamic check`, `mounted dynamic driver`, `tests/dynamic/run.sh`);
  2. the server's `READY` line binds `pid` to the running server process, `mountTool=fusermount3`,
     a dotted-numeric `mountToolVersion`, `protocol=7.<minor>`, numeric `flags`, `flags2`, and
     `maxStackDepth`, `notifications=negotiated` when the negotiated minor is at least 12 (or
     `unsupported` otherwise), `pump=leanin-iosource`, and `mountpoint` equal to the created
     temporary mountpoint;
  3. after the client driver sends `SIGTERM` the server exits `0` and reports `DONE` with
     `status=ok`, `cleanUnmount=ok`, and `mountTool`, `mountToolVersion`, `protocol`, and
     `mountpoint` matching `READY`;
  4. after the driver returns, the mountpoint is absent from `/proc/self/mountinfo`;
  5. the runner's cleanup trap leaves no mounted path or temporary tree behind on every exit path,
     including failure paths.
- **Why:** so a live mounted dynamic server starts, negotiates the protocol and notification
  capability, reports enough to bind the run, and stops and unmounts cleanly without residue.

### DYNMNT2

- **Actor:** an unprivileged host user running the mounted dynamic verification runner or server
  on a host where a required privilege or mount capability is unavailable or refused.
- **Boundary:** `bash tests/dynamic/run.sh` (`unshare -Urm` self-wrap and its `BLOCKED`/
  `FAIL` lines and exit status), the built `leanin-fuse-dynamic-mount` server's `BLOCKED`/`DONE`
  report lines and exit status, the mount helper invocation through `fusermount3` inside
  `Device.runMountedAsync`, and the runner's cleanup trap.
- **Given:** deterministic blocker probes with a missing or failing `unshare`, a server run where
  `/dev/fuse` is unavailable, and a server run where `fusermount3` is stubbed to fail so the
  `Device.runMountedAsync` mount is refused; temporary run directories outside the repository.
- **When:** invoke the runner with `unshare` unavailable or failing; invoke the server when
  `/dev/fuse` cannot be opened; invoke the server with a failing `fusermount3` helper.
- **Then:**
  1. when `unshare` is unavailable or fails, the runner prints an exact
     `BLOCKED phase=unshare errno=<actual nonzero errno or 127> detail=<non-empty detail> ...`
     line and exits nonzero without printing `READY` or `ok tests/dynamic/run.sh`;
  2. when `/dev/fuse` is unavailable, the server prints
     `BLOCKED phase=open-fuse errno=2 detail=/dev/fuse is unavailable ...` and exits nonzero;
  3. when the mount helper is refused, the server prints
     `BLOCKED phase=mount errno=<derived shim errno> detail=<exact device mount detail>
     mountTool=fusermount3 ...` and exits nonzero;
  4. no mount failure is skipped or reported as success (`ok`/`READY`/`DONE status=ok` absent on
     the blocked path), and `DONE` on a server blocker has `status=error` with `cleanUnmount=ok`;
  5. the run cleans up any partial mount and removes its temporary trees on every blocked path.
- **Why:** so a host without privilege, `/dev/fuse`, or a working mount helper receives the exact
  blocker diagnosis and nonzero exit rather than a masked or skipped pass.

### DYNMNT3

- **Actor:** an unprivileged host user running the mounted dynamic client driver against the live
  `leanin-fuse-dynamic-mount` server over `/dev/fuse` and `fusermount3`.
- **Boundary:** the mounted filesystem at the temporary mountpoint, the control file lookup
  channel (`.control-apply-<seq>` awaited asynchronously on the pump runtime and returning
  `ENOENT`), the server `REFRESH`/`CACHE`/`STATE` report lines, `/proc/self/mountinfo`, and the
  driver's `ok`/`FAIL` lines and exit status.
- **Given:** a freshly mounted server serving the deterministic base fixture: root listing
  `[.metadata.json, dir]` and `dir` listing `[.metadata.json, change.txt, keep.txt, remove.txt]`
  with exact bytes `keep-v1\n`, `change-v1\n`, `remove-v1\n`, root metadata v1, and dir metadata
  v1; pre-opened read-only file descriptors for `dir/change.txt` and `dir/remove.txt`.
- **When:** the driver applies control command `refresh-basic` through the control lookup channel
  and observes the mount and report lines before and after, without remounting.
- **Then:**
  1. the `REFRESH` report line binds `generation=1`, `changed=3`, `removed=1`, and
     `invalidations=7`;
  2. the new root listing is exactly `[.metadata.json, added.txt, dir]` and the new `dir` listing
     is exactly `[.metadata.json, change.txt, keep.txt]`;
  3. new open of `added.txt` returns exact `added-v1\n` bytes;
  4. `stat`/open of the removed path `dir/remove.txt` fails with `ENOENT`;
  5. the pre-opened `change.txt` and `remove.txt` descriptors keep their old inodes and exact
     pinned `change-v1\n` / `remove-v1\n` bytes;
  6. the driver's `pinned-handles` line binds the old and new change inodes, the old and new
     metadata inodes, and reports `added=1 removed=1 metadata-v2=1`.
- **Why:** so additions, removals, changed content, and metadata updates appear atomically on the
  live mount while already-open handles remain pinned to their original content and identity.

### DYNMNT4

- **Actor:** an unprivileged host user opening and reading changed and unchanged paths on the live
  mounted dynamic filesystem before and after a control refresh.
- **Boundary:** the mounted filesystem content and inode identity through ordinary open/read/stat
  calls, the server `STATE` report line, and the driver's assertions and exit status.
- **Given:** the pre-refresh fixture with `dir/change.txt` content `change-v1\n` and
  `dir/keep.txt` content `keep-v1\n`, an open descriptor to `dir/change.txt`, and the changed
  fixture installed by `refresh-basic` with `dir/change.txt` content `change-v2-extended\n`.
- **When:** after `refresh-basic`, open and read `dir/change.txt` and `dir/keep.txt`, inspect the
  old descriptor, and observe the server `STATE` line.
- **Then:**
  1. a new open of `dir/change.txt` returns exact `change-v2-extended\n` bytes and an inode
     distinct from the old `dir/change.txt` inode;
  2. the old pre-opened descriptor keeps exact `change-v1\n` bytes and its old inode;
  3. the unchanged `dir/keep.txt` retains exact `keep-v1\n` content and its original node/inode;
  4. the `STATE`/observe report binds `retiredCount ≥ 1`, the changed path's `changeNode` equal to
     the newly observed `dir/change.txt` inode, and the unchanged keep node equal to the original
     keep inode.
- **Why:** so changed content rebinds to a fresh node id while prior handles and unchanged nodes
  keep their old identity and content.

### DYNMNT5

- **Actor:** an unprivileged host user opening virtual `.metadata.json` files on the live mounted
  dynamic filesystem before and after a control refresh.
- **Boundary:** the mounted `.metadata.json` virtual files, their byte content and inode identity,
  the server `STATE` report line, and the driver's assertions and exit status.
- **Given:** the pre-refresh fixture with root `.metadata.json` and `dir/.metadata.json` at
  version 1, a pre-opened descriptor for `dir/.metadata.json`, and the changed fixture advancing
  only the primary scope's `dir` metadata to version 2 while root metadata and the secondary scope
  retain version 1.
- **When:** after `refresh-basic`, read the pre-opened `dir/.metadata.json` descriptor, open and
  read `dir/.metadata.json` and root `.metadata.json` anew, and observe the `STATE` line.
- **Then:**
  1. the pre-opened `dir/.metadata.json` descriptor keeps exact version 1 content after the
     refresh;
  2. a new open of `dir/.metadata.json` returns exact version 2 JSON (`"version":2` with the
     changed entries) and a new inode distinct from the old descriptor's inode;
  3. the unchanged root `.metadata.json` still returns exact version 1 content;
  4. `STATE` reports `metadataPrimary=2` and `metadataSecondary=1`, binding the primary changed
     scope to version 2 and the secondary scope retaining version 1.
- **Why:** so virtual metadata files update on fresh opens with new identity while pinned handles
  and unchanged scopes retain their original version.

### DYNMNT6

- **Actor:** an unprivileged host user issuing generation-checked cache fill and observe control
  commands to the live mounted dynamic server.
- **Boundary:** the control lookup channel (awaited asynchronously on the pump runtime) and server
  `CACHE` and `STATE` and `STATS` report lines, the state cell snapshot generation and per-path
  cache entries, and the driver's assertions and exit status.
- **Given:** the freshly mounted fixture at generation 0, and the changed fixture installed by one
  `refresh-basic`.
- **When:** before refresh apply `cache-fill 0 dir/keep.txt 1` and
  `cache-fill 0 dir/change.txt 1`; after refresh apply `cache-observe dir/keep.txt`,
  `cache-observe dir/change.txt`, `cache-fill 0 dir/change.txt 2`,
  `cache-fill 1 dir/change.txt 2`, and `observe`; then stop the server and read `STATS`.
- **Then:**
  1. both pre-refresh fills return `accepted=true`, `generation=0`, and `entry=1/0`;
  2. after refresh, `cache-observe dir/keep.txt` is `generation=1 entry=1/0` (retained) and
     `cache-observe dir/change.txt` is `generation=1 entry=none` (invalidated);
  3. stale `cache-fill 0 dir/change.txt 2` returns `accepted=false generation=1 entry=none`;
     current `cache-fill 1 dir/change.txt 2` returns `accepted=true generation=1 entry=2/1`;
  4. `STATE` reports `generation=1`, `metadataPrimary=2`, `metadataSecondary=1`,
     `removedNode=none`, bound keep/change/added node ids matching the observed inodes, and
     `retiredCount ≥ 1`;
  5. final `STATS` has `generation=1`, `refreshes ≥ 1`, `cacheRejects ≥ 1`, and
     `cacheAccepts ≥ 2`.
- **Why:** so cache entries are invalidated only for changed paths in the refreshed scope and
  fills are gated by the observed generation rather than resurrecting stale content.

### DYNMNT7

- **Actor:** eight concurrent host worker threads listing the mounted root and reading pinned
  descriptors while another control operation performs a live refresh.
- **Boundary:** the mounted root listing, pre-opened `change.txt` and `remove.txt` descriptors,
  root `.metadata.json` reads, the server `REFRESH` report line, and the driver's assertions and
  exit status.
- **Given:** a live mounted fixture, pre-opened descriptors for `dir/change.txt` and
  `dir/remove.txt`, and eight worker threads repeatedly calling `listdir` on the mountpoint and
  `pread` on the pinned descriptors plus reading root `.metadata.json` while `refresh-basic` is
  applied; bounded wait with explicit failure on timeout, no wall-clock claims.
- **When:** start the eight workers, apply `refresh-basic` through the control channel, stop the
  workers, and inspect every recorded observation and the `REFRESH` line.
- **Then:**
  1. every observed root listing is exactly the complete old set `[.metadata.json, dir]` or the
     complete new set `[.metadata.json, added.txt, dir]`, never a mixture;
  2. every pinned `change.txt` read is exact `change-v1\n` and every pinned `remove.txt` read is
     exact `remove-v1\n`;
  3. every root metadata read is exact version 1 content or, where recorded, `<enoent>`;
  4. the workers record no errors, at least one listing is observed, and `REFRESH` reports
     `generation=1` and `invalidations=7`;
  5. no remount occurs.
- **Why:** so concurrent readers and listers observe only whole old or whole new snapshots across a
  live refresh without torn listings or content.

### DYNMNT8

- **Actor:** an unprivileged host user verifying that derived invalidation notifications are
  delivered through the pump's complete-frame IoSource write path and reflect on the live mount.
- **Boundary:** the live mounted filesystem before and after `refresh-basic`, the server `REFRESH`
  and `STATS` notification fields, the `READY` negotiation status, and the driver's assertions and
  exit status.
- **Given:** a live mounted dynamic server with negotiated protocol minor (12 or greater yielding
  `notifications=negotiated`, or a minor below 12 yielding `notifications=unsupported`) and the
  deterministic base-to-changed fixture refresh.
- **When:** apply `refresh-basic` and observe the `REFRESH` line, the live mount's new listing,
  removed path `ENOENT`, new metadata content, and the final `STATS` line.
- **Then:**
  1. `REFRESH` reports `invalidations=7`, deriving 3 entry invalidations and 4 inode invalidations
     from the old bindings;
  2. when `notifications=negotiated`, `REFRESH` reports `emitted=7` and `suppressed=0`, and
     `STATS` reports `notificationsEmitted ≥ 1` and `notifications=negotiated`;
  3. the live mount reflects the new snapshot without remount: the new listing, removed path
     `ENOENT`, and new metadata content as in DYNMNT3–5, demonstrating the kernel accepted and
     applied the corrected entry and inode notification frames through the pump's complete-frame
     writer;
  4. if negotiated notifications are unsupported (minor below 12), `REFRESH` reports `emitted=0`
     and `suppressed=7`, and zero-validity revalidation still yields the observable update;
  5. the connection does not drop and no `EINVAL` write failure occurs.
- **Why:** so the corrected kernel-entry and inode notification frames are validated, emitted
  through the ordered complete-frame write path, accepted by the kernel, and the live mount
  reflects the refreshed snapshot without a remount.

# References

- `tests/dynamic/run.sh` — mounted dynamic verification runner and blocker reporting.
- `tests/dynamic/client_driver.py` — client driver for the scenario assertions above.
- `tests/dynamic/DynamicMounted/Fixture.lean` — deterministic base and changed fixture profiles.
- `tests/dynamic/DynamicMounted/Server.lean` — mounted server, report protocol, and blockers.
- `tests/dynamic/BlockerCheck.sh` — deterministic blocker-path probe for DYNMNT2 where applicable.
