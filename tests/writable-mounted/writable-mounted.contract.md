# Mounted writable-projection composition behavior contract

Behavior of the nested `writable-mounted` package, its projection server executable, the host
projection suite, and the top-level writable-mounted gate under `tests/writable-mounted/`,
expressed through the public `tests/writable-mounted/run.sh` and `host_suite.sh` script
boundaries, the built `tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted`
server executable over `/dev/fuse` and `fusermount3`, the mounted paths `virtual.txt` and
`notes.txt`, the file-backed remote record and per-user cache files under the temporary state
root, the relayed `ok writable-mounted-host:` evidence lines, and `/proc/self/mountinfo`.

Each scenario names its actor, the external boundary it crosses, the observable state and
actions, the relation that must hold, and the requirement intent.

---

### WM1

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) and
  builder/caller of the `tests/writable-mounted/` package and scripts from the worktree root
  inside the flake dev shell.
- **Boundary:** the nested Lake package build in `tests/writable-mounted/`, the built executable
  `tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted` invoked with invalid
  argument lists, and `tests/writable-mounted/host_suite.sh` invoked with a temporary
  `LEANIN_FUSE_WORKTREE` pointing at an empty temp root (missing built server prerequisite).
  These are public script/executable boundaries; no private module field is inspected.
- **Given:** the worktree with `tests/writable-mounted/` present; a flake dev shell providing
  `lake`, `nix`, `python3`, `fusermount3`, and `unshare`; a temporary directory created outside
  the repository by the contract script.
- **When:** the scenario runs `(cd tests/writable-mounted && lake build)` from the worktree root,
  then invokes the built server with no arguments and with an unknown mode/arity using
  `LD_LIBRARY_PATH` pointing at the nested package's LeanIn build library directories, and
  invokes `LEANIN_FUSE_WORKTREE="$tmp/missing" bash tests/writable-mounted/host_suite.sh` under a
  bounded watchdog.
- **Then:**
  1. `lake build` in `tests/writable-mounted` exits `0` and produces an executable
     `tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted` (the file exists and
     is executable);
  2. each invalid server invocation exits exactly `2` and writes to stderr the usage line
     binding the executable name, the `projection` mode, and the positional arguments:
     `usage: leanin-fuse-writable-mounted projection <mountpoint> <state-root> <control-file>
     <report-path>`; both invocations report the same usage line, emit no report or `READY` line,
     and create no temporary directory under the invocation's `TMPDIR`;
  3. the missing-prerequisite `host_suite.sh` invocation exits nonzero (not `0`, not a skip),
     prints a `FAIL writable-mounted-host:` line naming the missing server path under
     `$tmp/missing/tests/writable-mounted/.lake/build/bin/leanin-fuse-writable-mounted` (or the
     missing prerequisite reason) to stderr, and prints no `ok` success line for the host suite;
  4. the scenario cleans its temporary tree on every exit path and leaves no mount or server
     process behind.
- **Why:** the nested package must build as a real package, expose a machine-checkable CLI
  preflight that refuses invalid invocations, and fail explicitly rather than skip when the
  built server prerequisite is absent.

### WM2

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the top-level gate from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/writable-mounted/run.sh` — its stdout/stderr and exit status, the
  relayed `ok writable-mounted-host:` client evidence lines parsed by `host_suite.sh`, the server
  `READY`/`STATS`/`DONE` report fields relayed by `client_driver.py`, and
  `/proc/self/mountinfo` plus temporary-tree and process cleanup outside the `unshare -Urm` mount
  namespace. The mounted FUSE filesystem and `fusermount3` are real OS interfaces, not mocks.
- **Given:** the `tests/writable-mounted/` scripts and package; a worktree root with the root
  flake; a host with `/dev/fuse`, `fusermount3`, `python3`, `unshare`, and `nix`; the target host
  unprivileged in the initial namespace; a temporary host tree created by `host_suite.sh` under
  `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.XXXXXX` and removed by its cleanup trap.
- **When:** the scenario changes to the worktree root and runs
  `timeout 300 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog.
- **Then:**
  1. **gate completion:** exit status is `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; stdout contains exactly one `ok host projection
     evidence` step line; every gate step is represented by exactly one `ok <step>` line; no line
     beginning `FAIL ` appears in stdout or stderr; stdout contains `ok writable-mounted-host:
     projection evidence verified`; and no `BLOCKED ` or `ERROR ` line appears in the captured
     gate output;
  2. **READY fields and relational bindings:** stdout contains exactly one parsed
     `ok writable-mounted-host: READY ...` line with `mountTool=fusermount3`; `mountToolVersion`
     matching `[0-9]+(\.[0-9]+)+`; `protocol` matching `7\.[0-9]+`; numeric `flags` and `flags2`
     with `(flags2 & 32) != 0` (the `FUSE_PASSTHROUGH` bit); `maxStackDepth=1`;
     `passthrough=negotiated`; `mode=writable`; `pump=leanin-iosource`; and `mountpoint` a path
     under `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.` ending `/run/mnt`, outside the
     repository;
  3. **STATS/DONE relational bindings:** stdout contains exactly one parsed
     `ok writable-mounted-host: STATS ...` line and one `ok writable-mounted-host: DONE ...`
     line; in `DONE`, `status=ok`, `cleanUnmount=ok`, `mountTool=fusermount3`, `mountToolVersion`
     equals the READY `mountToolVersion`, `protocol` equals the READY `protocol`, and
     `mountpoint` equals the READY `mountpoint`; `STATS` has `activeEntries=0`,
     `activeHandles=0`, `opensBacking=0`, `readsBacking=0`, `registerFailures=0`,
     `releaseFailures=0`, numeric `opensVirtual>=1`, `readsVirtual>=1`, `releases>=1`, and
     `writeThroughs>=4`;
  4. **clean unmount and cleanup:** stdout contains exactly one
     `ok writable-mounted-host: clean-unmount mountpoint=<READY mountpoint> gone=1` line; after
     the gate exits, `/proc/self/mountinfo` has no entry for the READY mountpoint or its
     `leanin-fuse-writable-mounted-host.` tree, the temporary tree directory no longer exists,
     and no process remains whose command line contains the READY mountpoint or the server
     invocation; the `host_suite.sh` cleanup trap semantics leave no stale mount on error paths;
  5. **no masking/no skip:** no `BLOCKED ` line, no `FAIL ` line, and no skip marker appears;
     every step is represented by its `ok <step>` line.
- **Why:** the mounted projection server must report the mount tool, tool version, negotiated
  protocol, writable mode, and pump, bind the READY report to the DONE report and clean unmount,
  and leave no stale mount, temporary tree, or server process on the unprivileged host.

### WM3

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the gate; the mounted client performs reads and writes on `virtual.txt` and `notes.txt` in the
  mounted projection filesystem.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  the mounted paths `virtual.txt` and `notes.txt`; the file-backed remote record and per-user
  cache file under the server's temporary state root; and the relayed
  `ok writable-mounted-host:` evidence lines for `virtual`, `writable-initial`, `write-through`,
  `fsync`, `STATS`, and `DONE`. No private field or internal call is read.
- **Given:** the same gate and package host setup as WM2; a client driver temporary workdir;
  fixture constants `virtual.txt = "mounted writable projection virtual file\n"` (41 bytes),
  `notes.txt` initial = `"writable notes initial\n"` (23 bytes), the remote record seeded with
  that initial content, and deterministic operations: overwrite payload `"OVERWRITE:"` (10 bytes)
  at offset 0 producing 23 bytes, append `"APPENDED\n"` (9 bytes) producing 32 bytes, fsync write
  replacing the first byte with `"~"` (1 byte) producing 32 bytes, and open-handle truncate to
  `6` bytes producing 6 bytes.
- **When:** the scenario runs `timeout 300 bash tests/writable-mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr, and asserts the client evidence
  lines and gate summary.
- **Then:**
  1. **virtual read:** stdout contains exactly one
     `ok writable-mounted-host: virtual path=virtual.txt bytes=41 exact=1` line;
  2. **writable initial:** stdout contains exactly one
     `ok writable-mounted-host: writable-initial path=notes.txt bytes=23 exact=1` line;
  3. **write-through relations:** stdout contains exactly one line for each of
     `ok writable-mounted-host: write-through op=overwrite path=notes.txt bytes=23 remote=exact
     cache=exact`,
     `ok writable-mounted-host: write-through op=append path=notes.txt bytes=32 remote=exact
     cache=exact`,
     `ok writable-mounted-host: write-through op=fsync path=notes.txt bytes=32 remote=exact
     cache=exact`, and
     `ok writable-mounted-host: write-through op=truncate path=notes.txt bytes=6 remote=exact
     cache=exact`; each line's `bytes` binds to the expected payload length after that operation,
     and `remote=exact cache=exact` states the mounted, file-backed remote, and per-user cache
     bytes all equal the expected value;
  4. **fsync evidence:** stdout contains
     `ok writable-mounted-host: fsync op=append path=notes.txt result=ok` and
     `ok writable-mounted-host: fsync op=write path=notes.txt result=ok`;
  5. **STATS relations:** the parsed `STATS` line has numeric `writeThroughs>=4`,
     `writeThroughFailures=0`, `activeEntries=0`, `activeHandles=0`, `opensVirtual>=1`,
     `readsVirtual>=1`, and `releases>=1`;
  6. **clean completion:** the gate exits `0`, ends with `ok tests/writable-mounted/run.sh`, and
     has no `FAIL ` line in stdout or stderr.
- **Why:** the mounted writable projection must serve the virtual fixture bytes and reconcile
  overwrite, append, write+fsync, and open-handle truncate writes to exact bytes across the
  mounted file, the file-backed remote record, and the per-user cache, with released handles and
  zero write-through failures.

---

### WM4

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the top-level gate from the worktree root inside the flake dev shell; mounted clients
  create/mutate/remove paths on the projection mount.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  mounted paths and root/`docs`/`data` listings; file-backed remote and per-user cache paths;
  relayed `ok writable-mounted-host:` evidence lines; gate stdout/stderr/exit status.
- **Given:** the `tests/writable-mounted/` package and scripts; the flake dev shell with
  `/dev/fuse`, `fusermount3`, `python3`, `unshare`, `timeout`; the deterministic fixture tree
  with a root of 9 entries, `docs/` with 2 entries (`readme.txt` 40 bytes,
  `.metadata.json`), `data/` with 2 entries (`blob` declared size 64, `.metadata.json`); and
  namespace payload constants `ns-create.txt` 16 bytes, `ns-dir/inside.txt` 15 bytes,
  `ns-rename-dst.txt` 15 bytes, `ns-rename2-dst.txt` 16 bytes.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog.
- **Then:**
  1. **fixture tree:** stdout contains exactly one each of
     `ok writable-mounted-host: fixture root=9 docs=2 data=2`,
     `ok writable-mounted-host: fixture path=docs/readme.txt bytes=40 exact=1`, and
     `ok writable-mounted-host: fixture path=data/blob size=64 kind=file`;
  2. **namespace evidence lines:** stdout contains exactly one each of
     `ok writable-mounted-host: namespace op=create path=ns-create.txt bytes=16 remote=exact
     cache=exact`,
     `ok writable-mounted-host: namespace op=mkdir path=ns-dir dir=1`,
     `ok writable-mounted-host: namespace op=create path=ns-dir/inside.txt bytes=15 remote=exact
     cache=exact`,
     `ok writable-mounted-host: namespace op=unlink path=ns-dir/inside.txt remote=absent
     cache=absent mount=absent`,
     `ok writable-mounted-host: namespace op=rmdir path=ns-dir mount=absent`,
     `ok writable-mounted-host: namespace op=rename path=ns-rename-dst.txt bytes=15
     old-remote=absent new-remote=exact cache=exact`, and
     `ok writable-mounted-host: namespace op=rename2 path=ns-rename2-dst.txt bytes=16
     old-remote=absent new-remote=exact cache=exact`;
  3. **gate completion:** exit status is `0`, stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`, no `FAIL ` line appears in stdout or stderr, no `BLOCKED `
     line and no skip marker appear, and `ok writable-mounted-host: projection evidence verified`
     is present;
  4. **session evidence and cleanup:** the main session carries exactly one parseable READY,
     STATS, DONE, and clean-unmount line; STATS has `activeEntries=0` and `activeHandles=0`; DONE
     has `status=ok` and `cleanUnmount=ok` binding mountToolVersion, protocol, and mountpoint to
     READY; both the main and fault sessions emit exactly one `clean-unmount ... gone=1` line
     whose mountpoint binds to the respective READY mountpoint; and after the gate exits,
     `/proc/self/mountinfo` has no entry under `leanin-fuse-writable-mounted-host.` and no process
     remains whose command line names the server invocation.
- **Why:** pins S2 create/mkdir/unlink/rmdir/rename/rename2 behavior and relational remote/cache
  reconciliation on the mounted writable projection.

### WM5

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`)
  invoking the gate; mounted clients read/list/update/refuse `docs/.metadata.json` while the
  control channel applies metadata, policy, and fault commands.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  mounted `docs/` listing and `docs/.metadata.json`; per-user metadata cache file; relayed
  `ok writable-mounted-host:` evidence lines and the main-Session `STATS` counters; gate
  stdout/stderr/exit status.
- **Given:** the same host/gate setup as WM4; deterministic metadata records version 1 then
  version 2 (rendered length 103 each, entries `directory=docs`,
  `generated-for=uid=<uid>,gid=<gid>`, `metadata-version=<version>`); control commands
  `metadata docs 2`, `fault metadata io`, `fault-clear metadata`,
  `policy-deny docs/.metadata.json perm`, `policy-mode docs/.metadata.json`, and `counters`.
- **When:** the scenario runs `timeout 600 bash tests/writable-mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr, and asserts the metadata evidence
  lines and gate completion.
- **Then:**
  1. **readdir/read/cache:** stdout contains exactly one each of
     `ok writable-mounted-host: metadata-readdir path=docs entries=2 has-metadata=1` and
     `ok writable-mounted-host: metadata path=docs/.metadata.json version=1 bytes=103
     cache=exact`;
  2. **update and snapshot pinning:** stdout contains exactly one
     `ok writable-mounted-host: metadata-snapshot path=docs/.metadata.json old-version=1
     old-bytes=103 pinned=1 new-version=2 new-bytes=103 cache=exact` line;
  3. **write/unlink refusal:** stdout contains exactly one
     `ok writable-mounted-host: metadata-refusal path=docs/.metadata.json write-errno=30
     unlink-errno=30 metadataRefusals-delta=1 cache=unchanged` line;
  4. **metadata fault:** stdout contains exactly one line matching
     `^ok writable-mounted-host: metadata-fault path=docs/\.metadata\.json errno=5
     loads-delta=[0-9]+ persists-delta=0 recovered=1$`;
  5. **metadata policy denial:** stdout contains exactly one
     `ok writable-mounted-host: metadata-policy path=docs/.metadata.json deny-errno=1
     loads-delta=0 recovered=1` line;
  6. **STATS and gate:** the single parsed main `STATS` line has numeric `metadataLoads>=1`,
     `metadataPersists>=1`, `metadataRefusals=1`, `controlApplied>=10`, `activeEntries=0`, and
     `activeHandles=0`; the gate exits `0`, ends with `ok tests/writable-mounted/run.sh`, has no
     `FAIL`/`BLOCKED`/skip lines, and both sessions cleanly unmount with no `mountinfo` entry
     under `leanin-fuse-writable-mounted-host.` and no leftover server process.
- **Why:** pins virtual `.metadata.json` listing, rendering, snapshot/update, refusal, fault, and
  policy behavior on the mounted writable projection.

### WM6

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`)
  invoking the gate; mounted clients change `perm.txt` mode and policy on reopen through the
  control channel and perform read/write opens.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  mounted `perm.txt` and `os.stat` mode; file-backed remote/cache records; control-driven
  `entry-perm`/`policy-deny`/`policy-allow`/`policy-mode` and `counters`; relayed evidence lines.
- **Given:** the same host/gate setup as WM4; fixture `perm.txt` bytes
  `"permission controlled writable file\n"` (36 bytes) with base mode 420 (`0o644`) and owner 0;
  control commands `entry-perm perm.txt 292 0 0` (read-only `0o444`),
  `policy-deny perm.txt perm`, `policy-allow perm.txt`, `policy-mode perm.txt`, then restore
  `entry-perm perm.txt 420 0 0`; a pinned read descriptor held across changes; write payload
  `PERM-OK\n` (8 bytes) preserving the 36-byte length.
- **When:** the scenario runs `timeout 600 bash tests/writable-mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr, and asserts the permission
  evidence lines and gate completion.
- **Then:**
  1. **base:** stdout contains exactly one
     `ok writable-mounted-host: perm path=perm.txt base-bytes=36 exact=1` line;
  2. **mode change on reopen:** stdout contains exactly one line matching
     `^ok writable-mounted-host: perm-mode path=perm\.txt mode=292 read=ok write-errno=13
     deniedOpens-delta=[1-9][0-9]* permissionRefusals-delta=[1-9][0-9]* remote=unchanged
     cache=unchanged$`;
  3. **policy denial with pinned handle:** stdout contains exactly one
     `ok writable-mounted-host: perm-policy path=perm.txt deny-errno=1 pinned=1 remote=unchanged
     cache=unchanged` line;
  4. **allow, write, pinned handle:** stdout contains exactly one
     `ok writable-mounted-host: perm-allow path=perm.txt write=ok bytes=36 remote=exact
     cache=exact pinned=1` line;
  5. **restore:** stdout contains exactly one
     `ok writable-mounted-host: perm-restore path=perm.txt mode=420 read-exact=1` line;
  6. **STATS and gate:** the single parsed main `STATS` line has numeric
     `permissionRefusals>=1`, `deniedOpens>=1`, `controlApplied>=10`, `activeEntries=0`, and
     `activeHandles=0`; the gate exits `0`, ends with `ok tests/writable-mounted/run.sh`, has no
     `FAIL`/`BLOCKED`/skip lines, and both sessions cleanly unmount with no `mountinfo` entry
     under `leanin-fuse-writable-mounted-host.` and no leftover server process.
- **Why:** pins fresh per-open authorization, changed permissions on reopen, pinned handles, and
  denied-request isolation on the mounted writable projection.

### WM7

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`)
  invoking the gate; six concurrent client workers write distinct files through the mount while
  the client runs control invalidation commands and a missing-remote fetch error check.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  mounted paths created concurrently; file-backed remote/cache tree and absence of cache temp
  files; control-driven `invalidate`/`invalidate-scope`/`counters`; relayed evidence lines and
  the main `STATS` counters.
- **Given:** the same host/gate setup as WM4; 6 concurrent writers to `conc-0.txt`..`conc-5.txt`
  with payload `"concurrent writer <i>\n"`; invalidation path `inval.txt` written with
  `INVAL_PAYLOAD` then `INVAL2_PAYLOAD`; missing-fetch backing entry `missing-fetch.bin` with no
  seeded remote record; control commands `invalidate inval.txt`, `invalidate-scope`,
  `policy-allow missing-fetch.bin`, and `counters`.
- **When:** the scenario runs `timeout 600 bash tests/writable-mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr, and asserts the
  concurrency/invalidation/missing-fetch evidence lines and main `STATS` relations.
- **Then:**
  1. **concurrent writers:** stdout contains exactly one
     `ok writable-mounted-host: concurrent writers=6 files=6 remote=exact cache=exact no-temp=1`
     line;
  2. **missing-fetch error:** stdout contains exactly one
     `ok writable-mounted-host: error op=fetch-missing path=missing-fetch.bin errno=2
     fetches-delta=1 fetchFailures-delta=1 cache=absent` line;
  3. **invalidation:** stdout contains exactly one
     `ok writable-mounted-host: invalidate path=inval.txt cache=removed remote=present
     model=exact` line and exactly one line matching
     `^ok writable-mounted-host: invalidate-scope scope=[0-9]+/[0-9]+ cache-tree=removed
     remote=present model=exact$`;
  4. **main STATS relations:** the single parsed main `STATS` line has numeric
     `controlApplied>=10`, `activeEntries=0`, `activeHandles=0`, `fetches>=1`, `fetchFailures>=1`,
     `writeThroughs>=1`, `writeThroughFailures=0`, `metadataLoads>=1`, `metadataPersists>=1`,
     `invalidations>=1`, `permissionRefusals>=1`, `metadataRefusals=1`, `opensBacking=0`,
     `readsBacking=0`, `registerFailures=0`, and `releaseFailures=0`;
  5. **gate completion:** exit status is `0`, stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`, no `FAIL`/`BLOCKED`/skip lines appear, and both sessions
     cleanly unmount with no `mountinfo` entry under `leanin-fuse-writable-mounted-host.` and no
     leftover server process.
- **Why:** pins concurrent writer reconciliation, explicit and scope invalidation, and
  missing-remote error accounting on the mounted projection.

### WM8

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`)
  invoking the gate; the client drives a second fresh server session labelled
  `writable-mounted-host-faults` and injects remote put/delete/move and cache-path faults via
  the control channel.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  the fault-session server report and relayed `ok writable-mounted-host-faults:` lines; mounted
  paths and file-backed remote/cache records; control `fault`/`fault-clear`/`counters`; gate
  stdout/stderr/exit status.
- **Given:** the same host/gate setup as WM4; the fault session uses a fresh
  workdir/mountpoint/state root with no prior main-session counters; fixture constants
  `faultable.txt` initial 18 bytes with `PUTFAULT` (8 bytes) and `PUTOK\n` (6 bytes),
  `cachefault.txt` initial 19 bytes with `CACHEFAIL` (9 bytes) and `CACHEOK\n` (7 bytes),
  delete/move payloads `delete me\n` and `move me\n`, health payload `"healthy\n"` (8 bytes);
  control commands `fault put nospc`, `fault cache-dir`, `fault delete io`, `fault move io`,
  `fault-clear`, and `counters`.
- **When:** the scenario runs `timeout 600 bash tests/writable-mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr, and asserts the fault-session
  evidence lines, relations, and gate completion.
- **Then:**
  1. **fault session READY:** stdout contains exactly one parsed
     `ok writable-mounted-host-faults: READY ...` line with `mountTool=fusermount3`,
     `mountToolVersion` matching `[0-9]+(\.[0-9]+)+`, `protocol` matching `7\.[0-9]+`, numeric
     `flags` and `flags2` with `(flags2 & 32) != 0`, `maxStackDepth=1`,
     `passthrough=negotiated`, `mode=writable`, `pump=leanin-iosource`, and `mountpoint` a path
     under `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.` ending `/run/faults/mnt`;
  2. **put fault:** exactly one
     `ok writable-mounted-host-faults: fault op=put path=faultable.txt errno=28
     writeThroughFailures-delta=1 writeThroughs-delta=0 remote=absent cache=absent recovered=1
     remote=exact cache=exact` line;
  3. **cache-path directory fault:** exactly one
     `ok writable-mounted-host-faults: fault op=cache-dir path=cachefault.txt errno=5
     writeThroughFailures-delta=1 writeThroughs-delta=0 remote=written cache=dir temp=absent
     recovered=1 remote=exact cache=exact` line;
  4. **delete fault:** exactly one
     `ok writable-mounted-host-faults: fault op=delete path=fault-del.txt errno=5
     writeThroughFailures-delta=1 writeThroughs-delta=0 remote=present cache=present
     model=removed` line;
  5. **move fault:** exactly one
     `ok writable-mounted-host-faults: fault op=move path=fault-mv-old.txt errno=5
     writeThroughFailures-delta=1 writeThroughs-delta=0 old-remote=present new-remote=absent
     old-cache=present new-cache=absent` line;
  6. **recovery:** exactly one
     `ok writable-mounted-host-faults: fault-recovery write path=health.txt bytes=8 remote=exact
     cache=exact` line;
  7. **fault-session STATS/DONE/cleanup:** exactly one parsed fault `STATS` line has
     `activeEntries=0`, `activeHandles=0`, and numeric `writeThroughFailures>=4`; exactly one
     parsed fault `DONE` line has `status=ok`, `cleanUnmount=ok`, and binds `mountToolVersion`,
     `protocol`, and `mountpoint` to the fault READY line; exactly one fault clean-unmount line
     binds `mountpoint` to READY with `gone=1`; `ok writable-mounted-host-faults: suite complete`
     is present; no `FAIL`/`BLOCKED`/skip lines appear; and after exit `/proc/self/mountinfo` has
     no entry under `leanin-fuse-writable-mounted-host.` and no leftover server process remains;
  8. **gate completion and main session:** exit status is `0`, stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`, and the main session `STATS` line has
     `writeThroughFailures=0` unaffected by the fresh fault session.
- **Why:** pins typed error propagation, write-through failure counters, non-transactional model
  state after failed remote/cache reconciliation, service liveness and recovery, and clean
  unmount in the fresh fault session.

---

### WM9

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the top-level gate from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and the third
  `writable-mounted-host-backing` session; relayed `ok writable-mounted-host-backing:`
  READY/backing-read-open/STATS/DONE/clean-unmount lines; client-validated backing report blocker
  evidence; mounted `data/blob`; file-backed remote/cache; `/proc/self/mountinfo`.
- **Given:** the `tests/writable-mounted/` package and scripts; the flake dev shell with
  `/dev/fuse`, `fusermount3`, `python3`, `unshare`, and `timeout`; the backing entry
  `data/blob` as logical id 1 with declared size 64 and mode `0o666`; the remote record seeded
  with the deterministic 64-byte `blob_payload()`; no initial cache file; and the target host
  unprivileged in the initial namespace where `FUSE_DEV_IOC_BACKING_OPEN` returns `EPERM` errno 1.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and asserts backing readiness, read-open blocker, rollback,
  and cleanup evidence.
- **Then:**
  1. **gate completion:** exit status is `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; no line beginning `FAIL ` appears in stdout or stderr; no
     line beginning `ERROR ` appears; no skip marker appears; and
     `ok writable-mounted-host: projection evidence verified` is present;
  2. **backing READY:** stdout contains exactly one parsed
     `ok writable-mounted-host-backing: READY ...` line with `mountTool=fusermount3`,
     `mountToolVersion` matching `[0-9]+(\.[0-9]+)+`, `protocol` matching `7\.[0-9]+`, numeric
     `flags` and `flags2` with `(flags2 & 32) != 0`, `maxStackDepth=1`,
     `passthrough=negotiated`, `mode=writable`, `pump=leanin-iosource`, and `mountpoint` a path
     under `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.*/run/backing/mnt`;
  3. **blocked read-open line:** stdout contains exactly one
     `ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1
     blocked-lines=1 registerFailures-delta=2 opensBacking-delta=0 kernelOpens-delta=0
     readsBacking-delta=0 cache=exact remote=exact` line, and no other
     `ok writable-mounted-host-backing: backing-read-open ` line; the relayed line states that the
     client validated exactly one `BLOCKED` line in the backing report matching
     `BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1 failed:
     errno 1 mountTool=fusermount3 protocol=<READY protocol> mountpoint=<READY mountpoint>`, both
     read-open attempts returned `EPERM`, handle rollback left zero active entries and handles,
     and cache and remote bytes remained exact;
  4. **backing STATS:** stdout contains exactly one parsed
     `ok writable-mounted-host-backing: STATS ...` line with `activeEntries=0`,
     `activeHandles=0`, `releaseFailures=0`, `readsBacking=0`, `writeThroughFailures=0`,
     `fetchFailures=0`, `opensBacking=0`, `kernelOpens=0`, `kernelCloses=0`, numeric
     `registerFailures>=1`, `writeThroughs>=5`, `fetches>=2`, `cacheHits>=1`, `invalidations>=1`,
     `opensVirtual>=1`, `readsVirtual>=1`, and `releases>=1`;
  5. **backing DONE and clean unmount:** stdout contains exactly one parsed
     `ok writable-mounted-host-backing: DONE ...` line with `status=ok`, `cleanUnmount=ok`,
     `mountTool=fusermount3`, and `mountToolVersion`, `protocol`, and `mountpoint` equal to the
     backing READY line; exactly one
     `ok writable-mounted-host-backing: clean-unmount mountpoint=<READY mountpoint> gone=1` line;
     and `ok writable-mounted-host-backing: suite complete` is present;
  6. **post-exit cleanup:** `/proc/self/mountinfo` contains no entry under
     `leanin-fuse-writable-mounted-host.` or the backing temporary tree; the backing temporary
     host tree no longer exists; no leftover process remains whose command line names the server
     invocation or the backing mountpoint; and the main and fault sessions each have exactly one
     `ok ...: clean-unmount mountpoint=<READY mountpoint> gone=1` line.
- **Why:** pins the unprivileged-host exact `EPERM` blocker reported once without masking, handle
  rollback, no backing-open success claim, cache and remote preservation, nonterminal service
  lifecycle, and backing-session clean unmount.

### WM10

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the gate; the `writable-mounted-host-backing` client performs backing invalidation, write-intent
  open, writes/append/truncate, then continued userspace write and namespace mutations.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  backing-session evidence lines for invalidation/open/write-through/continued operations/STATS/
  DONE/clean-unmount; mounted `data/blob`, `backing-after.txt`, and `backing-ns-dir`; remote and
  cache files; gate stdout/stderr/exit status.
- **Given:** the `tests/writable-mounted/` package and scripts; the same host/gate setup as WM9;
  the deterministic 64-byte `blob_payload()`; `BLOB_OVERWRITE` producing 64 bytes,
  `BLOB_APPEND` producing 79 bytes, truncate producing 32 bytes; `BACKING_AFTER_BYTES =
  "backing-after\n"` (14 bytes); `BACKING_NS_ITEM` 8 bytes; the backing session exercises its own
  read-open blocked branch and continued operations in the same gate run.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr, and asserts the invalidation, write-intent open, write-through, continued-operation,
  STATS, DONE/clean-unmount, and gate completion evidence.
- **Then:**
  1. **invalidation and cache-miss open:** stdout contains exactly one each of
     `ok writable-mounted-host-backing: backing-invalidate path=data/blob cache=removed
     remote=present` and
     `ok writable-mounted-host-backing: backing-open path=data/blob mode=write-intent bytes=64
     remote=exact cache=exact fetches-delta=1 cacheHits-delta=0`;
  2. **write-through operations:** stdout contains exactly one each of
     `ok writable-mounted-host-backing: backing-write op=overwrite path=data/blob bytes=64
     remote=exact cache=exact writeThroughs-delta=1`,
     `ok writable-mounted-host-backing: backing-write op=append path=data/blob bytes=79
     remote=exact cache=exact writeThroughs-delta=1`, and
     `ok writable-mounted-host-backing: backing-write op=truncate path=data/blob bytes=32
     remote=exact cache=exact writeThroughs-delta=1`; each byte count is bound to the expected
     length after that operation and each `writeThroughs-delta` is 1;
  3. **continued service after blocker:** stdout contains exactly one each of
     `ok writable-mounted-host-backing: backing-continued op=userspace-write path=backing-after.txt
     bytes=14 remote=exact cache=exact` and
     `ok writable-mounted-host-backing: backing-continued op=namespace path=backing-ns-dir
     item-bytes=8 mount=absent remote=absent cache=absent`;
  4. **backing READY and STATS relations:** exactly one parsed backing `READY` line as in WM9;
     exactly one parsed backing `STATS` line with `activeEntries=0`, `activeHandles=0`,
     `releaseFailures=0`, `readsBacking=0`, `writeThroughFailures=0`, `fetchFailures=0`,
     `opensBacking=0`, `kernelOpens=0`, `kernelCloses=0`, numeric `registerFailures>=1`,
     `writeThroughs>=5`, `fetches>=2`, `cacheHits>=1`, `invalidations>=1`, `opensVirtual>=1`,
     `readsVirtual>=1`, and `releases>=1`;
  5. **session and gate completion and cleanup:** exactly one parsed backing `DONE` line with
     `status=ok`, `cleanUnmount=ok`, `mountTool=fusermount3`, and `mountToolVersion`, `protocol`,
     and `mountpoint` bound to the backing READY line; exactly one backing clean-unmount line
     bound to the READY mountpoint with `gone=1`; `ok writable-mounted-host-backing: suite
     complete` is present; the gate exits `0` with stdout's final line exactly
     `ok tests/writable-mounted/run.sh`; no `FAIL ` or `ERROR ` line and no skip marker appears;
     and post-exit mount/process/temporary-tree cleanup holds as in WM9.
- **Why:** pins backing cache-miss fetch and persistence, write-intent promotion, exact
  overwrite/append/truncate write-through reconciliation, continued userspace and namespace
  operations in the same mount after the blocked backing open, and backing-session counters.

### WM11

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the full gate; the main, fault, and backing server sessions run sequentially and independently
  in one gate.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout/stderr/exit status; all three session
  evidence families (`ok writable-mounted-host:`, `ok writable-mounted-host-faults:`,
  `ok writable-mounted-host-backing:`); `/proc/self/mountinfo`; leftover-process and
  temporary-tree checks.
- **Given:** the `tests/writable-mounted/` package and scripts; the same host/gate setup as WM9;
  the existing pinned main and fault-session behavior; and all three sessions configured by
  `client_driver.py --phase all` with temporary workdirs `<base>/run`, `<base>/run/faults`, and
  `<base>/run/backing` under `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.XXXXXX`.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr, and asserts cross-session structure and cleanup.
- **Then:**
  1. **gate completion and steps:** exit status is `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; each gate step line (`ok build writable-projection
     example`, `ok build leanin-fuse-device package`, `ok build writable-mounted package`, `ok
     host projection evidence`) appears exactly once; no `FAIL ` or `ERROR ` line appears in
     stdout or stderr; and no skip marker appears;
  2. **per-session report bindings:** stdout contains exactly one parseable `READY`, `STATS`,
     `DONE`, and `clean-unmount` line for each label `writable-mounted-host`,
     `writable-mounted-host-faults`, and `writable-mounted-host-backing`; each `DONE` line has
     `status=ok`, `cleanUnmount=ok`, and `mountTool=fusermount3`, and binds `mountToolVersion`,
     `protocol`, and `mountpoint` to its own session's `READY` line; each `clean-unmount` line
     binds its own `READY` mountpoint with `gone=1`; the backing `READY` mountpoint is under
     `run/backing/mnt`, the fault `READY` mountpoint is under `run/faults/mnt`, and the main
     `READY` mountpoint is under `run/mnt`, each under
     `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.*` outside the repository;
  3. **backing blocker honesty on host:** the backing evidence contains exactly one
     `ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1
     blocked-lines=1 ...` line and no backing-open success line; backing `STATS` has
     `opensBacking=0`, `kernelOpens=0`, `kernelCloses=0`, `registerFailures>=1`,
     `activeEntries=0`, and `activeHandles=0`; main-session `STATS` has `opensBacking=0`,
     `readsBacking=0`, `registerFailures=0`, `releaseFailures=0`, and `writeThroughFailures=0`;
     fault-session `STATS` has `writeThroughFailures>=4`;
  4. **cleanup:** no `/proc/self/mountinfo` entry appears under
     `leanin-fuse-writable-mounted-host.`; no leftover server process remains; the temporary host
     trees are removed; and `ok writable-mounted-host-faults: suite complete` and
     `ok writable-mounted-host-backing: suite complete` are each present.
- **Why:** pins three-session gate integration, per-session READY/DONE/clean-unmount relations,
  main and fault session isolation, and the absence of stale mounts, processes, or temporary
  trees after all sessions.

### WM12

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the top-level gate from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and the
  `writable-mounted-host-passthrough` session; relayed
  `ok writable-mounted-host-passthrough:` READY/virtual-read/DONE/clean-unmount/suite-complete
  lines; gate stdout/stderr/exit status; `/proc/self/mountinfo`; cleanup checks.
- **Given:** the `tests/writable-mounted/` package and scripts; the flake dev shell with
  `/dev/fuse`, `fusermount3`, `python3`, `unshare`, and `timeout`; a seeded host backing file
  `backing.txt` holding `"backing payload for kernel passthrough\n"` (40 bytes); a writable mixed
  tree with writable root, `backing.txt` (logical id 1 bound to the host backing path),
  `virtual.txt` holding `"hello from virtual passthrough tree\n"` (36 bytes), and an empty
  writable `sub/`; and the existing main, fault, and backing sessions.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and asserts the passthrough session's protocol and
  lifecycle evidence.
- **Then:**
  1. **gate completion:** exit status is `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; each of the five gate step lines (`ok build
     writable-projection example`, `ok build leanin-fuse-device package`, `ok build
     writable-mounted package`, `ok host projection evidence`, and `ok host passthrough
     evidence`) appears exactly once; no line beginning `FAIL ` or `ERROR ` appears in stdout or
     stderr; no skip marker appears; and no raw line beginning `BLOCKED ` appears in gate stdout
     or stderr;
  2. **passthrough READY:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: READY ...` line with `mountTool=fusermount3`,
     `mountToolVersion` matching `[0-9]+(\.[0-9]+)+`, `protocol` matching `7\.[0-9]+`, numeric
     `flags` and `flags2` with `(flags2 & 32) != 0`, `maxStackDepth=1`,
     `passthrough=negotiated`, `mode=writable`, `pump=leanin-iosource`, and `mountpoint` a path
     under `${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-host.[^/]+/run/passthrough/mnt`;
  3. **virtual read/tree:** stdout contains exactly one
     `ok writable-mounted-host-passthrough: virtual-read path=virtual.txt bytes=36 exact=1` line
     (the client also asserts root entries exactly `backing.txt`, `sub`, `virtual.txt`);
  4. **passthrough DONE and clean unmount:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: DONE ...` line with `status=ok`,
     `cleanUnmount=ok`, `mountTool=fusermount3`, and `mountToolVersion`, `protocol`, and
     `mountpoint` equal to the passthrough READY line; exactly one
     `ok writable-mounted-host-passthrough: clean-unmount mountpoint=<READY mountpoint> gone=1`
     line; and `ok writable-mounted-host-passthrough: suite complete` is present;
  5. **cleanup:** `/proc/self/mountinfo` contains no entry under
     `leanin-fuse-writable-mounted-host.`; no leftover server process remains; the temporary
     host tree is removed; and the main, fault, and backing sessions each retain exactly one
     `ok ...: clean-unmount mountpoint=<READY mountpoint> gone=1` line.
- **Why:** pins the passthrough session mount/report protocol (mount tool, version, negotiated
  protocol, writable mode, pump), mounted fixture, and clean unmount.

### WM13

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the gate; the passthrough client attempts a write-intent open of mounted `backing.txt` bound to
  the host backing file.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  the relayed `ok writable-mounted-host-passthrough:` `backing-write-open`, `STATS`,
  `DONE`/clean-unmount lines; the client-validated server report blocker (`blocked-lines=1`) and
  host-suite backing-byte check; gate stdout/stderr/exit status; `/proc/self/mountinfo`.
- **Given:** the same host/gate setup as WM12; a seeded host backing file of 40 bytes
  (`"backing payload for kernel passthrough\n"`); and a host unprivileged in the initial
  namespace where `FUSE_DEV_IOC_BACKING_OPEN` returns `EPERM` errno 1.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr, and asserts the exact blocked-open, STATS, session-integrity, and cleanup evidence.
- **Then:**
  1. **exact blocked open line:** stdout contains exactly one
     `ok writable-mounted-host-passthrough: backing-write-open path=backing.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged`
     line; no `mode=privileged` backing-write-open line appears; and no raw line beginning
     `BLOCKED ` leaks into gate stdout or stderr (the client validated exactly one server report
     `BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1
     failed: errno 1 mountTool=fusermount3 protocol=<READY protocol> mountpoint=<READY mountpoint>`
     line and the host suite confirmed the host backing bytes unchanged);
  2. **passthrough STATS:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: STATS ...` line with `activeEntries=0`,
     `activeHandles=0`, `releaseFailures=0`, `closeFailures=0`, `readsBacking=0`,
     `backingWriteRefusals=0`, `opensBacking=0`, `opensBackingWritable=0`, `kernelOpens=0`,
     `kernelCloses=0`, numeric `registerFailures>=1`, `userspaceWrites>=1`, `writeRequests>=1`,
     `opensVirtual>=1`, `readsVirtual>=1`, `releases>=1`, and numeric `deniedOpens`,
     `metadataRequests`, and `reuses`;
  3. **session integrity:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: DONE ...` line with `status=ok`,
     `cleanUnmount=ok`, and `mountToolVersion`, `protocol`, and `mountpoint` bound to the
     passthrough READY line; exactly one passthrough clean-unmount line bound to the READY
     mountpoint with `gone=1`; `ok writable-mounted-host-passthrough: suite complete` is present;
     and the gate exits `0` with stdout's final line exactly `ok tests/writable-mounted/run.sh`
     and no `FAIL ` or `ERROR ` line and no skip marker;
  4. **cleanup:** `/proc/self/mountinfo` contains no entry under
     `leanin-fuse-writable-mounted-host.`; no leftover server process remains; and the temporary
     host tree is removed.
- **Why:** pins the unprivileged-host exact `EPERM` blocker reported once without masking,
  unchanged host backing bytes, zero backing-open success counters, nonterminal session
  lifecycle, and STATS honesty.

### WM14

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the gate; the passthrough client performs virtual file and namespace mutations after the
  blocked backing write open in the same mount.
- **Boundary:** `bash tests/writable-mounted/run.sh` via `host_suite.sh` and `client_driver.py`;
  the relayed `ok writable-mounted-host-passthrough:` virtual-write, virtual-namespace, STATS,
  DONE, and clean-unmount lines; gate stdout/stderr/exit status; `/proc/self/mountinfo`.
- **Given:** the same host/gate setup as WM12 and WM13; a deterministic virtual fixture whose
  `virtual.txt` starts at 36 bytes, overwrite `"virtual overwrite\n"` (18 bytes), append
  `"appended virtual line\n"` (22 bytes) reaching 40 bytes, truncate to 8 bytes, fsync file of
  4096 zero bytes, and namespace directory `pt-dir` containing `pt-file.txt` with
  `"pt-file payload\n"` (16 bytes) renamed to `moved.txt`, then unlinked and `pt-dir` removed.
- **When:** the scenario changes to the worktree root and runs
  `timeout 600 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr, and asserts the continued virtual-service evidence and passthrough STATS relations.
- **Then:**
  1. **virtual writes:** stdout contains exactly one each of
     `ok writable-mounted-host-passthrough: virtual-write op=overwrite path=virtual.txt bytes=18 exact=1`,
     `ok writable-mounted-host-passthrough: virtual-write op=append path=virtual.txt bytes=40 exact=1`,
     `ok writable-mounted-host-passthrough: virtual-write op=truncate path=virtual.txt bytes=8 exact=1`,
     and
     `ok writable-mounted-host-passthrough: virtual-write op=fsync path=passthrough-fsync.bin bytes=4096 exact=1`;
  2. **namespace mutations:** stdout contains exactly one each of
     `ok writable-mounted-host-passthrough: virtual-namespace op=mkdir path=pt-dir file=pt-file.txt bytes=16 exact=1`,
     `ok writable-mounted-host-passthrough: virtual-namespace op=rename path=pt-dir/moved.txt bytes=16 old-absent=1 exact=1`,
     `ok writable-mounted-host-passthrough: virtual-namespace op=unlink path=pt-dir/moved.txt absent=1`,
     and
     `ok writable-mounted-host-passthrough: virtual-namespace op=rmdir path=pt-dir absent=1`;
  3. **passthrough STATS relations:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: STATS ...` line with `activeEntries=0`,
     `activeHandles=0`, `releaseFailures=0`, `closeFailures=0`, `readsBacking=0`,
     `backingWriteRefusals=0`, `opensBacking=0`, `opensBackingWritable=0`, `kernelOpens=0`,
     `kernelCloses=0`, numeric `registerFailures>=1`, `userspaceWrites>=1`, `writeRequests>=1`,
     `opensVirtual>=1`, `readsVirtual>=1`, and `releases>=1`;
  4. **session and gate completion and cleanup:** stdout contains exactly one parsed
     `ok writable-mounted-host-passthrough: DONE ...` line with `status=ok`,
     `cleanUnmount=ok`, and `mountToolVersion`, `protocol`, and `mountpoint` bound to the
     passthrough READY line; exactly one passthrough clean-unmount line bound to the READY
     mountpoint with `gone=1`; `ok writable-mounted-host-passthrough: suite complete` is present;
     the gate exits `0` with stdout's final line exactly `ok tests/writable-mounted/run.sh` and
     no `FAIL ` or `ERROR ` line, no skip marker, and no raw `BLOCKED ` line; post-exit
     mount/process/temporary-tree cleanup holds; and the main, fault, and backing sessions each
     retain exactly one clean-unmount line.
- **Why:** pins continued userspace service (virtual writes and namespace mutations) after the
  nonterminal unprivileged backing blocker in the same mount, plus passthrough STATS and cleanup
  relations.

### WM15

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) with
  accessible `/dev/kvm` and `nix`, invoking the top-level gate from the worktree root inside the
  flake dev shell.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout/stderr/exit status, including the
  sixth step `privileged VM passthrough`, the guest markers relayed to gate stdout, the
  `ok vm:` summary lines, the final gate line, and post-exit mount/process/temporary-tree
  cleanup. The NixOS QEMU VM boot, `/dev/fuse`, and `fusermount3` are real OS/Nix interfaces.
- **Given:** the worktree with `tests/writable-mounted/` present; the worktree root flake; an
  accessible `/dev/kvm`; nested `tests/writable-mounted/vm/{flake.nix,flake.lock}` pinned to
  nixpkgs rev `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4`; a temporary staging root
  `/tmp/wmvm.XXXXXX` created and removed by the gate; and a 300s VM boot+guest watchdog.
- **When:** the scenario changes to the worktree root and runs
  `timeout 1200 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog.
- **Then:**
  1. **gate completion and steps:** exit status is `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; each of the six step lines `ok build
     writable-projection example`, `ok build leanin-fuse-device package`, `ok build
     writable-mounted package`, `ok host projection evidence`, `ok host passthrough evidence`,
     and `ok privileged VM passthrough` appears exactly once; no line beginning `FAIL ` or
     `ERROR ` appears in stdout or stderr; and no skip marker appears;
  2. **guest markers:** stdout contains exactly one line each matching
     `^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$`,
     `^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$`, `^GUEST-DEVICE /dev/fuse char=1$`,
     `^GUEST-MODULE fuse loaded=1$`, `^GUEST-PREFLIGHT server-usage-rc=2$`,
     `^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*/ld-linux-x86-64\.so\.2$`, and
     `^GUEST-PASS writable-vm$`;
  3. **VM lifecycle summary:** stdout contains exactly one line matching
     `^ok vm: guest status=0 elapsed=[0-9]+s$`; each of `ok vm: privileged projection kernel
     read passthrough opensBacking/kernelOpens asserted`, `ok vm: privileged passthrough kernel
     write bytes exact and STATS asserted`, and `ok vm: multi-credential permissions
     owner/group/other transitions asserted` appears exactly once; and no line beginning
     `BLOCKED ` appears in gate stdout;
  4. **cleanup:** after the gate exits, `/proc/self/mountinfo` has no entry under `/tmp/wmvm.`
     or `leanin-fuse-writable-mounted-host.`; no leftover `qemu`, VM, or server process remains
     whose command line names `/tmp/wmvm.` or the server invocation; no `/tmp/wmvm.*`
     temporary staging tree created by this run remains; and the host
     `writable-mounted-host`, `writable-mounted-host-faults`, `writable-mounted-host-backing`,
     and `writable-mounted-host-passthrough` sessions each retain exactly one
     `clean-unmount mountpoint=<mountpoint> gone=1` line in gate stdout.
- **Why:** pins the privileged VM gate step, kernel/device/module/preflight/libraries markers,
  guest pass/status lifecycle, five-session completion, and clean host/guest cleanup.

### WM16

- **Actor:** privileged guest root inside the NixOS QEMU VM invoked by the gate; the gate's VM
  sessions exercise projection backing read-open and passthrough backing write-open.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout evidence lines relayed from guest
  root, including the guest markers, `vm-session writable-vm-backing backing-read-open ...`,
  `vm-session writable-vm-passthrough backing-write-open ...`, the `ok vm:` kernel passthrough
  summary lines, the gate step lines, and the final gate line; no host-side fake kernel.
- **Given:** the S5 worktree and the same VM/gate setup as WM15; guest root has
  initial-namespace `CAP_SYS_ADMIN` so `FUSE_DEV_IOC_BACKING_OPEN` succeeds; deterministic
  fixture bytes (projection blob 64 bytes; passthrough backing initial 40 bytes, patch 12
  bytes; virtual writes 18/40/8/4096 bytes; namespace 16 bytes).
- **When:** the scenario changes to the worktree root and runs
  `timeout 1200 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and asserts privileged kernel-passthrough evidence.
- **Then:**
  1. **privileged projection read passthrough:** stdout contains exactly one line matching
     `^vm-session writable-vm-backing backing-read-open path=data/blob mode=privileged bytes=64
     exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2
     registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$`; no
     `backing-read-open` line reports `mode=blocked`; no raw line beginning `BLOCKED ` appears
     in stdout; and stdout contains exactly one
     `ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted`
     line (the gate asserts the backing report's `opensBacking>=1`, `kernelOpens>=1`,
     `kernelCloses=kernelOpens`, `registerFailures=0`, `readsBacking=0`, and the absence of
     `BLOCKED`/`ERROR-DETAIL` lines);
  2. **privileged passthrough kernel write bytes:** stdout contains exactly one line matching
     `^vm-session writable-vm-passthrough backing-write-open path=backing\.txt mode=privileged
     patch=12 host-exact=1 mounted-exact=1$`; no `backing-write-open` line reports
     `mode=blocked`; no raw line beginning `BLOCKED ` appears in stdout; and stdout contains
     exactly one
     `ok vm: privileged passthrough kernel write bytes exact and STATS asserted` line (the gate
     asserts exact patched host backing bytes, mounted read-back equality, and the passthrough
     report's `opensBacking>=1`, `opensBackingWritable>=1`, `kernelOpens>=1`,
     `kernelCloses=kernelOpens`, `registerFailures=0`, `backingWriteRefusals=0`,
     `readsBacking=0`, and the absence of `BLOCKED`/`ERROR-DETAIL` lines);
  3. **continued virtual service in VM:** the gate asserts passthrough virtual-write
     overwrite/append/truncate/fsync and namespace operations in the guest log; stdout contains
     exactly one `ok vm: guest status=0 elapsed=[0-9]+s$` line; the gate exits `0` with
     stdout's final line exactly `ok tests/writable-mounted/run.sh`; all six gate steps appear
     exactly once; and no line beginning `FAIL ` or `ERROR ` appears in stdout or stderr and no
     skip marker appears;
  4. **cleanup and markers:** `^GUEST-PASS writable-vm$` appears exactly once; the guest
     markers asserted by WM15 are present exactly once each; after the gate exits,
     `/proc/self/mountinfo` has no entry under `/tmp/wmvm.` or
     `leanin-fuse-writable-mounted-host.`, no leftover `qemu`, VM, or server process remains
     naming `/tmp/wmvm.` or the server invocation, and no `/tmp/wmvm.*` temporary staging tree
     created by this run remains.
- **Why:** pins the privileged VM proof that kernel write passthrough changes host backing
  bytes exactly and kernel read passthrough reads cached backing bytes without userspace
  fallback, with honest kernel-open/closes/refusal counters.

### WM17

- **Actor:** privileged guest root inside the NixOS QEMU VM; the `writable-vm-credentials`
  session switches per-thread `fsuid`/`fsgid` across three credentials and applies
  control-driven mode/policy changes on `perm.txt`.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout evidence lines relayed from guest
  root, including the `vm-session writable-vm-credentials ...` lines, the `ok vm:
  multi-credential permissions owner/group/other transitions asserted` summary, the guest
  markers, the gate step lines, and the final gate line; no host-side fake.
- **Given:** the S5 worktree and the same VM/gate setup as WM15; `perm.txt` initial 36 bytes
  mode 420 owner 0; three credentials `uid1000/gid100`, `uid2000/gid200`, and
  `uid3001/gid3001`; round 1 mode 416 (`0o640`) owner uid1000/gid200; round 2 mode 304
  (`0o460`) owner uid2000/gid3001; write payload 8 bytes preserving the 36-byte length; control
  commands `entry-perm`, `policy-deny`, `policy-allow`, and `policy-mode`; and a pinned read
  handle held across policy denial.
- **When:** the scenario changes to the worktree root and runs
  `timeout 1200 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and asserts multi-credential evidence relayed on stdout.
- **Then:**
  1. **relayed credential transition lines:** stdout contains exactly one line matching each
     of:
     - `^vm-session writable-vm-credentials cred-owner user=uid1000/gid100 role=owner mode=416
       read=ok write=ok bytes=36 remote=exact cache=exact$`
     - `^vm-session writable-vm-credentials cred-group user=uid2000/gid200 role=group mode=416
       read=ok write-errno=13 deniedOpens-delta=[1-9][0-9]* permissionRefusals-delta=[1-9][0-9]*
       remote=unchanged cache=unchanged$`
     - `^vm-session writable-vm-credentials cred-other user=uid3001/gid3001 role=other mode=416
       read-errno=13 write-errno=13 deniedOpens-delta=[1-9][0-9]*
       permissionRefusals-delta=[1-9][0-9]* remote=unchanged cache=unchanged$`
     - `^vm-session writable-vm-credentials cred-policy-deny policy=deny fresh-errno=1 pinned=1
       remote=unchanged cache=unchanged$`
     - `^vm-session writable-vm-credentials cred-remap-other user=uid1000/gid100 role=other
       mode=304 read-errno=13 write-errno=13 remote=unchanged cache=unchanged$`
     - `^vm-session writable-vm-credentials cred-remap-owner user=uid2000/gid200 role=owner
       mode=304 read=ok write-errno=13 remote=unchanged cache=unchanged$`
     - `^vm-session writable-vm-credentials cred-remap-group user=uid3001/gid3001 role=group
       mode=304 read=ok write=ok bytes=36 remote=exact cache=exact$`
  2. **credential summary:** stdout contains exactly one
     `ok vm: multi-credential permissions owner/group/other transitions asserted` line; the gate
     asserts the full guest credential suite including `perm-base`, `cred-policy-allow`,
     `cred-policy-restore`, `cred-restore`, and the credentials `STATS` line with
     `activeEntries=0`, `activeHandles=0`, and `permissionRefusals>=1`, and the credentials
     report's `READY`/`STATS`/`DONE` lines and absence of `BLOCKED`/`ERROR-DETAIL` lines;
  3. **gate completion and cleanup:** the gate exits `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; all six gate steps appear exactly once; no line
     beginning `FAIL ` or `ERROR ` appears in stdout or stderr; no skip marker appears; no raw
     line beginning `BLOCKED ` appears in stdout; the guest markers asserted by WM15 are
     present exactly once each; after the gate exits, `/proc/self/mountinfo` has no entry under
     `/tmp/wmvm.` or `leanin-fuse-writable-mounted-host.`, no leftover `qemu`, VM, or server
     process remains naming `/tmp/wmvm.` or the server invocation, and no `/tmp/wmvm.*`
     temporary staging tree created by this run remains.
- **Why:** pins VM multi-credential owner/group/other authorization transitions, changing
  mode/owner/policy on reopen, pinned-handle preservation, denied-request remote/cache
  isolation, and report/cleanup.

### WM18

- **Actor:** an unprivileged host user invoking the gate and a privileged guest root inside the
  NixOS QEMU VM; the contract validates the host and relayed VM `METRIC` evidence on gate
  stdout.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout, stderr, and exit status, including
  the host `ok writable-mounted-host: METRIC ...` and
  `ok writable-mounted-host-passthrough: METRIC ...` lines, the relayed
  `vm-session writable-vm METRIC ...` and `vm-session writable-vm-passthrough METRIC ...`
  lines, the gate steps and final line, and the guest markers.
- **Given:** the worktree with `tests/writable-mounted/` present; the flake dev shell; an
  accessible `/dev/kvm`; deterministic fixture and metric sizes (64 × 4 KiB latency,
  2 MiB throughput); a host passthrough backing write-open that reports `mode=blocked`.
- **When:** the scenario changes to the worktree root and runs
  `timeout 1200 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and parses the `METRIC` lines.
- **Then:**
  1. **gate completion:** the gate exits `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; seven gate steps each appear exactly once — the six
     pinned names `ok build writable-projection example`,
     `ok build leanin-fuse-device package`, `ok build writable-mounted package`,
     `ok host projection evidence`, `ok host passthrough evidence`, and
     `ok privileged VM passthrough`, plus `ok scope audit`; no line beginning `FAIL ` or
     `ERROR ` appears in stdout or stderr; no skip marker appears; and no raw line beginning
     `BLOCKED ` appears in stdout;
  2. **required METRIC counts:** stdout contains exactly one line matching each of:
     - host `writable-mounted-host` `scope=projection-userspace` latency and throughput;
     - host `writable-mounted-host-passthrough` `scope=passthrough-virtual` latency and
       throughput;
     - VM `vm-session writable-vm METRIC ... scope=projection-userspace` latency and
       throughput;
     - VM `vm-session writable-vm-passthrough METRIC ... scope=passthrough-virtual` latency and
       throughput;
     - VM `vm-session writable-vm-passthrough METRIC ... scope=kernel-passthrough` latency and
       throughput;
     the total `METRIC` line count is exactly ten; and there are zero host
     `scope=kernel-passthrough` `METRIC` lines while the host passthrough line `ok
     writable-mounted-host-passthrough: backing-write-open path=backing.txt mode=blocked
     errno=1 blocked-lines=1 backing=unchanged` appears exactly once;
  3. **schema and READY binding:** every `METRIC` line carries `mountTool=fusermount3`, dotted
     numeric `mountToolVersion`, `protocol=7.<minor>`, `pump=leanin-iosource`, `op=write`, a
     valid `scope`, `phase=latency` or `phase=throughput`, and positive numeric `count`,
     `bytes`, and `elapsedNs`; latency lines carry numeric `minNs p50Ns p95Ns p99Ns maxNs` with
     `minNs<=p50Ns<=p95Ns<=p99Ns<=maxNs<=elapsedNs`; throughput lines carry `rateMiBps`
     formatted `[0-9]+\.[0-9]{3}`; and each host `METRIC` line's `mountToolVersion` and
     `protocol` equal the corresponding host `READY` line values for that label;
  4. **arithmetic and fixture relations:** for each throughput `METRIC` line, the printed
     `rateMiBps` equals `bytes * 1e9 / (elapsedNs * 1048576)` within a `0.002` tolerance;
     `projection-userspace` and `passthrough-virtual` latency lines carry `count=64` and
     `bytes=262144`, and their throughput lines carry `count=512` and `bytes=2097152`; each
     `kernel-passthrough` line carries positive `count` and `bytes` equal to `count` times the
     per-write backing payload length, which is the full backing fixture bytes (the initial
     backing bytes with the privileged patch prefix applied), derived from the backing fixture
     definition;
  5. **cleanup:** `/proc/self/mountinfo` has no entry under `/tmp/wmvm.` or
     `leanin-fuse-writable-mounted-host.`; no leftover `qemu`, VM, or server process remains
     naming `/tmp/wmvm.` or the server invocation; no new `/tmp/wmvm.*` staging tree remains;
     the host main, fault, backing, and passthrough sessions each emit exactly one
     `clean-unmount mountpoint=.+ gone=1` line; and the guest markers asserted by WM15 are
     present exactly once each.
- **Why:** pins measured write-path latency and throughput reporting with mount tool, version,
  protocol, and pump binding across host and privileged VM scopes, structural arithmetic and
  fixture relations without absolute thresholds, and no fabricated kernel throughput on the
  blocked host path.

### WM19

- **Actor:** a developer or reviewer running the static scope audit from the worktree root
  inside the flake dev shell.
- **Boundary:** `bash tests/writable-mounted/scope_audit.sh` (static mode) stdout, stderr, exit
  status, and its read-only git-status and temporary-tree invariants.
- **Given:** the worktree with `tests/writable-mounted/scope_audit.sh` present, the repository
  base revision reachable from the git worktree, owned changes under `tests/writable-mounted/`,
  and a repository git status captured before and after the audit.
- **When:** the scenario changes to the worktree root and runs
  `timeout 120 bash tests/writable-mounted/scope_audit.sh` inside the flake dev shell,
  capturing stdout and stderr and comparing `git status --porcelain=v1 -uall` before and after.
- **Then:**
  1. **exit and summary:** the audit exits `0`; its final stdout line matches
     `^ok SCOPE \([0-9]+ checks\)$` with a positive check count; and no `^FAIL SCOPE/` line
     appears in stdout or stderr;
  2. **confinement, pins, and protected surfaces:** stdout contains exactly one each of
     `ok SCOPE/base-reachable`, `ok SCOPE/scope-path-confinement changed=<n>` with `n>=1`,
     `ok SCOPE/non-owned-surfaces-unchanged`, `ok SCOPE/non-owned-untracked-absent`,
     `ok SCOPE/package-files-present`, `ok SCOPE/lean-toolchain-pin-v4.35.0`,
     `ok SCOPE/package-requirements-and-pins`, `ok SCOPE/vm-nixpkgs-pin`, and
     `ok SCOPE/server-sources-present count=<n>` with `n>=1`;
  3. **forbidden-token controls and composition:** stdout contains exactly one each of
     `ok SCOPE/forbidden-detector-negative-control`,
     `ok SCOPE/single-pump-no-extra-executor-or-carrier`,
     `ok SCOPE/composition-detector-positive-control`,
     `ok SCOPE/composition-detector-negative-control`, each per-token positive control
     `ok SCOPE/forbidden-<label>-detector-positive-control` and matching
     `ok SCOPE/no-server-<label>` line for the labels `pthread-create`, `std-thread`,
     `std-thread-lean`, `thread-create`, `io-process-spawn`, `control-executor`,
     `handle-submit`, `start-carriers`, `old-device-mount`, `old-device-sources`,
     `old-device-descriptors`, `old-pump-run`, `old-adapter-run`, `direct-shim-mount`,
     `direct-shim-mount-writable`, and `direct-shim-unmount`,
     the composition lines `ok SCOPE/composition-device-run-mounted-async`,
     `ok SCOPE/composition-mount-options`, `ok SCOPE/composition-entry-executor`,
     `ok SCOPE/composition-carrier-loop`, `ok SCOPE/composition-run-on`,
     `ok SCOPE/composition-io-stop`,
     `ok SCOPE/composition-service-handle-request-async`,
     `ok SCOPE/composition-passthrough-handler-with-stats`, and
     `ok SCOPE/composition-shim-open-writable`, plus
     `ok SCOPE/server-entry-runtime-anchors`,
     `ok SCOPE/post-run-stop-close-detector-positive-control`,
     `ok SCOPE/post-run-stop-close-detector-negative-control`,
     `ok SCOPE/no-server-post-run-stop-close`,
     `ok SCOPE/handler-backing-read-refusal-no-userspace-fallback`,
     `ok SCOPE/handler-fallback-detector-positive-control`,
     `ok SCOPE/handler-fallback-detector-negative-control`,
     `ok SCOPE/platform-openreadonly-cache-anchor`,
     `ok SCOPE/openreadonly-detector-positive-control`, `ok SCOPE/openreadonly-platform-only`,
     `ok SCOPE/passthrough-openwritable-and-handler-anchor`, and
     `ok SCOPE/projection-server-single-handler-anchor`;
  4. **wiring, audit, README, and failure honesty:** stdout contains exactly one each of
     `ok SCOPE/metrics-emission-wiring`, `ok SCOPE/metrics-assertion-wiring`,
     `ok SCOPE/runner-audit-wiring`, `ok SCOPE/guest-runner-wiring`,
     `ok SCOPE/vm-flake-wiring`, `ok SCOPE/scope-audit-runtime-wiring`,
     `ok SCOPE/external-lock-detector-positive-control`,
     `ok SCOPE/no-external-lock-token-in-owned-runners`,
     `ok SCOPE/host-lock-path-detector-positive-control`,
     `ok SCOPE/no-host-lock-path-in-owned-files`,
     `ok SCOPE/silent-exit-dialect-detector-positive-control`,
     `ok SCOPE/no-silent-exit-dialect-in-owned-runners`,
     `ok SCOPE/critical-mask-detector-positive-control`,
     `ok SCOPE/run-sh-no-critical-mask`, `ok SCOPE/explicit-nonzero-failure-anchors`,
     `ok SCOPE/owned-readme-content-anchors`, and `ok SCOPE/readonly-git-status-unchanged`;
  5. **read-only:** `git status --porcelain=v1 -uall` before and after the audit is
     byte-identical, and no new `/tmp/leanin-fuse-writable-mounted-audit.*` temporary tree
     remains.
- **Why:** pins the read-only static scope audit boundary: owned-path confinement against the
  base revision, pin preservation, forbidden-token, composition, fallback, silent-exit, and
  external-lock detector controls, README content anchors, and the read-only invariant.

### WM20

- **Actor:** an unprivileged host user invoking the full gate and a privileged guest root,
  with the scope audit run over the current-run host log, guest log, and reports before
  cleanup.
- **Boundary:** `bash tests/writable-mounted/run.sh` stdout, stderr, and exit status, including
  the seventh step `ok scope audit`, the static and `--runtime` `SCOPE` lines and summaries,
  the six pinned step lines, the final line, the guest markers and summaries, and post-exit
  cleanup state.
- **Given:** the worktree with `tests/writable-mounted/` present; the same VM and gate setup as
  WM18; current-run host log, guest log, four host reports, and five guest reports created
  inside the gate's temporary directories and audited before cleanup.
- **When:** the scenario changes to the worktree root and runs
  `timeout 1200 bash tests/writable-mounted/run.sh` inside the flake dev shell, capturing stdout
  and stderr under a bounded watchdog, and asserts gate, audit, and cleanup evidence.
- **Then:**
  1. **seven steps and completion:** the gate exits `0`; stdout's final line is exactly
     `ok tests/writable-mounted/run.sh`; seven step lines each appear exactly once — the six
     pinned names `ok build writable-projection example`,
     `ok build leanin-fuse-device package`, `ok build writable-mounted package`,
     `ok host projection evidence`, `ok host passthrough evidence`, and
     `ok privileged VM passthrough`, plus `ok scope audit`; no line beginning `FAIL ` or
     `ERROR ` appears in stdout or stderr; no skip marker appears; and no raw line beginning
     `BLOCKED ` appears in stdout;
  2. **static and runtime SCOPE summaries:** stdout contains exactly two lines matching
     `^ok SCOPE \([0-9]+ checks\)$` with positive check counts (static and runtime), and no
     `^FAIL SCOPE/` line appears in stdout or stderr; each of
     `ok SCOPE/runtime-host-log-present`,
     `ok SCOPE/runtime-host-metrics-schema-arithmetic`,
     `ok SCOPE/runtime-host-metrics-required-scopes`,
     `ok SCOPE/runtime-host-session-lifecycle`, `ok SCOPE/runtime-host-blocked-evidence`,
     `ok SCOPE/runtime-host-no-failure-or-silent-exit-lines`,
     `ok SCOPE/runtime-guest-log-present`,
     `ok SCOPE/runtime-guest-metrics-schema-arithmetic`,
     `ok SCOPE/runtime-guest-metrics-required-scopes`,
     `ok SCOPE/runtime-guest-session-lifecycle`,
     `ok SCOPE/runtime-guest-markers-status-zero`,
     `ok SCOPE/runtime-guest-privileged-kernel-evidence`,
     `ok SCOPE/runtime-guest-privileged-stats`,
     `ok SCOPE/runtime-guest-no-failure-or-silent-exit-lines`,
     `ok SCOPE/runtime-reports-clean-and-exact-blocked`, and
     `ok SCOPE/runtime-reports-supplied` appears exactly once; and
     `ok SCOPE/readonly-git-status-unchanged` appears exactly once in each of the static and
     runtime audit invocations (twice in total);
  3. **audit honesty:** the `ok SCOPE/explicit-nonzero-failure-anchors` static check line
     appears once per audit invocation (twice in total), covering the gate's explicit `FAIL
     scope audit:` refusals for a missing audit script, report, or evidence; and the runtime
     audit's passing checks observe the host blocked evidence, the privileged VM kernel
     evidence, the required `METRIC` scopes, the session lifecycles, and the absence of
     failure lines, each relayed as its runtime check line;
  4. **cleanup:** after the gate exits, `/proc/self/mountinfo` has no entry under `/tmp/wmvm.`
     or `leanin-fuse-writable-mounted-host.`, no leftover `qemu`, VM, or server process remains
     naming `/tmp/wmvm.` or the server invocation, and no new `/tmp/wmvm.*` temporary staging
     tree created by this run remains; the host main, fault, backing, and passthrough sessions
     each emit exactly one `clean-unmount mountpoint=.+ gone=1` line; the five guest session
     unmounts are verified inside the gate and relayed as the runtime audit's single
     `ok SCOPE/runtime-guest-session-lifecycle` line; and the guest markers and
     `GUEST-PASS writable-vm` are present exactly once each.
- **Why:** pins the final gate's seventh `scope audit` step, static and runtime audit execution
  over current-run artifacts, runtime failure, blocker, VM, `METRIC`, and lifecycle checks, and
  clean shutdown.
