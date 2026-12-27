# Mounted extended-operation host behavior contract

Behavior of the nested `extended-mounted` package, its projection server executable, and the
host projection suite under `tests/extended-mounted/`, expressed through the public
`tests/extended-mounted/host_suite.sh` script boundary, the built
`tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted` server executable over
`/dev/fuse`, `fusermount3`, and the `unshare -Urm` mount wrapper, the mounted projection fixture
paths (`ext/mutable.txt`, `ext/readonly.txt`, `ext/perm-0444.txt`, `ext/deny.txt`,
`ext/dir-0555`, `data/backing.bin`, `cred/owned.txt`, `cred/policy.txt`, and roots `/`, `/ext`,
`/data`, `/cred`), the relayed `ok extended-mounted-host-projection:` evidence lines, the server
`READY`/`BLOCKED`/`STATS`/`DONE` report protocol, `/proc/self/mountinfo`, and repository status.

Each scenario names its actor, the external boundary it crosses, the observable state and
actions, the relation that must hold, and the requirement intent.

---

### XM1

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) and
  package builder at the worktree root inside the flake dev shell.
- **Boundary:** the nested Lake package build in `tests/extended-mounted/`, the built executable
  `tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted` invoked with invalid
  argument lists, and `tests/extended-mounted/host_suite.sh` invoked with `LEANIN_FUSE_WORKTREE`
  pointing at a temporary empty root whose built server prerequisite is missing.
- **Given:** the worktree with `tests/extended-mounted/` present; a flake dev shell providing
  `lake`, `nix`, `python3`, `fusermount3`, and `unshare`; `/dev/fuse` present; a temporary
  directory created outside the repository by the contract script; no built server at the
  missing worktree path.
- **When:** the scenario runs `(cd tests/extended-mounted && lake build)` from the worktree root,
  invokes the built server with no arguments, with an unknown mode, and with incomplete or
  over-arity `projection` arguments under an isolated `TMPDIR`, and invokes
  `LEANIN_FUSE_WORKTREE="$tmp/missing" bash tests/extended-mounted/host_suite.sh` under a bounded
  watchdog.
- **Then:**
  1. `lake build` in `tests/extended-mounted` exits `0` and produces an executable
     `tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted` (the file exists and
     is executable);
  2. each invalid server invocation exits exactly `2`, writes to stderr the exact usage line
     `usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>`,
     emits no `READY ` line on stdout or stderr, creates no report file at any passed report
     path, and creates no temporary file or directory under the invocation's `TMPDIR`;
  3. the missing-server `host_suite.sh` invocation exits nonzero (not `0`, not a skip or watchdog
     expiry), prints to stderr a `FAIL extended-mounted-host:` line naming the missing built
     server path
     `$tmp/missing/tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted`, prints
     no `ok extended-mounted-host: projection evidence verified` line and no
     `ok extended-mounted-host-projection:` line, and leaves no mount under `$tmp` and no
     temporary tree created under `$tmp/missing` beyond the scenario's own empty directory;
  4. the scenario cleans its temporary tree on every exit path and leaves no mount or server
     process behind.
- **Why:** the nested package must build as a real package, expose a machine-checkable CLI
  preflight that refuses invalid invocations with an exact usage line and nonzero exit, and fail
  loudly rather than skip when its built server prerequisite is absent.

### XM2

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`, running
  inside the suite's `unshare -Urm` wrapper) invoking the host projection suite from the worktree
  root inside the flake dev shell.
- **Boundary:** `bash tests/extended-mounted/host_suite.sh` — its stdout, stderr, and exit status,
  the relayed `ok extended-mounted-host-projection:` client evidence lines and their parsed
  `READY`/`DONE`/`STATS` fields, the mounted projection mountpoint and fixture paths
  (`ext/mutable.txt`, `ext/readonly.txt`, `ext/perm-0444.txt`, `ext/deny.txt`, `ext/dir-0555`,
  `data/backing.bin`, `cred/owned.txt`, `cred/policy.txt`, roots `/`, `/ext`, `/data`, `/cred`),
  `/proc/self/mountinfo`, and `git status --porcelain=v1 -uall` over the repository.
- **Given:** the built server executable and LeanIn shared libraries present from the package
  build; `/dev/fuse`, `fusermount3`, `python3`, and `unshare`; the worktree's
  tracked/untracked status captured immediately before the scenario invokes `host_suite.sh`;
  temporary trees created by `host_suite.sh` under
  `${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-host.XXXXXX` and removed by its cleanup trap; the
  deterministic fixture bytes (`ext/mutable.txt` 25 bytes, `ext/readonly.txt` 26 bytes,
  `ext/perm-0444.txt` 25 bytes, `ext/deny.txt` 27 bytes, `data/backing.bin` 262144 bytes,
  `cred/owned.txt` 26 bytes, `cred/policy.txt` 27 bytes).
- **When:** from the worktree root the scenario runs `timeout 180 bash tests/extended-mounted/host_suite.sh`,
  capturing stdout, stderr, and exit status; then captures `git status --porcelain=v1 -uall` and
  checks for `__pycache__` or `*.pyc` under `tests/extended-mounted/` immediately after.
- **Then:**
  1. **completion:** exit status is `0`; stdout's final line is exactly
     `ok extended-mounted-host: projection evidence verified`; no line beginning `FAIL ` appears
     in stdout or stderr; no skip marker appears; no raw `BLOCKED ` or `ERROR ` line appears in
     the captured output;
  2. **READY bindings:** stdout contains exactly one
     `ok extended-mounted-host-projection: READY ...` line with `mountTool=fusermount3`,
     `mountToolVersion` matching `[0-9]+(\.[0-9]+)+`, `protocol` matching `7\.[0-9]+`, numeric
     `flags` with `(flags & 8192) != 0` (`FUSE_DO_READDIRPLUS`), numeric `flags2` with
     `(flags2 & 32) != 0` (`FUSE_PASSTHROUGH`), `maxStackDepth=1`, `passthrough=negotiated`,
     `mode=writable`, `pump=leanin-iosource`, and a `mountpoint` under
     `${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-host.` ending `/run/mnt`, outside the
     repository;
  3. **DONE/STATS/clean-unmount bindings:** stdout contains exactly one
     `ok extended-mounted-host-projection: DONE ...` line with `status=ok`,
     `cleanUnmount=ok`, `mountTool=fusermount3`, and `mountToolVersion`, `protocol`, and
     `mountpoint` equal to the parsed READY fields; the single parsed `STATS` line has numeric
     extended-op counters `readdirplus`, `readlink`, `getxattr`, `listxattr`, `statx`, `lseek`,
     `fsyncdir`, `symlink`, `link`, `mknod`, `setxattr`, `removexattr`, `fallocate`, and
     `copy_file_range` all `>= 1`, and `activeEntries=0`, `activeHandles=0`, `openHandles=0`,
     `releaseFailures=0`, `closeFailures=0`, `readsBacking=0`, `opensBackingWritable=0`,
     `writeThroughFailures=0`, and `fetchFailures=0`; stdout contains exactly one
     `ok extended-mounted-host-projection: clean-unmount mountpoint=<READY mountpoint> gone=1`
     line and one `ok extended-mounted-host-projection: suite complete` line;
  4. **fixture and readdirplus evidence:** stdout contains exactly one each of
     `ok extended-mounted-host-projection: readdirplus path=/ exact=1 attrs=exact`,
     `ok extended-mounted-host-projection: readdirplus path=/ext exact=1 attrs=exact`,
     `ok extended-mounted-host-projection: readdirplus path=/data exact=1 attrs=exact`,
     `ok extended-mounted-host-projection: readdirplus path=/cred exact=1 attrs=exact`,
     `ok extended-mounted-host-projection: fixture path=ext/mutable.txt bytes=25 exact=1`,
     `ok extended-mounted-host-projection: fixture path=ext/readonly.txt bytes=26 exact=1`,
     `ok extended-mounted-host-projection: fixture path=ext/perm-0444.txt bytes=25 exact=1`,
     `ok extended-mounted-host-projection: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm`,
     `ok extended-mounted-host-projection: fixture path=data/backing.bin size=262144 mode=438`,
     `ok extended-mounted-host-projection: fixture path=cred/owned.txt bytes=26 mode=420`, and
     `ok extended-mounted-host-projection: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm`;
  5. **namespace/metadata operations:** stdout contains exactly one each of
     `ok extended-mounted-host-projection: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk`,
     `ok extended-mounted-host-projection: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1`,
     `ok extended-mounted-host-projection: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1`,
     `ok extended-mounted-host-projection: fsyncdir paths=root,ext ok=1`,
     `ok extended-mounted-host-projection: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1`,
     `ok extended-mounted-host-projection: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact`,
     `ok extended-mounted-host-projection: statx path=cred/owned.txt attrs=exact`, and
     `ok extended-mounted-host-projection: statx path=ext/xe-missing errno=2`;
  6. **host permission/policy refusals:** stdout contains exactly one each of
     `ok extended-mounted-host-projection: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-projection: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-projection: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged`,
     `ok extended-mounted-host-projection: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged`, and
     `ok extended-mounted-host-projection: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged`;
  7. **no repository writes:** the worktree's `git status --porcelain=v1 -uall` immediately after
     `host_suite.sh` is identical to the snapshot immediately before it, and no `__pycache__`
     directory or `*.pyc` file exists under `tests/extended-mounted/` after the run;
  8. **cleanup:** `/proc/self/mountinfo` has no entry under
     `leanin-fuse-extended-mounted-host.`; no newly created temporary tree matching
     `${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-host.*` remains after the script exits; no
     leftover process whose command line contains the READY mountpoint or the server invocation
     remains.
- **Why:** the unprivileged host mounts the projection server through the LeanIn pump and native
  shim, serves the full namespace/metadata extended-operation surface and host permission
  refusals, reports mount tool, version, and protocol bound to DONE, cleans up completely, and
  leaves the repository untouched.

### XM3

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`, running
  inside the suite's `unshare -Urm` wrapper) invoking `host_suite.sh` from the worktree root
  inside the flake dev shell.
- **Boundary:** `bash tests/extended-mounted/host_suite.sh` output, exit status, and the
  `ok extended-mounted-host-projection:` xattr evidence lines for mounted `ext/xt-xattr` and
  hard-linked `ext/xt-xshare`/`ext/xe-xhard`, mounted permission/policy entries
  (`ext/readonly.txt`, `ext/perm-0444.txt`, `ext/deny.txt`), and `/proc/self/mountinfo`.
- **Given:** the built server executable and LeanIn shared libraries, `/dev/fuse`,
  `fusermount3`, `python3`, and `unshare` as in XM2; deterministic fixture entries; xattr value
  constants `value-one` (9 bytes) and `value-two-longer` (15 bytes), 255-byte accepted name,
  256-byte over-long name; mounted xattr behavior observes kernel/VFS filtering (empty and
  256-byte names return `ERANGE`, 255-byte name succeeds; embedded-NUL names are truncated by
  the syscall layer and are not asserted mounted).
- **When:** from the worktree root the scenario runs
  `timeout 180 bash tests/extended-mounted/host_suite.sh`, capturing stdout, stderr, and exit
  status, and asserts the xattr evidence, permission refusals, STATS, and completion relations.
- **Then:**
  1. **xattr matrix:** stdout contains exactly one line
     `ok extended-mounted-host-projection: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1`
     (asserting the mounted `ERANGE`/`EEXIST`/`ENODATA` outcomes, size-0 size query, 1-byte
     get/list `ERANGE`, and 255-byte name success);
  2. **shared xattrs across hard link:** stdout contains exactly one
     `ok extended-mounted-host-projection: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1`
     line;
  3. **permission/policy refusals:** stdout contains exactly one each of
     `ok extended-mounted-host-projection: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-projection: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-projection: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged`, and
     `ok extended-mounted-host-projection: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged`;
  4. **STATS and completion:** the single parsed `STATS` line has `getxattr>=1`, `listxattr>=1`,
     `setxattr>=1`, `removexattr>=1`, `activeEntries=0`, and `activeHandles=0`; the gate exits
     `0`, stdout's final line is
     `ok extended-mounted-host: projection evidence verified`, no `FAIL ` line appears, and
     `ok extended-mounted-host-projection: clean-unmount mountpoint=<READY mountpoint> gone=1`
     is present with no mount under `leanin-fuse-extended-mounted-host.` remaining in
     `/proc/self/mountinfo`;
  5. **no repository writes:** `git status --porcelain=v1 -uall` after the run equals the
     snapshot before it, and no `__pycache__` or `*.pyc` exists under `tests/extended-mounted/`.
- **Why:** pins the mounted xattr contract (create/replace/list/remove, size queries, `ERANGE`,
  policy/mode/read-only refusals, hard-link sharing) at the external mount syscall boundary while
  recording the observed kernel/VFS name filtering.

### XM4

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`, running
  inside the suite's `unshare -Urm` wrapper) invoking `host_suite.sh` from the worktree root
  inside the flake dev shell.
- **Boundary:** `bash tests/extended-mounted/host_suite.sh` output, exit status, and the
  `ok extended-mounted-host-projection:` content evidence lines for mounted `ext/xt-falloc.bin`,
  `ext/xt-src.txt`, and `ext/xt-dst.txt`, destination refusal checks (`ext/readonly.txt`,
  `ext/perm-0444.txt`), STATS, and `/proc/self/mountinfo`.
- **Given:** the built server executable and LeanIn shared libraries and prerequisites as in XM2;
  deterministic fixture; client umask `0`; mounted behavior observes kernel/VFS filtering:
  `fallocate(fd, 0, 0, 4096)` allocates 4096 zero bytes; write `abc`; `KEEP_SIZE` past the end
  leaves size and bytes; `PUNCH_HOLE|KEEP_SIZE` over 0..2 yields `\0\0c` plus zeros; zero-length
  fallocate returns mounted `EINVAL` (22) with unchanged size and bytes and is recorded
  `kernel-filtered=1`; unsupported mode `0x8` returns `EOPNOTSUPP` (95); `copy_file_range` copies
  exact 8 bytes and offset 6 bytes at offset 5 to 3 (destination 9 bytes with a 3-zero-byte
  gap), zero-length returns `0` with unchanged destination, `flags=1` returns `EINVAL` (22) with
  unchanged destination; destination open refusals `EROFS`/`EACCES` leave bytes unchanged.
- **When:** from the worktree root the scenario runs
  `timeout 180 bash tests/extended-mounted/host_suite.sh`, capturing stdout, stderr, and exit
  status, and asserts the content-operation evidence, refusal isolation, STATS, and completion
  relations.
- **Then:**
  1. **fallocate evidence:** stdout contains exactly one
     `ok extended-mounted-host-projection: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1`
     line;
  2. **copy_file_range evidence:** stdout contains exactly one
     `ok extended-mounted-host-projection: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact`
     line;
  3. **destination refusal isolation:** stdout contains exactly one each of
     `ok extended-mounted-host-projection: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-projection: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged`, and
     `ok extended-mounted-host-projection: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged`;
  4. **STATS and completion:** the single parsed `STATS` line has `fallocate>=1`,
     `copy_file_range>=1`, `activeEntries=0`, and `activeHandles=0`; the gate exits `0` with
     final line `ok extended-mounted-host: projection evidence verified`, no `FAIL ` line, READY
     and DONE `protocol`/`mountpoint`/`mountToolVersion` bound as in XM2, and
     `ok extended-mounted-host-projection: clean-unmount mountpoint=<READY mountpoint> gone=1`
     with no mount under `leanin-fuse-extended-mounted-host.` in `/proc/self/mountinfo`;
  5. **no repository writes:** `git status --porcelain=v1 -uall` after the run equals the
     snapshot before it, and no `__pycache__` or `*.pyc` exists under `tests/extended-mounted/`.
- **Why:** pins mounted fallocate and copy_file_range content semantics, permitted-mode
  forwarding through STATS, destruction-free error paths, and the observed user-visible errnos
  for kernel-filtered calls.

### XM5

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`,
  `unshare -Urm`) invoking the host projection suite; the mounted client opens
  `data/backing.bin` read-only.
- **Boundary:** `LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$tmp/evidence" bash tests/extended-mounted/host_suite.sh`
  — its stdout, stderr, and exit status, the copied server report
  `$tmp/evidence/report.projection`, the relayed `ok extended-mounted-host-projection:` evidence
  lines (`READY`, `backing-read-open`, `blocker`, extended-operation lines, `STATS`, `DONE`,
  `clean-unmount`, `suite complete`), and `/proc/self/mountinfo`.
- **Given:** the built server executable and LeanIn shared libraries; a temporary work tree and
  evidence directory outside the repository; an unprivileged host (no initial-namespace
  `CAP_SYS_ADMIN`); the deterministic seeded remote record `data/backing.bin` of 262144 bytes in
  the projection state root; the fixture's backing entry logical id 1; the projection server
  mounted through `Device.runMountedAsync` with `MountOptions` (`fsname :=
  "leanin-fuse-extended-mounted"`, `writable := true`) inside one explicit caller-owned entry
  executor/carrier loop and pump.
- **When:** from the worktree root the scenario runs
  `LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$tmp/evidence" timeout 180 bash tests/extended-mounted/host_suite.sh`,
  capturing stdout, stderr, and exit status; then inspects `$tmp/evidence/report.projection` and
  the captured output.
- **Then:**
  1. **blocked branch and exact raw report line:** `host_suite.sh` exits `0`; stdout contains
     exactly one `READY` line (parsed for `protocol` and `mountpoint`); stdout contains exactly
     one `ok extended-mounted-host-projection: backing-read-open path=data/backing.bin mode=blocked errno=1 blocked-lines=1 cache=exact remote=exact`
     line (must be `mode=blocked`, not `privileged`, on this unprivileged host);
     `$tmp/evidence/report.projection` contains exactly one line matching
     `^BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=([0-9]+\.[0-9]+) mountpoint=(.+)$`,
     and the captured protocol and mountpoint groups equal the parsed READY `protocol` and
     `mountpoint` exactly; the report has no `ERROR ` or `ERROR-DETAIL ` line;
  2. **structured relayed blocker and no leak/masking:** stdout contains exactly one
     `ok extended-mounted-host-projection: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=<READY protocol> mountpoint=<READY mountpoint> blocked-lines=1`
     line; no line in stdout or stderr begins with `BLOCKED ` or `ERROR ` (the raw report line
     stays in the report file); no `FAIL ` line appears; the gate does not exit nonzero to mask
     the expected nonfatal refusal;
  3. **honest STATS (no fallback or fabrication):** the single parsed `STATS` line has
     `registerFailures=1`, `adapterRegisterFailures=1`, `opensBacking=0`, `kernelOpens=0`,
     `kernelCloses=0`, `readsBacking=0`, `opensBackingWritable=0`, `releaseFailures=0`,
     `closeFailures=0`, `activeEntries=0`, `activeHandles=0`, and `openHandles=0`;
  4. **continued extended operations after the blocker:** the same client run contains the
     extended-operation evidence lines emitted after the backing read-open (`perm-readonly`,
     `symlink`, `hardlink`, `mknod`, `fsyncdir`, `xattr`, `xattr-link`, `fallocate`,
     `copy-file-range`, `lseek`, and `statx` lines as in XM2–XM4), and in the captured output the
     `blocker` and `backing-read-open` lines precede those extended-operation lines (they are
     performed in the same mount after the EPERM refusal);
  5. **completion and cleanup:** stdout ends with
     `ok extended-mounted-host: projection evidence verified`; the single `DONE` line has
     `status=ok` and `cleanUnmount=ok` with `mountTool=fusermount3` and `mountToolVersion`,
     `protocol`, and `mountpoint` bound to READY; `clean-unmount mountpoint=<READY mountpoint>
     gone=1` and `suite complete` are present; `/proc/self/mountinfo` has no entry under
     `leanin-fuse-extended-mounted-host.`; no temporary host tree remains; no leftover server
     process remains; no `__pycache__` or `*.pyc` was created under `tests/extended-mounted/`
     and repository status is unchanged.
- **Why:** the unprivileged host reports the exact backing-registration `EPERM` blocker bound to
  the negotiated protocol and mountpoint without masking or fabricating kernel success, while the
  same mount continues serving userspace extended operations and unmounts cleanly.

### XM6

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`, running
  inside the suite's `unshare -Urm` wrapper) invoking the host suite from the worktree root inside
  the flake dev shell.
- **Boundary:** `LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$tmp/evidence" bash
  tests/extended-mounted/host_suite.sh` — its stdout, stderr, and exit status, the relayed
  `ok extended-mounted-host-passthrough:` evidence lines (`READY`, `backing-write-open`,
  `blocker`, fixture/readdirplus/statx/extended-operation/permission lines, `STATS`, `DONE`,
  `clean-unmount`, `suite complete`), the copied passthrough report
  `$tmp/evidence/report.passthrough`, the passthrough mountpoint fixture paths (`/`,
  `/backing.txt`, `/ext`, `/cred`, `/sub`), the host backing file
  `<host temp>/run-passthrough/backing.txt`, `/proc/self/mountinfo`, and repository status.
- **Given:** the built extended-mounted server executable and LeanIn shared libraries;
  `/dev/fuse`, `fusermount3`, `python3`, and `unshare`; temporary host trees under
  `${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-host.XXXXXX` with projection and passthrough
  workdirs (`run`, `run-passthrough`); deterministic passthrough fixture bytes
  (`ext/mutable.txt` 25 bytes, `ext/readonly.txt` 26 bytes, `ext/perm-0444.txt` 25 bytes,
  `ext/deny.txt` 27 bytes, `cred/owned.txt` 26 bytes, `cred/policy.txt` 27 bytes), a
  262144-byte deterministic host backing file created before server start, and the synthetic
  `.metadata.json` entry present in every directory listing from `Fuse.Provider.list` (including
  passthrough; the client skips its stat/content).
- **When:** from the worktree root the scenario runs
  `LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$tmp/evidence" timeout 180 bash tests/extended-mounted/host_suite.sh`,
  capturing stdout, stderr, and exit status; it captures `git status --porcelain=v1 -uall`
  before and after the run and checks for `__pycache__` or `*.pyc` under
  `tests/extended-mounted/` afterwards.
- **Then:**
  1. **completion and compatibility:** `host_suite.sh` exits `0`; stdout's final line is exactly
     `ok extended-mounted-host: projection evidence verified` and stdout contains exactly one
     `ok extended-mounted-host: passthrough evidence verified` line; no line beginning `FAIL `
     appears in stdout or stderr; no skip marker appears; no raw `BLOCKED ` or `ERROR ` line
     appears in the captured output;
  2. **passthrough READY bindings:** stdout contains exactly one
     `ok extended-mounted-host-passthrough: READY ...` line with `mountTool=fusermount3`, dotted
     `mountToolVersion`, `protocol` matching `7\.[0-9]+`, numeric `flags` with
     `(flags & 8192) != 0`, numeric `flags2` with `(flags2 & 32) != 0`, `maxStackDepth=1`,
     `passthrough=negotiated`, `mode=writable`, `pump=leanin-iosource`, and `mountpoint` equal to
     `<host temp>/run-passthrough/mnt` outside the repository;
  3. **DONE/STATS/clean-unmount bindings:** exactly one passthrough `DONE` line has `status=ok`,
     `cleanUnmount=ok`, `mountTool=fusermount3`, and `mountToolVersion`, `protocol`, and
     `mountpoint` equal to the parsed READY fields; the single passthrough `STATS` line has
     numeric extended-op counters `readdirplus`, `readlink`, `getxattr`, `listxattr`, `statx`,
     `lseek`, `fsyncdir`, `symlink`, `link`, `mknod`, `setxattr`, `removexattr`, `fallocate`,
     and `copy_file_range` all `>= 1`; `activeEntries=0`, `activeHandles=0`,
     `releaseFailures=0`, `closeFailures=0`, `readsBacking=0`, `backingWriteRefusals=0`;
     `opensVirtual>=1`, `readsVirtual>=1`, `releases>=1`, `metadataRequests>=1`,
     `writeRequests>=1`, `userspaceWrites>=1`, `deniedOpens>=1`; exactly one
     `ok extended-mounted-host-passthrough: clean-unmount mountpoint=<READY mountpoint> gone=1`
     line and one `ok extended-mounted-host-passthrough: suite complete` line;
  4. **fixture/listings/readdirplus evidence:** stdout contains exactly one each of
     `ok extended-mounted-host-passthrough: readdirplus path=/ exact=1 attrs=exact`,
     `ok extended-mounted-host-passthrough: readdirplus path=/ext exact=1 attrs=exact`,
     `ok extended-mounted-host-passthrough: readdirplus path=/cred exact=1 attrs=exact`,
     `ok extended-mounted-host-passthrough: readdirplus path=/sub exact=1 attrs=exact`,
     `ok extended-mounted-host-passthrough: fixture path=ext/mutable.txt bytes=25 exact=1`,
     `ok extended-mounted-host-passthrough: fixture path=ext/readonly.txt bytes=26 exact=1`,
     `ok extended-mounted-host-passthrough: fixture path=ext/perm-0444.txt bytes=25 exact=1`,
     `ok extended-mounted-host-passthrough: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm`,
     `ok extended-mounted-host-passthrough: fixture path=backing.txt size=262144 mode=438`,
     `ok extended-mounted-host-passthrough: fixture path=cred/owned.txt bytes=26 mode=420`,
     `ok extended-mounted-host-passthrough: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm`,
     `ok extended-mounted-host-passthrough: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact`,
     `ok extended-mounted-host-passthrough: statx path=cred/owned.txt attrs=exact`, and
     `ok extended-mounted-host-passthrough: statx path=ext/xe-missing errno=2`;
  5. **extended-operation and permission/refusal evidence:** stdout contains exactly one each of
     the passthrough session lines
     `ok extended-mounted-host-passthrough: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk`,
     `ok extended-mounted-host-passthrough: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1`,
     `ok extended-mounted-host-passthrough: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1`,
     `ok extended-mounted-host-passthrough: fsyncdir paths=root,ext ok=1`,
     `ok extended-mounted-host-passthrough: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1`,
     `ok extended-mounted-host-passthrough: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1`,
     `ok extended-mounted-host-passthrough: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1`,
     `ok extended-mounted-host-passthrough: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact`,
     `ok extended-mounted-host-passthrough: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1`,
     `ok extended-mounted-host-passthrough: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-passthrough: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged`,
     `ok extended-mounted-host-passthrough: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged`,
     `ok extended-mounted-host-passthrough: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged`, and
     `ok extended-mounted-host-passthrough: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged`;
  6. **exact EPERM writable-backing blocker and no masking:** stdout contains exactly one
     `ok extended-mounted-host-passthrough: backing-write-open path=backing.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged`
     line (must be `mode=blocked` on this unprivileged host); exactly one structured
     `ok extended-mounted-host-passthrough: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=<READY protocol> mountpoint=<READY passthrough mountpoint> blocked-lines=1`
     line; `$tmp/evidence/report.passthrough` contains exactly one line matching
     `^BLOCKED phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=([0-9]+\.[0-9]+) mountpoint=(.+)$`
     whose groups equal the parsed READY `protocol` and `mountpoint`; the report has no `ERROR `
     or `ERROR-DETAIL ` line; the single passthrough `STATS` line has `registerFailures>=1`,
     `adapterRegisterFailures>=1`, `opensBacking=0`, `opensBackingWritable=0`, `kernelOpens=0`,
     `kernelCloses=0`, `readsBacking=0`; the blocked `backing-write-open` line records
     `backing=unchanged`, proving the host backing file bytes still equal the initial deterministic
     262144-byte payload;
  7. **continued operations after the blocker:** in the captured passthrough output the
     `backing-write-open` and `blocker` lines precede the passthrough extended-operation lines
     (`perm-readonly`, `symlink`, `hardlink`, `mknod`, `fsyncdir`, `xattr`, `xattr-link`,
     `fallocate`, `copy-file-range`, `lseek`, and `statx`); all those checks run in the same mount
     after the EPERM refusal;
  8. **no repository writes and cleanup:** `git status --porcelain=v1 -uall` after the run equals
     the snapshot before it; no `__pycache__` or `*.pyc` exists under `tests/extended-mounted/`;
     `/proc/self/mountinfo` has no entry under `leanin-fuse-extended-mounted-host.`; no new
     temporary host tree remains; no leftover server process remains; both the projection and
     passthrough mountpoints are gone.
- **Why:** the unprivileged host passthrough mount serves the full extended-operation surface
  through `Fuse.Mem`/`Passthrough`/`Backing`/`Device.runMountedAsync` with `MountOptions`,
  reports the exact EPERM
  backing-registration refusal bound to READY without masking, continues serving virtual extended
  operations and leaves the host backing file unchanged, and unmounts cleanly.

### XM7

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the built `leanin-fuse-extended-mounted` executable from the worktree root inside the flake dev
  shell.
- **Boundary:** the built executable
  `tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted` invoked with invalid
  passthrough argument lists, the pinned invalid projection/general argument classes, a projection
  invocation whose mountpoint directory does not exist, and a passthrough invocation whose
  backing file does not exist; each server invocation's stdout, stderr, exit status, and report
  file under a temporary directory outside the repository; `/proc/self/mountinfo`.
- **Given:** the built extended-mounted server executable and LeanIn libraries; a temporary
  directory outside the repository containing an existing empty mountpoint path for the
  passthrough missing-backing case, a nonexistent mountpoint path for the projection
  mount-failure case, a nonexistent backing path for the passthrough failure case, report paths
  that do not yet exist, and an isolated `TMPDIR` for invalid-invocation temp checks; an
  unprivileged caller lacking initial-namespace `CAP_SYS_ADMIN` (so mount attempts fail); and
  `PYTHONDONTWRITEBYTECODE=1` in the environment.
- **When:** the scenario invokes the built server directly under bounded watchdogs with the
  invalid passthrough arities `passthrough` alone, `passthrough <mnt>`, `passthrough <mnt>
  <backing>`, and `passthrough <mnt> <backing> <report> extra`; the pinned invalid projection and
  general classes (no args, unknown mode `bogus-mode`, incomplete and over-arity `projection`);
  `projection <nonexistent-mountpoint> <temp-state-root> <report>`; and `passthrough
  <temp-mountpoint> <nonexistent-backing-file> <report>`. It then inspects report files,
  `/proc/self/mountinfo`, and temporary directories.
- **Then:**
  1. **invalid passthrough usage:** each invalid passthrough invocation exits exactly `2`, writes
     to stderr exactly `usage: leanin-fuse-extended-mounted passthrough <mountpoint>
     <backing-path> <report-path>`, writes nothing to stdout, emits no `READY ` line, creates no
     report file at the passed report path, and creates no entries under the invocation's
     isolated `TMPDIR`;
  2. **pinned projection/general usage preserved:** no-args, unknown-mode, and incomplete/over-arity
     projection invocations still exit `2` with stderr exactly
     `usage: leanin-fuse-extended-mounted projection <mountpoint> <state-root> <report-path>`,
     no stdout `READY` line, no report file at any passed report path, and no temporary entries;
  3. **projection mount failure:** `projection <nonexistent-mountpoint> <temp-state-root>
     <report>` exits `1` (not timeout or `0`); its report contains exactly one
     `BLOCKED phase=mount mountTool=fusermount3 mountToolVersion=<dotted-version>
     mountpoint=<nonexistent-mountpoint> detail=<non-empty>` line, contains no `READY ` line and
     no `DONE ` line, and `/proc/self/mountinfo` has no entry for `<nonexistent-mountpoint>` or
     any temporary path;
  4. **passthrough missing backing file:** `passthrough <temp-mountpoint> <nonexistent-backing>
     <report>` exits `1` (not timeout or `0`); its report contains exactly one
     `ERROR phase=backing-file mountTool=fusermount3 mountpoint=<temp-mountpoint>
     detail=<non-empty>` line, contains no `READY ` line and no `BLOCKED ` line, and
     `/proc/self/mountinfo` has no entry for `<temp-mountpoint>` or any temporary path;
  5. **cleanup and no repository writes:** the scenario leaves no mount under any temporary path,
     no leftover server process, and no temporary tree created under the repository; `git status
     --porcelain=v1 -uall` after the scenario equals the snapshot before it; no `__pycache__` or
     `*.pyc` exists under `tests/extended-mounted/`; and the scenario removes its own temporary
     directory on every exit path.
- **Why:** the multi-mode CLI keeps its pinned projection/general usage contract while printing
  the mode-specific passthrough usage line for invalid passthrough invocations, both startup
  failure paths report their exact blocker or error and exit nonzero without mounting or leaking
  temporary state, and startup failures stay loud rather than skipped.

### XM8

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`) invoking
  the full gate from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/extended-mounted/run.sh` — its stdout/stderr and exit status (build
  steps, host projection/passthrough evidence, privileged VM step summary, raw report
  READY/STATS/DONE lines printed by the gate), the relayed
  `ok extended-mounted-host-*: METRIC ...` and `ok extended-vm-*: METRIC ...` lines, and
  repository/temp state.
- **Given:** built extended-mounted server/libraries; `/dev/fuse`, `fusermount3`, `python3`,
  `unshare`, `nix`, accessible `/dev/kvm`; cached VM image
  `/nix/store/gwgld47wlw19lns7p9kbap0zvhsxbd38-nixos-vm`; deterministic fixture and metric
  constants (`METRIC_LATENCY_COUNT=64`, `METRIC_CHUNK_SIZE=4096`,
  `METRIC_THROUGHPUT_COUNT=256`, `METRIC_THROUGHPUT_BYTES=1048576`, `XATTR_VALUE1` 9 bytes ×
  64 = 576, `BACKING_SIZE=262144`, kernel backing chunks=64).
- **When:** from the worktree root the scenario runs
  `timeout 420 bash tests/extended-mounted/run.sh`, capturing stdout, stderr, and exit status;
  it captures `git status --porcelain=v1 -uall` before and after and checks temp/cache/mount
  state after.
- **Then:**
  1. **gate completion and steps:** exit status is `0`; stdout's final line is exactly
     `ok tests/extended-mounted/run.sh`; stdout contains exactly one each of
     `ok build writable-projection example`, `ok build leanin-fuse-device package`,
     `ok build extended-mounted package`, `ok host projection evidence`,
     `ok host passthrough evidence`, `ok privileged VM passthrough`; no `FAIL ` line in
     stdout/stderr; no skip marker; no raw `BLOCKED ` or `ERROR ` line in captured output;
  2. **host METRIC lines:** stdout contains exactly one each of:
     - `ok extended-mounted-host-projection: METRIC mountTool=fusermount3
       mountToolVersion=<dotted> protocol=7.<minor> pump=leanin-iosource
       scope=extended-projection op=copy_file_range phase=latency count=64 bytes=262144
       elapsedNs=<n> minNs=<n> p50Ns=<n> p95Ns=<n> p99Ns=<n> maxNs=<n>`;
     - `ok extended-mounted-host-projection: METRIC ... scope=extended-projection
       op=copy_file_range phase=throughput count=256 bytes=1048576 elapsedNs=<n>
       rateMiBps=<d>.<ddd>`;
     - `ok extended-mounted-host-projection: METRIC ... scope=extended-projection
       op=getxattr phase=latency count=64 bytes=576 ...`;
     - `ok extended-mounted-host-passthrough: METRIC ... scope=extended-virtual
       op=copy_file_range phase=latency count=64 bytes=262144 ...`;
     - `ok extended-mounted-host-passthrough: METRIC ... scope=extended-virtual
       op=copy_file_range phase=throughput count=256 bytes=1048576 ... rateMiBps=<d>.<ddd>`;
     - `ok extended-mounted-host-passthrough: METRIC ... scope=extended-virtual op=getxattr
       phase=latency count=64 bytes=576 ...`;
     and contains zero `scope=kernel-backing-read ` or `scope=kernel-backing-write ` lines
     from host labels (blocked host branch emits no kernel metrics);
  3. **VM METRIC lines:** stdout (gate relays guest lines) contains exactly one each of:
     - `ok extended-vm-projection: METRIC ... scope=extended-projection op=copy_file_range
       phase=latency count=64 bytes=262144 ...`;
     - `ok extended-vm-projection: METRIC ... scope=extended-projection op=copy_file_range
       phase=throughput count=256 bytes=1048576 ... rateMiBps=...`;
     - `ok extended-vm-projection: METRIC ... scope=extended-projection op=getxattr
       phase=latency count=64 bytes=576 ...`;
     - `ok extended-vm-projection: METRIC ... scope=kernel-backing-read op=read
       phase=latency count=64 bytes=262144 ...`;
     - `ok extended-vm-projection: METRIC ... scope=kernel-backing-read op=read
       phase=throughput count=64 bytes=262144 ... rateMiBps=...`;
     - `ok extended-vm-passthrough: METRIC ... scope=extended-virtual op=copy_file_range
       phase=latency count=64 bytes=262144 ...`;
     - `ok extended-vm-passthrough: METRIC ... scope=extended-virtual op=copy_file_range
       phase=throughput count=256 bytes=1048576 ... rateMiBps=...`;
     - `ok extended-vm-passthrough: METRIC ... scope=extended-virtual op=getxattr
       phase=latency count=64 bytes=576 ...`;
     - `ok extended-vm-passthrough: METRIC ... scope=kernel-backing-write op=write
       phase=latency count=64 bytes=262144 ...`;
     - `ok extended-vm-passthrough: METRIC ... scope=kernel-backing-write op=write
       phase=throughput count=64 bytes=262144 ... rateMiBps=...`;
     total METRIC line count over gate stdout is exactly `16` (6 host + 10 VM);
  4. **METRIC schema/quantiles/rate arithmetic:** for every METRIC line: `mountTool=fusermount3`,
     dotted `mountToolVersion`, `protocol=7.<minor>`, `pump=leanin-iosource`; positive numeric
     `count`/`bytes`/`elapsedNs`; for `phase=latency`: `minNs <= p50Ns <= p95Ns <= p99Ns <=
     maxNs` and `maxNs <= elapsedNs`; for `phase=throughput`: `rateMiBps` matches
     `bytes * 1e9 / (elapsedNs * 1048576)` within 0.002 and is printed with 3 decimals;
  5. **READY bindings:** the parsed host READY lines for
     `extended-mounted-host-projection` and `extended-mounted-host-passthrough` (as in XM2/XM6)
     have `mountToolVersion` and `protocol` equal to every METRIC field for that label; the raw
     pooled VM report READY lines printed by the gate (three READY lines keyed by report
     filename and mountpoint; projection ends `/projection/mnt`, passthrough ends
     `/passthrough/mnt`) have `mountToolVersion` and `protocol` equal to every
     `extended-vm-projection` / `extended-vm-passthrough` METRIC field respectively;
  6. **no repository writes/cleanup:** `git status --porcelain=v1 -uall` after the gate equals
     the snapshot before it; no `__pycache__`/`*.pyc` under `tests/extended-mounted/`; no newly
     created `/tmp/leanin-fuse-extended-mounted-gate.*` or `/tmp/xmvm.*` tree remains; no mounts
     under those temp prefixes in `/proc/self/mountinfo`; no leftover server/VM process.
- **Why:** pins that the full gate reports measurable latency/throughput evidence for extended
  operations on host and privileged VM through the LeanIn `IoSource` pump, binds every metric to
  the negotiated session READY, and never fabricates kernel metrics on the blocked host.

### XM9

- **Actor:** privileged NixOS QEMU guest-root user (via the full gate's VM step) invoking the
  full gate from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/extended-mounted/run.sh` — its stdout/stderr/exit, the VM step
  summary lines, guest markers relayed by the gate, `ok extended-vm-projection:` /
  `ok extended-vm-passthrough:` evidence lines, and the raw report READY/STATS/DONE lines the
  gate prints with report filename prefixes (`report.projection`, `report.passthrough`);
  `/proc/self/mountinfo`/temp state after exit.
- **Given:** built extended-mounted server/libraries; KVM-accelerated NixOS VM from the
  byte-identical flake/lock copy (`CONFIG_FUSE_PASSTHROUGH=y`, `/dev/fuse`, fuse module,
  python3/fuse3, cached image output); deterministic 262144-byte backing payload and pattern B
  for the kernel write metrics.
- **When:** from the worktree root the scenario runs
  `timeout 420 bash tests/extended-mounted/run.sh`, capturing stdout, stderr, and exit status;
  it captures repository/temp state after.
- **Then:**
  1. **gate and guest markers:** exit status `0`; final line exactly
     `ok tests/extended-mounted/run.sh`; stdout contains exactly one each of
     `GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)`,
     `GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y`, `GUEST-DEVICE /dev/fuse char=1`,
     `GUEST-MODULE fuse loaded=1`, `GUEST-PREFLIGHT server-usage-rc=2`, `GUEST-LIBS
     staged=<n> loader=/tmp/.../ld-linux-x86-64.so.2`, `GUEST-PASS extended-vm`, and a summary
     line matching `^ok vm: guest status=0 elapsed=[0-9]+s$`;
  2. **privileged kernel read passthrough (projection):** stdout contains exactly one
     `ok extended-vm-projection: backing-read-open path=data/backing.bin mode=privileged
     bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact` line; no
     `ok extended-vm-projection: blocker ` line; the projection report's raw READY/STATS/DONE
     lines printed by the gate (`report.projection:...`) show DONE `status=ok
     cleanUnmount=ok`, and STATS has `opensBacking>=1`, `kernelOpens>=1`,
     `kernelCloses == kernelOpens`, `registerFailures=0`, `readsBacking=0`, `activeEntries=0`,
     `activeHandles=0`; kernel-backing-read METRIC lines (`op=read` latency and throughput,
     count=64 bytes=262144) are present and READY-bound;
  3. **privileged kernel write passthrough (passthrough):** stdout contains exactly one
     `ok extended-vm-passthrough: backing-write-open path=backing.txt mode=privileged
     patch=12 host-exact=1 mounted-exact=1` line and exactly one
     `ok extended-vm-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1`
     line; no `ok extended-vm-passthrough: blocker ` line; the passthrough report's raw
     READY/STATS/DONE lines (`report.passthrough:...`) show DONE `status=ok cleanUnmount=ok`,
     and STATS has `opensBacking>=1`, `opensBackingWritable>=1`, `kernelOpens>=1`,
     `kernelCloses == kernelOpens`, `registerFailures=0`, `readsBacking=0`,
     `backingWriteRefusals=0`, `activeEntries=0`, `activeHandles=0`; kernel-backing-write
     METRIC lines (`op=write` latency and throughput, count=64 bytes=262144) are present and
     READY-bound;
  4. **extended operations continued in VM:** stdout contains the `extended-vm-projection:` and
     `extended-vm-passthrough:` extended-operation evidence lines
     (symlink/hardlink/mknod/fsyncdir/xattr/xattr-link/fallocate/copy-file-range/lseek/statx and
     permission/refusal lines as in XM2–XM6), and the VM session READY/DONE `/tmp/wm/...` lines
     printed by the gate are present with `DONE status=ok cleanUnmount=ok`;
  5. **summary and no failure lines:** stdout contains
     `ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted`
     and `ok vm: privileged passthrough kernel write bytes exact and STATS asserted`; no `FAIL `
     line; no skip marker; no raw `BLOCKED ` or `ERROR ` line in captured output;
  6. **no repository writes/cleanup:** `git status --porcelain=v1 -uall` unchanged across the
     gate; no `__pycache__`/`*.pyc` under `tests/extended-mounted/`; no new gate/xmvm temp tree
     remains; no mounts under temp prefixes; no leftover server/VM process.
- **Why:** pins that the privileged VM path stays valid: kernel read and write backing
  passthrough produce exact bytes with balanced kernel opens/closes and no registration
  failures, while extended operations remain served and the mount unmounts cleanly.

### XM10

- **Actor:** privileged NixOS QEMU guest-root user (via the full gate's VM credentials session)
  switching fsuid/fsgid to owner/group/other credentials.
- **Boundary:** `bash tests/extended-mounted/run.sh` — its stdout/stderr/exit, the
  `ok extended-vm-credentials:` evidence lines echoed by the gate, the raw
  `report.credentials:READY/STATS/DONE` lines printed by the gate, and
  `/proc/self/mountinfo`/temp/repository state after exit.
- **Given:** built extended-mounted server/libraries; KVM NixOS VM; deterministic credential
  fixture (`cred/owned.txt` owner uid 1000/gid 100 mode 420, `cred/policy.txt` owner 1000:100
  mode 438 `.deny .perm`, `cred/dir/` owner 1000:100); credentials owner uid 1000/gid 100,
  group uid 2000/gid 100, other uid 3001/gid 3001.
- **When:** from the worktree root the scenario runs
  `timeout 420 bash tests/extended-mounted/run.sh`, capturing stdout, stderr, and exit status;
  it captures repository/temp state after.
- **Then:**
  1. **gate completion:** exit status `0`; final line exactly
     `ok tests/extended-mounted/run.sh`; no `FAIL ` line; no skip marker; no raw `BLOCKED ` or
     `ERROR ` line in captured output;
  2. **credential evidence lines:** stdout contains exactly one each of:
     - `ok extended-vm-credentials: cred-owner user=uid1000/gid100 role=owner read=ok write=ok
       bytes=23 remote=exact cache=exact xattr-set=1 xattr-get=1 xattr-list=1`;
     - `ok extended-vm-credentials: cred-policy user=uid1000/gid100 path=cred/policy.txt
       open-errno=1 setxattr-errno=1 getxattr-errno=1 listxattr-errno=1 removexattr-errno=1
       unchanged=1`;
     - `ok extended-vm-credentials: cred-owner-namespace user=uid1000/gid100 symlink=ok mknod=ok
       hardlink=ok fallocate=ok copy-destination=ok cleanup=1`;
     - `ok extended-vm-credentials: cred-group user=uid2000/gid100 role=group read=ok
       getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13
       copy-destination-errno=13 namespace-eacces=1`;
     - `ok extended-vm-credentials: cred-other user=uid3001/gid3001 role=other read=ok
       getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13
       copy-destination-errno=13 namespace-eacces=1`;
     - `ok extended-vm-credentials: cred-denied state=unchanged bytes=unchanged xattrs=unchanged
       remote=unchanged cache=unchanged`;
     - `ok extended-vm-credentials: cred-owner-xattr-remove user=uid1000/gid100 remove=1
       get-missing-errno=61`;
  3. **credentials report bindings:** stdout contains the raw `report.credentials:READY ...`
     line with `mountTool=fusermount3`, dotted `mountToolVersion`, `protocol=7.<minor>`,
     `passthrough=negotiated`, `mode=writable`, `pump=leanin-iosource`, mountpoint
     `/tmp/wm/run/credentials/mnt`; the raw `report.credentials:DONE ...` line has `status=ok`,
     `cleanUnmount=ok`, and the same mountTool/version/protocol/mountpoint; the raw
     `report.credentials:STATS ...` line has `activeEntries=0`, `activeHandles=0`,
     `permissionRefusals>=1`, `registerFailures=0`, `readsBacking=0`;
  4. **vm summary and guest pass:** stdout contains
     `ok vm: multi-credential permissions owner/group/other transitions asserted` and
     `GUEST-PASS extended-vm`; no `BLOCKED`/`ERROR-DETAIL`/`ERROR` lines;
  5. **no repository writes/cleanup:** `git status --porcelain=v1 -uall` unchanged across the
     gate; no `__pycache__`/`*.pyc` under `tests/extended-mounted/`; no new gate/xmvm temp tree
     remains; no mounts under temp prefixes; no leftover server/VM process.
- **Why:** pins that mounted extended-operation permissions and `.deny` policy enforcement hold
  across owner/group/other credentials in the privileged VM, denied requests leave state
  unchanged, and the credentials session unmounts cleanly with honest refusal counters.

### XM11

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`)
  invoking the full gate and the static scope audit from the worktree root inside the flake dev
  shell.
- **Boundary:** `bash tests/extended-mounted/run.sh` (seven steps including `ok scope audit`,
  which invokes static `scope_audit.sh` and `--runtime` over the current host log, guest log,
  and five reports) and the separate `bash tests/extended-mounted/scope_audit.sh` static
  invocation; the audit's stdout/stderr/exit and `ok SCOPE/...` lines; the worktree's git
  status/diff relative to base `3d59fabf5316d789837286c8fbbd9b61e8086fec`; VM flake/lock files;
  `README.md`; temp/mount/process state.
- **Given:** built worktree containing the combined extended-operation and
  documentation/audit surfaces changed since base (the `tests/extended-mounted/` suite; the
  extended core files `Fuse/Mem.lean`, `Fuse/Provider.lean`, `tests/FuseMemCheck.lean`,
     `tests/FuseDynamicCheck.lean`, `tests/mem.contract.md`, and
     `tests/dynamic.contract.md`; the package adapter and device surfaces
     (`packages/leanin-fuse/LeanInFuse/Adapter.lean`, `packages/leanin-fuse/README.md`,
     the package-adapter test surface `packages/leanin-fuse/tests/*`,
     `packages/leanin-fuse-device/LeanInFuseDevice.lean`,
     `packages/leanin-fuse-device/LeanInFuseDevice/*`,
     `packages/leanin-fuse-device/README.md`, and the package-device test surface
     `packages/leanin-fuse-device/tests/*`); the root, package, example, mounted, writable,
     extended, dynamic, device, passthrough, dynamic-example, and integration test surfaces;
     and the shared audit, contract, and integration scripts); cached VM image and `/dev/kvm`;
  external serialization of heavy builds supplied by the caller outside the committed scripts;
  base commit reachable.
- **When:** from the worktree root run `timeout 420 bash tests/extended-mounted/run.sh` and
  separately `bash tests/extended-mounted/scope_audit.sh` in static mode, capturing
  stdout/stderr/exit statuses; capture git status/diff, temp/mount, and process state after.
- **Then:**
  1. **full gate completion and steps:** gate exit status `0`; stdout's final line is exactly
     `ok tests/extended-mounted/run.sh`; stdout contains exactly one each of
     `ok build writable-projection example`, `ok build leanin-fuse-device package`,
     `ok build extended-mounted package`, `ok host projection evidence`,
     `ok host passthrough evidence`, `ok privileged VM passthrough`, and `ok scope audit`;
     no line beginning `FAIL ` appears in stdout or stderr; no skip marker; no raw
     `BLOCKED ` or `ERROR ` line in captured output;
  2. **static + runtime audit outcomes inside the gate:** stdout contains at least two
     `^ok SCOPE \([0-9]+ checks\)$` summary lines (static then runtime; counts not pinned to
     brittle exact totals), no `^FAIL SCOPE/` line, and the required named `ok SCOPE/...`
     static and runtime check lines: ownership confinement and non-owned unchanged, package
     pins, VM flake byte identity and nixpkgs pin, forbidden-token positive/negative controls
     and `ok SCOPE/no-server-*` lines per forbidden server token, composition controls and
     `ok SCOPE/composition-*` lines per required composition call, no userspace fallback and
     controls, metrics/runner/guest/vm/cleanup/report/audit wiring, external-lock/
     host-lock-path/silent-exit controls and absence lines, README anchors, process-vocabulary
     positive/negative controls and absence line, and all `runtime-host-*`, `runtime-guest-*`,
     `runtime-reports-*`, `readonly-git-status-unchanged`, and `no-bytecode-under-owned-tree`
     lines;
  3. **static audit alone:** the separate static invocation exits `0`, prints exactly one
     `^ok SCOPE \([0-9]+ checks\)$` summary line, required static `ok SCOPE/...` lines and no
     `^FAIL SCOPE/`, and contains no `^ok SCOPE/runtime-` line (static mode does not run
     runtime artifact checks; the gate-run runtime audit did include them);
  4. **ownership and flake identity:** `git -C "$root" diff --name-only
     3d59fabf5316d789837286c8fbbd9b61e8086fec` restricted to all paths outside the combined
     permitted extended-operation and documentation/audit surfaces is empty (the audit excludes
     `tests/extended-mounted`, `Fuse/Mem.lean`, `Fuse/Provider.lean`,
     `tests/FuseMemCheck.lean`, `tests/FuseDynamicCheck.lean`, `tests/mem.contract.md`,
     `tests/dynamic.contract.md`, `README.md`, `AGENTS.md`,
     `ROADMAP.md`, `packages/leanin-fuse/LeanInFuse/Adapter.lean`,
     `packages/leanin-fuse/README.md`, `packages/leanin-fuse/tests/*`,
     `packages/leanin-fuse-device/LeanInFuseDevice.lean`,
     `packages/leanin-fuse-device/LeanInFuseDevice/*`,
     `packages/leanin-fuse-device/README.md`, `packages/leanin-fuse-device/tests/*`,
     `examples/writable-projection/README.md`, `examples/cached-projection/README.md`,
     `tests/device/*`, `tests/integration/*`, `tests/integration.contract.md`,
     `tests/passthrough/*`, `tests/dynamic-example/*`, `tests/mounted/*`,
     `tests/writable-mounted/*`, `tests/dynamic/*`,
     `tests/example/CachedProjectionCheck.lean`); no untracked path
     outside those same surfaces; `cmp -s
     tests/extended-mounted/vm/flake.nix tests/writable-mounted/vm/flake.nix` and `cmp -s
     tests/extended-mounted/vm/flake.lock tests/writable-mounted/vm/flake.lock` both exit `0`;
     `tests/extended-mounted/README.md` exists and is non-empty;
  5. **no process vocabulary in owned repository prose:** the audit's
     `ok SCOPE/process-vocabulary-detector-positive-control`,
     `ok SCOPE/process-vocabulary-detector-negative-control`, and
     `ok SCOPE/no-process-vocabulary-in-owned-files` lines are present (and no `FAIL SCOPE/`);
  6. **no repository writes/cleanup:** `git status --porcelain=v1 -uall` before/after the gate
     unchanged; no `__pycache__` or `*.pyc` under `tests/extended-mounted/`; no new
     `/tmp/leanin-fuse-extended-mounted-gate.*` or `/tmp/xmvm.*` tree remains; no entries under
     those prefixes in `/proc/self/mountinfo`; no leftover server/VM process.
- **Reachability:** `new surface`.
- **Base observation:** shared absence evidence (no `tests/extended-mounted/scope_audit.sh`,
  `README.md`, `run.sh`, contract, or built server at base; `bash
  tests/extended-mounted/scope_audit.sh` and `run.sh` exit `127`); shared detector-validity
  control (`test -e`/`bash -n` green on `tests/writable-mounted/scope_audit.sh`,
  `tests/mounted/scope_audit.sh`, `tests/passthrough/PassthroughScopeCheck.sh`,
  `tests/writable-mounted/run.sh`, `tests/writable-mounted/vm/flake.nix`/`flake.lock`);
  equivalent-exposure check (existing suite audits cover their own surfaces, not X5 owned-path
  confinement/VM flake byte-identity/detectors/README/five-report runtime audit; no
  `tests/extended-mounted/` path at base).
- **Expected failure:** N/A (`new surface`).
- **Mock shape:** none; real repository worktree, base commit, scope audit static/runtime over
  real gate artifacts, real VM flake/lock comparisons, real git status and temp/mount/process
  state; temporary trees outside repository; no network/clock/sleep/double.
-- **Why:** pins the final gate and audit boundary: changes stay confined to the combined
  extended-operation and documentation/audit surfaces, non-owned surfaces and VM flake/lock
  bytes are preserved, the
  server thread/executor/composition/fallback detectors and runtime artifact invariants hold,
  the README documents the final behavior, and no repository write, mount, temp tree, or
  process remains.
