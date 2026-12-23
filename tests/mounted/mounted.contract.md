# Mounted cached-projection composition behavior contract

Behavior of the mounted cached-projection server and host-blocker probe under
`tests/mounted/`, expressed through the public `tests/mounted/host_blocker.sh` boundary, the
built `leanin-fuse-mounted-projection` server executable over `/dev/fuse` and `fusermount3`, the
deterministic fixture tree in `MountedProjection.Fixture`, the synchronous control lookup channel,
the machine-readable report lines (`READY`, `CONTROL`, `BLOCKED`, `STATS`, `DONE`), and
`/proc/self/mountinfo`.

Each scenario names its actor, the external boundary it crosses, the observable state and
actions, the relation that must hold, and the requirement intent.

---

### P7S1A

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the committed host-blocker script from the worktree root inside the flake dev shell after the
  nested package is built.
- **Boundary:** `bash tests/mounted/host_blocker.sh` (its `unshare -Urm` self-wrap, the built
  `tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection` server, the mounted read-only
  tree, the server's `READY`/`BLOCKED`/`STATS`/`DONE` report lines, and
  `/proc/self/mountinfo`). The script is the external boundary; the mounted FUSE device and
  `fusermount3` are real OS interfaces, not mocks.
- **Given:** the nested package built (`lake build leanin-fuse-mounted-projection`), a host with
  `/dev/fuse`, `fusermount3`, and user namespaces, and the caller unprivileged in the initial
  namespace; a temporary mountpoint, cache root, control file, and report path created by the
  script under `${TMPDIR:-/tmp}` outside the repository; deterministic fixture content in
  `MountedProjection.Fixture`.
- **When:** the contract script runs `bash tests/mounted/host_blocker.sh` from the worktree root.
- **Then:**
  1. the script exits `0` and emits the parsed `host-blocker:` summary line plus exactly one
     `ok host-blocker:` line each for `BLOCKED`, `DONE`, and `STATS`;
  2. from the parsed `host-blocker:` summary: `mountTool=fusermount3`; `mountToolVersion` is
     dotted-numeric; `protocol` is `7.<minor>`; `flags` and `flags2` are decimal; the negotiated
     `flags2` carries the `FUSE_PASSTHROUGH` bit 32 (`(flags2 & 32) != 0`); `maxStackDepth=1`;
     `passthrough=negotiated`; and `mountpoint` is the temporary path created by the script under
     `${TMPDIR:-/tmp}/leanin-fuse-mounted-blocker.*/mnt`, outside the repository;
  3. the echoed `BLOCKED` line parses as `phase=backing-open`, `errno=1`, non-empty `detail`
     equal to `registering backing file for logical id 1 failed: errno 1`,
     `mountTool=fusermount3`, and `protocol` and `mountpoint` equal to the summary's values;
  4. the echoed `DONE` line has `status=error` (not `ok`), `cleanUnmount=ok`, and `mountTool`,
     `mountToolVersion`, `protocol`, and `mountpoint` equal to the summary's values;
  5. the echoed `STATS` line has `opensBacking=0`, `registerFailures=1`, and `kernelOpens=0`; no
     line reports mounted success (`READY` is not a success claim for the blocked open, and `DONE
     status=ok` is absent);
  6. after the script returns, no `/proc/self/mountinfo` entry contains the script's temporary
     mountpoint prefix `/leanin-fuse-mounted-blocker.`, and the script left no process behind
     that still owns the mount;
  7. the cleanup trap unmounts and removes the temporary tree on every exit path.
- **Why:** the unprivileged host cannot perform `FUSE_DEV_IOC_BACKING_OPEN` without
  initial-namespace `CAP_SYS_ADMIN`; the suite must report that exact EPERM honestly, unmount
  cleanly, and never present a fallback as mounted passthrough success.

### P7S1B

- **Actor:** an unprivileged-host process inside a user/mount namespace (`unshare -Urm`) driving
  the built `tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection` server and its mounted
  tree.
- **Boundary:** the built server executable on `/dev/fuse` + `fusermount3` with arguments
  `<mountpoint> <cache-root> <control-path> <report-path>`; the client-visible mounted paths
  (listing, virtual/shadowed/remapped/metadata files, control lookup names, and `backing.bin`);
  and the server's report-file lines (`READY`, `CONTROL`, `BLOCKED`, `STATS`, `DONE`). No private
  field or internal call is read: every assertion is on client-visible filesystem responses, the
  report lines, exit status, and mountinfo.
- **Given:** the server built
  (`tests/mounted/.lake/build/bin/leanin-fuse-mounted-projection`); an unprivileged host with
  `/dev/fuse`, `fusermount3`, `unshare`, and `python3`; the scenario script self-wraps in
  `unshare -Urm` before mounting/starting clients and runs the already-built binary directly with
  the nested LeanIn `LD_LIBRARY_PATH` (no `lake` build inside the userns); temporary mountpoint,
  cache root, control file, and report outside the repository; deterministic fixture tree,
  fetcher, metadata source, and default per-user metadata version in
  `MountedProjection.Fixture`.
- **When:** the scenario script invokes
  `bash tests/mounted/contracts/p7s1_mounted_composition.sh` from the worktree root, which (inside
  the userns) starts the server, waits for `READY`, performs the client observations and
  unique-name control lookups for two `Service.putPolicy` commands, triggers one backing open,
  and stops the server through its own `BLOCKED`/stop path.
- **Then:**
  1. **READY:** the report contains
     `READY pid=<numeric> mountTool=fusermount3 mountToolVersion=<dotted> protocol=7.<minor>
     flags=<decimal> flags2=<decimal> maxStackDepth=1 passthrough=negotiated mountpoint=<mnt>
     pump=leanin-iosource`; the reported `pid` binds to the started server process; `(flags2 & 32)`
     is nonzero; and all `mountpoint`/`protocol` fields bind to the same run;
  2. **fixture tree:** root listing equals the exact fixture entry set `docs`, `alias`,
     `virtual.txt`, `backing.bin`, `small.bin`, `fail-fetch.bin`, `shadowed.txt`,
     `broken-metadata`, `perm.txt`, and `.metadata.json`; `docs` listing includes `readme.txt` and
     `.metadata.json`; `alias` resolves to the same listing as `docs`;
  3. **userspace content:** reading `virtual.txt`, `shadowed.txt`, `docs/readme.txt`, and
     `alias/readme.txt` returns byte-exact fixture content (`MountedProjection.Fixture`'s
     `virtualBytes`, `shadowVirtualBytes`, and `docsReadmeBytes` twice respectively);
  4. **per-scope metadata:** parsing `docs/.metadata.json` and `alias/.metadata.json` as JSON
     binds `version == 1`, entries `directory == "docs"`, `generated-for == "uid=<uid>,gid=<gid>"`
     for the client's actual `uid`/`gid` in the userns, and `metadata-version == "1"`; the two
     files' bytes are equal (both resolve to storage dir `docs`);
  5. **control channel:** writing `policy-deny docs/readme.txt perm` to the control file and
     `os.stat`-ing the unique root lookup `.control-apply-1` yields `ENOENT`, appends
     `CONTROL seq=1 status=ok detail=policy-deny`, and the next open of `docs/readme.txt` fails with
     `EPERM`; writing `policy-mode docs/readme.txt` and triggering `.control-apply-2` appends
     `CONTROL seq=2 status=ok detail=policy-mode`, and the next open/read of `docs/readme.txt`
     returns the exact bytes again;
  6. **no-fallback backing refusal:** a client open/read attempt on `backing.bin` returns an error
     (`EPERM`), not backing data; the report appends exactly one line
     `BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1 failed:
     errno 1 mountTool=fusermount3 protocol=<READY.protocol> mountpoint=<mnt>`; `CONTROL`/`READY`
     lines do not report backing success;
  7. **clean stop and stats:** the server exits nonzero; `DONE` has `status=error`,
     `cleanUnmount=ok`, and `mountTool`/`mountToolVersion`/`protocol`/`mountpoint` equal to
     `READY`; `STATS` parses with `opensBacking=0`, `registerFailures=1`, `kernelOpens=0`,
     `kernelCloses=0`, `closeFailures=0`, `activeEntries=0`, `activeHandles=0`, `readsBacking=0`,
     `controlApplied=2`, `scopes=1`, `scopesNegotiated=1`, `adapterRegisterFailures=1`,
     `fetches>=1`, `fetchFailures=0`, `opensVirtual>=4`, `readsVirtual>=4`, `metadataRequests>0`;
     the per-scope cache path `<cacheRoot>/users/<uid>/<gid>/backing.bin` exists with size equal to
     `MountedProjection.Fixture.backingLargeSize` (262144); the mountpoint is absent from
     `/proc/self/mountinfo` after exit; no `DONE status=ok` line is present;
  8. **cleanup:** the cleanup trap leaves no server process or mounted path behind on any exit
     path.
- **Why:** the host blocker alone does not exercise the mounted cached-projection fixture, control
  lookup channel, or no-fallback client error; this scenario pins those observable boundaries on
  the unprivileged host without requiring privileged kernel backing-open success.
