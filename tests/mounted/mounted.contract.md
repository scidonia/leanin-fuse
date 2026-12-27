# Mounted cached-projection composition behavior contract

Behavior of the mounted cached-projection server and host-blocker probe under
`tests/mounted/`, expressed through the public `tests/mounted/host_blocker.sh` boundary, the
built `leanin-fuse-mounted-projection` server executable over `/dev/fuse` and `fusermount3`, the
deterministic fixture tree in `MountedProjection.Fixture`, the control lookup channel,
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

### P7S2A

- **Actor:** an unprivileged host user (uid 1000, no initial-namespace `CAP_SYS_ADMIN`, with
  accessible `/dev/kvm`, `nix`, and `qemu-system-x86_64`) invoking the committed top-level gate
  from the worktree root inside the flake dev shell.
- **Boundary:** `bash tests/mounted/run.sh` — its stdout/stderr and exit status, including the
  printed host-evidence block, guest evidence lines, raw server report lines
  (`READY`/`STATS`/`DONE`), `/proc/self/mountinfo`, and leftover process checks. The nested VM
  flake build/boot, `fusermount3` mount, `/dev/fuse`, and guest kernel are real OS/Nix
  interfaces; fixture bytes and metadata remain deterministic.
- **Given:** the committed `tests/mounted/` runner, `client_driver.py`, and nested VM flake
  files; a worktree root with `flake.nix`/`flake.lock`; host `/dev/kvm` accessible; `nix` and
  `python3` available; the target host unprivileged in the initial namespace; temporary
  gate/VM trees created under `${TMPDIR:-/tmp}` outside the repository; nested VM flake pinned
  in `tests/mounted/vm/flake.lock` to nixpkgs rev `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4`.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root inside the flake dev shell, capturing stdout and stderr under a bounded watchdog.
- **Then:**
  1. **gate exit:** exit status is `0`; stdout ends with `ok tests/mounted/run.sh`; stdout
     contains `ok host evidence` and `ok privileged VM passthrough`; no line beginning `FAIL `
     and no `FAIL tests/mounted/run.sh` appears in stdout or stderr; no `FAIL vm:`/`ERROR guest`
     line appears;
  2. **host evidence (target unprivileged host):** stdout contains exactly one parsed
     `host-blocker:` summary with `mountTool=fusermount3`, dotted-numeric `mountToolVersion`,
     `protocol=7.<minor>`, numeric `flags` and `flags2` with `(flags2 & 32) != 0`,
     `maxStackDepth=1`, `passthrough=negotiated`, and a mountpoint matching
     `${TMPDIR:-/tmp}/leanin-fuse-mounted-blocker.*/mnt` outside the repository; one
     `ok host-blocker: BLOCKED phase=backing-open errno=1 detail=registering backing file for
     logical id 1 failed: errno 1 mountTool=fusermount3 protocol=<summary.protocol>
     mountpoint=<summary.mountpoint>`; one `ok host-blocker: DONE status=error cleanUnmount=ok
     ...` whose `mountTool`/`mountToolVersion`/`protocol`/`mountpoint` equal the summary; and
     one `ok host-blocker: STATS opensBacking=0 registerFailures=1 kernelOpens=0`. If the host
     is privileged (root with `CAP_SYS_ADMIN`), stdout instead contains the privileged-host
     evidence block (`ok mounted-host: READY ...`, `STATS ... readsBacking=0 ...
     activeEntries=0 activeHandles=0`, `DONE status=ok cleanUnmount=ok ...`,
     `clean-unmount mountpoint=... gone=1`) with the same READY/DONE field bindings as below;
     the target environment exercises the unprivileged blocker branch;
  3. **guest kernel/device proof:** stdout guest evidence contains one
     `GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=m|y`, `GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y`,
     `GUEST-DEVICE /dev/fuse char=1`, `GUEST-MODULE fuse loaded=1`, and `GUEST-PASS mounted-vm`;
  4. **raw report READY/STATS/DONE:** stdout report evidence contains exactly one raw `READY`,
     one raw `STATS`, and one raw `DONE` line from the guest server report, parsed by key=value:
     READY has `mountTool=fusermount3`, dotted `mountToolVersion`, `protocol=7.<minor>`, numeric
     `flags`, numeric `flags2` with bit `32` set, `maxStackDepth=1`, `passthrough=negotiated`,
     `pump=leanin-iosource`, numeric `pid`, and a `/tmp/...` `mountpoint`; STATS has numeric
     fields binding `readsBacking=0`, `opensBacking>=1`, `opensVirtual>=1`, `readsVirtual>=1`,
     `kernelOpens>=1`, `kernelCloses == kernelOpens`, `activeEntries=0`, `activeHandles=0`,
     `registerFailures=0`, `releaseFailures=0`, `closeFailures=0`, `scopes>=1`,
     `scopesNegotiated>=1`, `fetches>=1`, `metadataLoads>=1`, `metadataPersists>=1`; DONE has
     `status=ok`, `cleanUnmount=ok`, `pid` equal to READY's, and `mountTool`, `mountToolVersion`,
     `protocol`, and `mountpoint` equal to READY's;
  5. **guest mounted content evidence:** stdout guest evidence carries exactly one of each
     client driver `ok mounted-vm:` line binding exact fixture observations: listing with root
     entries `10`, docs entries `2`, alias entries `2`; `backing path=backing.bin bytes=262144
     exact=1`; `virtual path=virtual.txt bytes=32 exact=1`; `shadow path=shadowed.txt bytes=25
     exact=1`; `readme path=docs/readme.txt bytes=31 exact=1`; `remap path=alias/readme.txt
     bytes=31 exact=1`; `metadata path=docs/.metadata.json version=1
     generated-for=uid=0,gid=0 exact=1`; `metadata-remap path=alias/.metadata.json version=1
     exact=1`; guest `ok mounted-vm: READY` fields agree with the raw READY line on
     `mountTool`, `mountToolVersion`, `protocol`, `flags`, `flags2`, `maxStackDepth`,
     `passthrough`, `pump`, and `mountpoint`; guest `ok mounted-vm: DONE` agrees with raw DONE
     on `status=ok`, `cleanUnmount=ok`, `mountTool`, `mountToolVersion`, `protocol`, and
     `mountpoint`; `ok mounted-vm: clean-unmount mountpoint=<READY.mountpoint> gone=1`; and
     `ok mounted-vm: suite complete`;
  6. **clean host state:** after the gate returns, no `/proc/self/mountinfo` entry contains
     `/leanin-fuse-mounted-gate.`, no host process command line references that prefix or a
     still-running nested VM runner, and no `FAIL vm:`/`ERROR guest` line appears.
- **Why:** the deliverable is a reproducible privileged NixOS QEMU VM pass over the reference
  composition while preserving honest unprivileged-host blocker evidence; the top-level gate
  must prove both without skipping or falling back.

### P7S2B

- **Actor:** a worktree user invoking the top-level gate in an environment where neither `lake`
  nor `nix` is on `PATH`.
- **Boundary:** `bash tests/mounted/run.sh` with an isolated `PATH`; stderr/stdout and exit
  status.
- **Given:** an isolated temporary `PATH` directory containing only a `dirname` link (enough for
  the script to derive its root) and no `lake` or `nix` command; no other change to the script.
- **When:** the contract script runs the current shell's bash on `tests/mounted/run.sh` from the
  worktree root with `env -i PATH=<isolated-dir>` under a bounded watchdog.
- **Then:**
  1. the invocation exits nonzero;
  2. stderr contains exactly the line
     `FAIL tests/mounted/run.sh: lake is unavailable and nix is unavailable`;
  3. stdout contains no `ok tests/mounted/run.sh`, no `READY `, no `DONE `, no `GUEST-PASS`,
     and no `ok host evidence`/`ok privileged VM passthrough` claim;
  4. no temporary gate directory/mount or VM process is left behind.
- **Why:** missing tools or an unavailable VM path must fail honestly, never skip or claim
  success; this pins the no-silent-skip boundary at the top-level gate.

### P7S3A

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver acts as users
  A `(1000,100)`, B `(2000,200)`, and C `(3001,3001)` through `setfsuid`/`setfsgid` and verifies
  the effective fsuid/fsgid through `/proc/self/status`.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr and exit status, including host evidence,
  guest kernel/device/module markers, raw report `READY`/`STATS`/`DONE`, guest `ok mounted-vm:`
  lines, `GUEST-PASS`, and clean host state. The VM, kernel FUSE device, `fusermount3`, and
  control lookup channel are real; fixture bytes and metadata are deterministic.
- **Given:** a worktree root with root flake/lock; accessible `/dev/kvm`; `nix`,
  `qemu-system-x86_64`, `python3`; an unprivileged host user; temporary trees under
  `${TMPDIR:-/tmp}` outside the repository; deterministic fixture content and per-user metadata
  content.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root.
- **Then:**
  1. the gate exits `0`; `ok tests/mounted/run.sh`, `ok host evidence`,
     `ok privileged VM passthrough`, `GUEST-PASS mounted-vm`, and raw `READY`/`STATS`/`DONE`
     lines appear; no `FAIL ` line appears in stdout or stderr;
  2. exactly three credential lines parse and bind `user`, declared `uid`/`gid`, and observed
     `fsuid`/`fsgid` equal:
     `ok mounted-vm: credentials user={a,b,c} uid={1000,2000,3001} gid={100,200,3001}
     fsuid={same uid} fsgid={same gid}`;
  3. nine `user-perm` lines bind the permission transition on `perm.txt` exactly:
     stage `base`: A `result=allowed bytes=38 exact=1`, B `result=denied errno=13`, C
     `result=denied errno=13`; stage `owner-b`, after `shadow-perm perm.txt 256 2000 200`:
     A `result=denied errno=13`, B `result=allowed bytes=38 exact=1`, C `result=denied errno=13`;
     stage `restored`, after `shadow-perm perm.txt a`: A `result=allowed bytes=38 exact=1`, B
     `result=denied errno=13`, C `result=denied errno=13`; each line carries the matching user
     `uid`/`gid` and no duplicate stage/user pair;
  4. parsed `ok mounted-vm: control seq=<n> status=ok detail=<detail>` lines carry positive,
     strictly increasing seq values and at least the required detail counts: `shadow-perm` 2,
     `policy-deny` 2, `policy-mode` 2, `counters` 6; exact seq numbers are not pinned;
  5. policy deny/allow on `docs/readme.txt`: A and B lines
     `policy path=docs/readme.txt stage=deny user={a,b} result=denied errno=1`; the summary line
     `policy-deny path=docs/readme.txt fetch-delta=0 metadata-load-delta=0
     metadata-persist-delta=0 opensVirtual-delta=0 deniedOpens-delta=2`; after `policy-mode`, A
     and B lines `policy path=docs/readme.txt stage=mode user={a,b} result=allowed bytes=31
     exact=1`;
  6. policy deny/allow on `small.bin`: A line
     `policy-backing path=small.bin stage=deny user=a result=denied errno=1`; summary
     `policy-backing-deny path=small.bin fetch-delta=0 opensBacking-delta=0 kernelOpens-delta=0
     metadata-load-delta=0 deniedOpens-delta=1`; after `policy-mode`, A line
     `policy-backing path=small.bin stage=mode user=a result=allowed bytes=64 exact=1`; summary
     `policy-backing-allow path=small.bin fetch-delta=1 opensBacking-delta=1 kernelOpens-delta=1
     metadata-load-delta=0`; and cache line `user-cache user=a uid=1000 gid=100 path=small.bin
     bytes=64 exact=1`;
  7. the final-relations line parses numeric fields binding `fetches=2`, `opensBacking=2`,
     `kernelOpens=2`, `kernelCloses=2`, `readsBacking=0`, `scopes>=2`, `scopesNegotiated>=2`,
     `metadataPersists>=4`, `deniedOpens>=9`, and `kernelCloses == kernelOpens`.
- **Why:** changing per-open authorization must affect the next open per credential without
  restart, and denied opens must not fetch, load metadata, persist metadata, or dispatch opens
  (no side effects or cross-user data exposure).

### P7S3B

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver acts as users
  A `(1000,100)` and B `(2000,200)` reading `docs/.metadata.json` and `alias/.metadata.json`.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr and exit status; parsed guest evidence
  lines and report/control lines; the real mounted filesystem and direct-I/O virtual opens.
- **Given:** a worktree root with root flake/lock; accessible `/dev/kvm`; `nix`,
  `qemu-system-x86_64`, `python3`; an unprivileged host user; deterministic per-scope metadata
  rendering and persistent per-user cache root; temporary trees under `${TMPDIR:-/tmp}` outside
  the repository.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root.
- **Then:**
  1. the gate exits `0`; raw `READY`/`STATS`/`DONE` and `GUEST-PASS mounted-vm` are present; no
     `FAIL ` line appears in stdout or stderr;
  2. per-user initial metadata: `user-metadata` lines bind A
     `uid=1000 gid=100 path=docs/.metadata.json version=1 generated-for=uid=1000,gid=100
     bytes=108 exact=1` and B `uid=2000 gid=200 path=docs/.metadata.json version=1
     generated-for=uid=2000,gid=200 bytes=108 exact=1`; `user-metadata-remap` lines bind A/B
     `path=alias/.metadata.json version=1 bytes=108 exact=1`; A and B content differ in
     `generated-for` as bound; no A/B line reports the other user's uid/gid;
  3. held-handle isolation before update: `metadata-isolation-fd user=a uid=1000 gid=100
     after-user=b pinned=1 bytes=108 exact=1`, binding A's still-open fd read after B's read to
     A's v1 bytes;
  4. the control `metadata` acknowledgment is present; after `metadata 1000 100 docs 10`:
     `user-metadata user=a uid=1000 gid=100 path=docs/.metadata.json version=10
     generated-for=uid=1000,gid=100 bytes=110 exact=1`, `user-metadata-remap user=a uid=1000
     gid=100 path=alias/.metadata.json version=10 bytes=110 exact=1`, while B's
     `user-metadata` and `user-metadata-remap` lines still bind `version=1 bytes=108` with B's
     uid/gid;
  5. the pinned snapshot relation line binds all operands:
     `metadata-snapshot user=a old-version=1 old-bytes=108 after-control=1 after-new-open=1
     after-user-b=1 new-version=10 new-bytes=110 b-version=1 b-bytes=108 pinned=1`;
  6. per-user persistent metadata cache lines bind A/B cache paths via
     `user-cache user=a uid=1000 gid=100 path=docs/.metadata.json version=1 bytes=108 exact=1`,
     B version 1 bytes 108, A version 10 bytes 110 after the update, and B unchanged version 1
     bytes 108;
  7. no assertion inspects old-fd `fstat` size attributes; data reads are the pinned-snapshot
     relation.
- **Why:** per-user metadata must never leak across user scopes, and an already-open virtual
  handle must keep its content snapshot after control updates, new opens, and other-user reads.

### P7S3C

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver acts as users
  A, B, and C reading `shadowed.txt` and `alias/readme.txt`, and the cache root is inspected.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr and exit status; parsed guest
  `user-shadow`, `user-remap`, `userspace-content`, `userspace-counters`, `cache-isolation`, and
  `cache-content` lines, plus raw `STATS` and `final-relations`.
- **Given:** a worktree root with root flake/lock; accessible `/dev/kvm`; `nix`,
  `qemu-system-x86_64`, `python3`; an unprivileged host user; deterministic fixture shadow/remap
  content and per-scope cache layout; temporary trees under `${TMPDIR:-/tmp}` outside the
  repository.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root.
- **Then:**
  1. the gate exits `0`; raw `READY`/`STATS`/`DONE` and `GUEST-PASS mounted-vm` are present; no
     `FAIL ` line appears in stdout or stderr;
  2. `user-shadow` lines for A/B/C bind `path=shadowed.txt bytes=25 exact=1` and matching
     `uid`/`gid`; `user-remap` lines for A/B/C bind `path=alias/readme.txt bytes=31 exact=1` and
     matching `uid`/`gid`;
  3. `userspace-content shadow-identical=1 remap-identical=1 users=3` is present;
  4. `userspace-counters opensVirtual-delta=6 readsVirtual-delta=<n>` with numeric `n>=6`,
     `opensBacking-delta=0`, `readsBacking-delta=0`, `kernelOpens-delta=0`, `fetches-delta=0`,
     `metadata-load-delta=0` (shadowed/remapped reads stay userspace and do no backing/fetch/
     metadata work);
  5. `cache-isolation files=<n>` with numeric `n>=4`, `shadow-files=0`, `alias-files=0`,
     `c-scope-absent=1`, `exact=1`; `cache-content root-metadata-v1=1 a-metadata-v10=1
     b-metadata-v1=1 a-small-exact=1 root-backing-exact=1`;
  6. raw `STATS` and `final-relations` bind `readsBacking=0`, `kernelCloses == kernelOpens`,
     `scopes>=2`, `scopesNegotiated>=2`, and raw `STATS` binds `activeEntries=0`,
     `activeHandles=0`, `registerFailures=0`, `releaseFailures=0`, `closeFailures=0`.
- **Why:** shadowed and remapped virtual entries must be served by the userspace projection (not
  backing passthrough/fetch), and per-user cache trees must not gain files for shadowed/remapped
  paths or a scope that never fetched.

### P7S4A

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver acts as users
  D `(4001,4001)`, E `(5001,5001)`, F `(6001,6001)`, plus A/B for serialized isolation.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr/exit status; printed raw
  `READY`/`STATS`/`DONE`, `GUEST-PASS`, and guest `ok mounted-vm: s4-*` evidence lines; real
  VM/kernel/mount and per-user cache root.
- **Given:** worktree contents; worktree root with root flake/lock; accessible `/dev/kvm`;
  `nix`, `qemu-system-x86_64`, `python3`; unprivileged host; temporary trees outside repo;
  deterministic per-scope fixture bytes and cache layout.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root under a bounded watchdog.
- **Then:**
  1. gate exits 0; `ok tests/mounted/run.sh`, `ok host evidence`, `ok privileged VM passthrough`,
     `GUEST-PASS mounted-vm`, and exactly one raw `READY`/`STATS`/`DONE` appear; no `FAIL ` line
     in stdout/stderr;
  2. `s4-cache-miss` line binds D `uid=4001 gid=4001 path=backing.bin bytes=262144
     fetches-delta=1 cacheHits-delta=0 opensBacking-delta=1 kernelOpens-delta=1 exact=1
     cache-exact=1`;
  3. `s4-cache-hit` line binds D `bytes=262144 fetches-delta=0 cacheHits-delta=<n>` with numeric
     `n>=1`, `opensBacking-delta=1 cache-file-unchanged=1 exact=1`;
  4. `s4-scope-isolation` cold E line binds `user=e uid=5001 gid=5001 path=backing.bin
     bytes=262144 fetches-delta=1 cacheHits-delta=0 opensBacking-delta=1 kernelOpens-delta=1
     distinct-from=d exact=1 cache-exact=1`;
  5. `s4-scope-isolation-serialized` line binds `users=a,b path=backing.bin
     a-cache=users/1000/100/backing.bin b-cache=users/2000/200/backing.bin exact=1
     distinct-content=1 cache-exact=1 fetches-delta=2 opensBacking-delta=2 kernelOpens-delta=2
     kernelCloses-delta=2 releases-delta=2 reuses-delta=0 kernel-balanced=1 activeEntries=0
     activeHandles=0`;
  6. `s4-cache-tree` line binds numeric `files=10 scopes=6`, `shadow-files=0 alias-files=0
     fail-fetch-files=0 broken-metadata-files=0 c-scope-absent=1 distinct-scope-content=1
     exact=1`;
  7. clean host state after gate: no mountinfo entry references `/leanin-fuse-mounted-gate.`,
     no leftover gate/VM process, no `FAIL vm:`/`ERROR guest` line.
- **Why:** cache misses must fetch once through the reference composition into the correct
  per-scope cache file, hits must not refetch or rewrite, different scopes must have distinct
  contents/cache paths, and shadowed/failed paths must never create cache files.

### P7S4B

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver runs 8-thread
  same-scope opens, two-fd same-scope reuse, both-direction held-handle different-scope opens,
  and concurrent virtual/metadata opens across users.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr/exit status; concurrency evidence
  lines, raw `STATS`, `s4-final-relations`, `DONE`, and clean host state.
- **Given:** worktree; same host/VM prerequisites; deterministic per-scope bytes; users
  A/B/C/F as above.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root under a bounded watchdog.
- **Then:**
  1. gate exits 0; `READY`/`STATS`/`DONE`, `GUEST-PASS mounted-vm`; no `FAIL ` line;
  2. same-scope N=8 `s4-concurrency-same` line binds `user=f uid=6001 gid=6001 path=backing.bin
     threads=8 creds-per-thread=verified restored=1 exact=1 fetches-delta=1 cacheHits-delta=7
     opensBacking-delta=8 readsBacking-delta=0 kernelOpens-delta=1 reuses-delta=7
     kernelCloses-equals-opens=1 activeEntries=0 activeHandles=0 cache-exact=1`;
  3. `s4-same-scope-reuse` line binds `user=a uid=1000 gid=100 path=backing.bin opens=2
     bytes=262144 exact=2 opensBacking-delta=2 kernelOpens-delta=1 kernelCloses-delta=1
     reuses-delta=1 releases-delta=2 cacheHits-delta=2 kernel-balanced=1 activeEntries=0
     activeHandles=0 exact=1`;
  4. `s4-kernel-different-backing-eio` line binds `directions=2 errno=5 a-holds-b=errno5
     b-holds-a=errno5 held-fd-exact=2 retry-exact=2 cross-scope-bytes=0 opensBacking-delta=6
     kernelOpens-delta=6 kernelCloses-delta=6 releases-delta=6 cacheHits-delta=6
     reuses-delta=0 fetches-delta=0 deniedOpens-delta=0 registerFailures-delta=0
     releaseFailures-delta=0 fetchFailures-delta=0 kernel-balanced=1 activeEntries=0
     activeHandles=0 exact=1` (kernel one-active-backing-per-inode rule; no userspace fallback);
  5. `s4-concurrency-virtual` line binds `users=a,b,c path=virtual.txt threads=3 exact=1
     opensVirtual-delta=3 readsVirtual-delta=<n>` with `n>=3`, and zero
     `opensBacking/fetches/fetchFailures/kernelOpens/deniedOpens` deltas,
     `activeEntries=0 activeHandles=0 exact-bytes=3`;
  6. `s4-concurrency-metadata` line binds `users=a,b path=docs/.metadata.json threads=2 exact=1
     opensVirtual-delta=2 readsVirtual-delta=<n>` with `n>=2`, zero
     `opensBacking/fetches/fetchFailures/metadataPersists/deniedOpens/readsBacking` deltas,
     `activeEntries=0 activeHandles=0 exact-bytes=2`;
  7. `s4-final-relations` line parses numeric fields binding `fetches>=10`, `fetchFailures=3`,
     `opensBacking>=23`, `releases == opensBacking + opensVirtual`, `kernelCloses == kernelOpens`,
     `readsBacking=0`, `scopes=6`, `scopesNegotiated=6`, `metadataPersists=4`,
     `deniedOpens>=12`, `cacheHits>=16`, `registerFailures=0`, `releaseFailures=0`,
     `closeFailures=0`, `activeEntries=0`, `activeHandles=0`; raw `STATS` binds the same
     relational/zero invariants and raw `DONE` has `status=ok cleanUnmount=ok`;
  8. clean host state (no gate mountinfo entry, no leftover gate/VM process).
- **Why:** same-scope concurrency must coalesce fetch and reuse a backing id; simultaneous
  different-scope backing handles are kernel-limited to `EIO` with no cross-scope bytes and clean
  balance; virtual/metadata opens must remain fully concurrent and isolated; counter balance
  proves no lost reply/release or fallback.

### P7S4C

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver acts as users
  A/B/C/root on `fail-fetch.bin`, `broken-metadata/.metadata.json`, read-only write-intent
  opens, and `/definitely-missing`.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr/exit status and error evidence lines
  (`s4-fail-fetch`, `s4-broken-metadata`, `s4-readonly`, `s4-missing`), plus clean host state.
- **Given:** worktree; same host/VM prerequisites; deterministic error fixtures and temporary
  cache root.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root under a bounded watchdog.
- **Then:**
  1. gate exits 0; `READY`/`STATS`/`DONE` and `GUEST-PASS mounted-vm`; no `FAIL ` line;
  2. `s4-fail-fetch` line binds `users=a,b attempts=3 errno=5 fetches-delta=3
     fetchFailures-delta=3 opensBacking-delta=0 kernelOpens-delta=0 metadata-load-delta=0
     deniedOpens-delta=3 activeEntries=0 activeHandles=0 cache-files=0 no-fallback-bytes=1
     exact=1`;
  3. `s4-broken-metadata` line binds `users=c,b attempts=2 errno=5
     metadata-load-delta=<n>` with numeric `n>=2`, `metadata-persist-delta=0 fetches-delta=0
     opensVirtual-delta=0 deniedOpens-delta=0 cache-files=0 leak=0 exact=1`;
  4. `s4-readonly` line binds `attempts=18 errno=30
     paths=virtual.txt,shadowed.txt,backing.bin
     flags=WRONLY,RDWR,TRUNC,APPEND,WRONLY_TRUNC,WRONLY_APPEND unchanged=1
     opensBacking-delta=0 fetches-delta=0 kernelOpens-delta=0 readsBacking-delta=0` and numeric
     `deniedOpens-delta`/`daemon-write-intent-delta` equal to each other (the daemon-reached
     `O_APPEND` path is not required from kernel-`ro`-rejected flags), `exact=1`;
  5. `s4-missing` line binds `path=/definitely-missing errno=2 metadata-load-delta=0
     fetch-delta=0 deniedOpens-delta=0 existing=docs/readme.txt existing-exact=1 exact=1`;
  6. clean host state (no gate mountinfo entry, no leftover gate/VM process).
- **Why:** fetch/metadata failures must surface typed errors without creating cache files or
  fallback bytes; write-intent opens must fail `EROFS` with content unchanged and no daemon
  open/fetch/passthrough side effects; missing paths return `ENOENT` with no work and leave
  existing paths readable.

### P7S5A

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver runs the
  measurement phase with `time.perf_counter_ns`.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr/exit status; parsed guest
  `ok mounted-vm: measurement phase=started/finished` lines and `ok mounted-vm: METRIC ...`
  evidence lines; raw report `READY`/`STATS`/`DONE`; mountinfo/process state.
- **Given:** worktree; worktree root with root flake/lock; accessible `/dev/kvm`; `nix`,
  `qemu-system-x86_64`, `python3`; unprivileged host; deterministic fixture sizes
  (`backing.bin` 262144 bytes, `virtual.txt` 32 bytes, A metadata v10 110 bytes); temporary trees
  under `${TMPDIR:-/tmp}` outside the repository.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root under a bounded watchdog.
- **Then:**
  1. gate exits 0; `ok tests/mounted/run.sh`, `ok host evidence`, `ok privileged VM passthrough`,
     `GUEST-PASS mounted-vm`, exactly one raw `READY`/`STATS`/`DONE`; no `FAIL ` line;
  2. exactly one `measurement phase=started control-seq=<n> method=perf_counter_ns` and one
     `measurement phase=finished control-seq=<m>` appear with positive numeric `n == m`; the
     started line precedes every METRIC line, every METRIC line precedes the finished line, and
     no `ok mounted-vm: control ` line (control lookup) appears between the started and finished
     lines (phase isolation: no control polling during measurement);
  3. four `METRIC kind=latency phase=measurement` lines appear exactly once each with numeric
     `samples=100`, nonnegative `p50_us`/`p95_us`/`mean_us`/`max_us` (3-decimal format),
     `p95_us >= p50_us >= 0`, numeric `max_us >= p50_us`, and `control-delta=0`:
     - `target=virtual-operation method=stat path=virtual.txt`;
     - `target=virtual-userspace method=open-read-close path=virtual.txt bytes=32 exact=1`;
     - `target=metadata method=open-read-close path=docs/.metadata.json bytes=110 exact=1`;
     - `target=backing-passthrough method=open-close path=backing.bin`;
  4. two `METRIC kind=throughput phase=measurement` lines appear exactly once each with
     `control-delta=0 exact=1`, positive numeric `elapsed_ns > 0`, positive `bytes` and
     `iterations`, and `bytes == iterations * fixture_size`:
     - `target=backing-passthrough path=backing.bin iterations=64` and `bytes=16777216`
       (=64×262144), `method=os.read`;
     - `target=virtual-userspace path=virtual.txt iterations=2000` and `bytes=64000`
       (=2000×32), `method=os.read`;
     each printed `mib_per_sec` (3 decimals) equals
     `(bytes / (1024*1024)) / (elapsed_ns / 1e9)` within absolute tolerance `0.002` (the printing
     rounding budget), and is finite/nonnegative; no absolute throughput threshold is asserted;
  5. two `METRIC kind=control-throughput phase=measurement` lines appear exactly once each with
     `ops=200`, positive numeric `elapsed_ns > 0`, `method=open-close`, `control-delta=0`, and
     printed `ops_per_sec` equal to `ops / (elapsed_ns / 1e9)` within absolute tolerance `0.002`:
     `target=virtual path=virtual.txt` and `target=backing path=backing.bin`;
  6. all METRIC lines carry `phase=measurement` and no latency/throughput assertion uses an
     absolute performance threshold (only structure, nonnegativity, quantile ordering, fixture
     size relations, and arithmetic consistency);
  7. clean host state (no gate mountinfo entry, no leftover gate/VM process) and no
     `FAIL vm:`/`ERROR guest` line.
- **Why:** the report must provide measured control-plane latency and throughput with clear
  construction and no control-channel pollution; arithmetic consistency binds rates to bytes,
  iterations, operations, and elapsed time without flaky performance budgets.

### P7S5B

- **Actor:** an unprivileged host user invoking the top-level gate from the worktree root inside
  the flake dev shell; inside the privileged NixOS VM the guest-root client driver runs the
  measurement phase and reports its summary.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr/exit status; parsed
  `ok mounted-vm: measurement-summary ...` line, raw report `READY`/`STATS`/`DONE`, and clean
  host state.
- **Given:** worktree; same host/VM prerequisites; deterministic fixture sizes and scope
  layout.
- **When:** the contract script runs `timeout 900 bash tests/mounted/run.sh` from the worktree
  root under a bounded watchdog.
- **Then:**
  1. gate exits 0; raw `READY`/`STATS`/`DONE` and `GUEST-PASS mounted-vm`; no `FAIL ` line;
  2. exactly one `measurement-summary phase=measurement` line parses with:
     `control-seq-start=<n>` and `control-seq-end=<m>` positive numeric and equal, matching the
     `measurement phase=started/finished` control-seq values; `control-delta=0`;
     `fetches-delta=0`, `fetchFailures-delta=0`, `metadataPersists-delta=0`,
     `registerFailures-delta=0`, `releaseFailures-delta=0`, `closeFailures-delta=0`,
     `deniedOpens-delta=0`, `readsBacking-delta=0`;
     `opensBacking-delta=301` (100 backing latency opens + 1 throughput open + 200 control opens),
     `opensVirtual-delta=401` (100 virtual latency + 100 metadata latency + 1 virtual throughput
     + 200 control opens), `releases-delta == opensBacking-delta + opensVirtual-delta == 702`,
     `cacheHits-delta == opensBacking-delta == 301`, `readsVirtual-delta <n>` with numeric
     `n>=2000`, `kernelOpens-delta=<k>` and `kernelCloses-delta=<c>` numeric with `k==c==301`,
     `kernel-balanced=1`, `activeEntries=0`, `activeHandles=0`, `fd-leak=0`;
     `mountTool=fusermount3`, dotted `mountToolVersion`, `protocol=7.<minor>`, numeric `flags`,
     numeric `flags2` with bit 32 set, `maxStackDepth=1`, `passthrough=negotiated`,
     `pump=leanin-iosource`, `readsBacking=0`, `backing-bytes=262144`, `virtual-bytes=32`,
     `exact=1`; the reported `mountTool`/`mountToolVersion`/`protocol`/`flags`/`flags2`/
     `maxStackDepth`/`passthrough`/`pump` equal the raw `READY` line's values (operands bound to
     the same run);
  3. raw final `STATS` parses with numeric fields binding `opensBacking>=324`,
     `opensVirtual>=435`, `releases == opensBacking + opensVirtual`,
     `kernelOpens>=316`, `kernelCloses == kernelOpens`, `readsBacking=0`,
     `scopes=6`, `scopesNegotiated=6`, `fetches=10`, `fetchFailures=3`,
     `metadataPersists=4`, `deniedOpens>=12`, `cacheHits>=16`, `registerFailures=0`,
     `releaseFailures=0`, `closeFailures=0`, `activeEntries=0`, `activeHandles=0`;
  4. raw `DONE` has `status=ok` and `cleanUnmount=ok`; clean host state (no gate mountinfo entry,
     no leftover gate/VM process).
- **Why:** the measurement phase must not change fetch/failure/metadata/denial counters, must
  leave backing inode registrations balanced with no active handles/fd leaks, must report the
  negotiated mount/protocol/pump and fixture sizes, and final report counters must reconcile
  with the prior checkpoint plus measurement deltas.

### P7S6A

- **Actor:** a worktree user invoking the standalone committed static scope/absence audit from
  the worktree root inside the root dev shell.
- **Boundary:** `bash tests/mounted/scope_audit.sh` stdout/stderr and exit status, and the
  repository `git status --porcelain=v1 -uall` before/after the invocation (read-only
  invariant).
- **Given:** the worktree contents; base revision `6f29202a51a36c50854e838c79f494f60e66fe84`
  reachable in the worktree; all changed/untracked paths confined to the combined permitted
  change prefixes (core `Fuse.lean`/`Fuse/`, root `README.md`/`AGENTS.md`/`ROADMAP.md`, and the
  permitted package, example, and test surfaces under `packages/`, `examples/`, and `tests/`);
  root/shared surfaces outside those prefixes unchanged; nested VM flake
  lock and root lock both pin nixpkgs `151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4`; temporary
  files only outside the repository.
- **When:** the contract script records `git status --porcelain=v1 -uall`, runs
  `bash tests/mounted/scope_audit.sh` under a bounded watchdog, records exit/output, and records
  `git status --porcelain=v1 -uall` again.
- **Then:**
  1. the audit exits 0 and prints no `FAIL SCOPE` line; its final line is
     `ok SCOPE (44 checks)` and the count `44` equals the number of distinct `ok SCOPE/<label>`
     lines printed;
  2. each required static check label appears exactly once:
     `base-reachable`, `scope-path-confinement`, `shared-surface-unstaged-unchanged`,
     `shared-surface-staged-unchanged`, `shared-no-untracked-outside`,
     `nixpkgs-lock-rev-equal`, `vm-flake-ref-equal-lock`, `root-flake-ref-equal-original`,
     `thread-detector-positive-control`, `no-server-thread-mechanisms`,
     `client-thread-allowlisted`, `no-package-thread-mechanisms`,
     `handler-passthrough-anchors`, `openreadonly-platform-anchor`,
     `openreadonly-no-outside-platform`, `fallback-detector-positive-control`,
     `no-memhandler-or-fallback-handler`, `handler-read-branch-async-service`,
     `cached-projection-bridge-detector-positive-control`,
     `no-cached-projection-bridge-in-mounted-server-or-example`,
     `control-executor-detector-positive-control`,
     `no-control-executor-in-mounted-server-or-example`,
     `runtime-handle-submit-detector-positive-control`,
     `no-runtime-handle-submit-in-mounted-server-or-example`,
     `sched-executor-detector-positive-control`,
     `no-sched-executor-in-mounted-example`,
     `start-carriers-detector-positive-control`,
     `no-start-carriers-in-mounted-server-or-example`,
     `packages-examples-no-p7-fallback`, `eperm-not-masked-blocked-emit`,
     `external-lock-detector-positive-control`,
     `no-external-lock-token-in-runner-scripts`, `skip-detector-positive-control`,
     `runner-scripts-no-skip-commands`, `critical-mask-detector-positive-control`,
     `run-sh-no-critical-mask`, `run-sh-nonzero-failure-exits`,
     `eprintln-detector-positive-control`, `runner-scripts-no-eprintln`,
     `sleep-devfuse-detector-positive-control`, `no-server-sleep-or-dev-fuse`,
     `guest-runner-dev-fuse-allowlisted`, `server-composition-anchors`,
     `readonly-git-status-unchanged`;
     the old label `handler-read-branch-bridge-only` appears zero times;
  3. static mode prints none of the 18 runtime-evidence check labels
     (`runtime-host-log-present`, `runtime-host-outcome`, `runtime-guest-log-present`,
     `runtime-guest-kernel-config`, `runtime-guest-device-module`,
     `runtime-guest-ready-fields`, `runtime-guest-ready-flags2-passthrough-bit`,
     `runtime-guest-stats-safety`, `runtime-metrics-control-delta-zero`,
     `runtime-metrics-required-shapes`, `runtime-measurement-control-seq`,
     `runtime-guest-done-clean-unmount`, `runtime-report-present`,
     `runtime-report-ready-fields`, `runtime-report-ready-flags2-passthrough-bit`,
     `runtime-report-stats-safety`, `runtime-report-stats-release-balance`,
     `runtime-report-done-clean-unmount`) (runtime checks are gated on `--runtime`);
  4. `git status --porcelain=v1 -uall` before and after is byte-identical (the audit is
     read-only and leaves no tracked/untracked/ignored temp artifacts under the repository);
  5. no `FAIL SCOPE` line and no `fatal`/`error`/git error line appears in stdout/stderr.
- **Why:** the standalone audit must pin the explicit entry-runtime/async/no-Bridge composition
  anchors and permitted-path confinement with affirmative controls, and remain read-only.

### P7S6B

- **Actor:** an unprivileged host user invoking the committed top-level gate from the worktree
  root inside the flake dev shell.
- **Boundary:** `bash tests/mounted/run.sh` stdout/stderr and exit status, including the final
  `== scope audit` step's `ok SCOPE/...` runtime labels and final summary, raw `READY`/`STATS`/
  `DONE`, `/proc/self/mountinfo`, and leftover-process state.
- **Given:** the worktree; worktree root with root flake/lock; accessible `/dev/kvm`; `nix`,
  `qemu-system-x86_64`, `python3`; unprivileged host; deterministic fixture sizes and scopes;
  temporary trees under `${TMPDIR:-/tmp}` outside the repository.
- **When:** the contract script runs `bash tests/mounted/run.sh` under a bounded watchdog.
- **Then:**
  1. gate exits 0; final stdout line is `ok tests/mounted/run.sh`; no `FAIL ` line and no
     `FAIL SCOPE` line in stdout/stderr;
  2. existing steps remain ordered and green before the audit: `== build cached-projection
     example`, `== build leanin-fuse-device package`, `== build mounted projection server`,
     `== host evidence`, `== privileged VM passthrough` with `ok host evidence` and
     `ok privileged VM passthrough`; `== scope audit` appears after the VM step and prints
     `ok scope audit` and the final `ok SCOPE (62 checks)` line (runtime mode count = 44 static
     + 18 runtime checks, with 62 equal to the number of `ok SCOPE/` labels);
  3. the runtime audit prints each required runtime label exactly once:
     `runtime-host-log-present`, `runtime-host-outcome`, `runtime-guest-log-present`,
     `runtime-guest-kernel-config`, `runtime-guest-device-module`,
     `runtime-guest-ready-fields`, `runtime-guest-ready-flags2-passthrough-bit`,
     `runtime-guest-stats-safety`, `runtime-metrics-control-delta-zero`,
     `runtime-metrics-required-shapes`, `runtime-measurement-control-seq`,
     `runtime-guest-done-clean-unmount`, `runtime-report-present`,
     `runtime-report-ready-fields`, `runtime-report-ready-flags2-passthrough-bit`,
     `runtime-report-stats-safety`, `runtime-report-stats-release-balance`,
     `runtime-report-done-clean-unmount`; and the required static subset appears once from the
     same invocation: `scope-path-confinement`, `shared-surface-unstaged-unchanged`,
     `shared-surface-staged-unchanged`, `shared-no-untracked-outside`,
     `nixpkgs-lock-rev-equal`, `no-server-thread-mechanisms`,
     `no-memhandler-or-fallback-handler`, `no-external-lock-token-in-runner-scripts`,
     `run-sh-no-critical-mask`, `server-composition-anchors`,
     `readonly-git-status-unchanged`, `handler-read-branch-async-service`,
     `no-cached-projection-bridge-in-mounted-server-or-example`,
     `no-control-executor-in-mounted-server-or-example`,
     `no-runtime-handle-submit-in-mounted-server-or-example`,
     `no-sched-executor-in-mounted-example`,
     `no-start-carriers-in-mounted-server-or-example`;
  4. raw report/guest evidence remains present in gate output: exactly one raw
     `READY`/`STATS`/`DONE`, `GUEST-PASS mounted-vm`, `GUEST-KERNEL-CONFIG
     CONFIG_FUSE_FS=m|y`, `GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y`,
     `GUEST-DEVICE /dev/fuse char=1`, `GUEST-MODULE fuse loaded=1`, and runtime labels confirm
     host blocker/privileged host evidence, guest safety, metrics control isolation, and report
     safety/release balance;
  5. clean host state: no gate mountinfo entry, no leftover gate/VM process, and comparison of
     `git status --porcelain=v1 -uall` before/after the gate is unchanged (the gate's audit is
     read-only; temp trees cleaned).
- **Why:** the root gate must run the updated audit over the actual run evidence and keep all
  existing steps/success claims without losing the async/single-runtime absence anchors.

### P7S7

- **Actor:** a deterministic host caller running `bash tests/mounted/contracts/p7s7_composition.sh`
  from the worktree root (no mount, no KVM, and no privilege required).
- **Boundary:** the mounted harness and cached-projection example Lean source files under
  `tests/mounted/MountedProjection.lean`, `tests/mounted/MountedProjection/*.lean`,
  `tests/mounted/ServerMain.lean`, `examples/cached-projection/CachedProjection.lean`,
  `examples/cached-projection/CachedProjection/*.lean`, and temporary detector-control fixture
  files outside the repository; stdout/stderr and exit status.
- **Given:** the worktree (or an isolated extraction named by `LEANIN_FUSE_WORKTREE`);
  temporary affirmative-control and clean negative fixture files under a temporary directory
  outside the repository; source files read-only.
- **When:** the script scans the composition source set with grep/awk detectors, extracts the
  mounted Handler `.read` branch and `Context`, checks the Control and Server anchors, and runs
  every absence detector on its affirmative and clean fixtures.
- **Then:**
  1. the script exits 0 with no `FAIL` line and each check prints `ok p7s7/...` exactly once;
  2. **absent mechanisms (each separately checked with affirmative and clean controls):**
     `CachedProjection.Bridge`, `Control.Executor`, `Runtime.Handle.submit`, and `startCarriers`
     each report zero matches in the composition source set; `Sched.Executor` reports zero
     matches in the mounted cached-projection example sources only (the server requires the
     explicit entry executor); each affirmative-control fixture matches its token and each clean
     fixture matches nothing;
  3. **mounted Handler direct async Service:** the `.read` branch extracted from
     `tests/mounted/MountedProjection/Handler.lean` (from `.read` through the line before
     `.release`) contains `CachedProjection.Service.handleRequestAsync` and contains none of
     `CachedProjection.Bridge`, `openReadOnly`, `readBinFile`, `IO.FS.readFile`, `cachePath`;
     surrounding `Handler.lean` awaits `Control.applyLine` in the control lookup and contains
     `Pump.runBlocking` with each of `IO.FS.readFile ctx.controlFile`,
     `Backing.Adapter.register`, and `Backing.Adapter.release`; `Context` contains
     `blocking : Pump.BlockingRunner` and has no `bridge :`/`controlExec :` field;
  4. **mounted Control async without Executor:** `tests/mounted/MountedProjection/Control.lean`
     defines `applyCommand` and `applyLine` returning `LeanIn.Task.Async`, and contains none of
     `structure Executor`, `namespace Executor`, `LeanIn.Sched.Executor`,
     `Runtime.Handle.submit`, `startCarriers`;
  5. **mounted Server explicit runtime composition and startup hook:**
     `tests/mounted/MountedProjection/Server.lean` contains exactly one
     `LeanIn.Sched.Executor.new`, `withCarrierLoop`, `runOn`, `Io.stop`,
     `Device.runMountedAsync`, `MountOptions`, `stop.installSignalHandlers`, `onStart :=`,
     `Fixture.setup`, `Pump.BlockingRunner.new`, `Pump.BlockingRunner.shutdown`,
     `Pump.Config`/`Pump.Handler`/`Pump.Hooks`, `onFuseSource`, `onBeforeClose`,
     `Backing.passthroughSessionConfig`, and `Backing.passthroughEnabled`; it contains none of
     `Bridge.new`, `bridge.close`, `Control.Executor`, `controlExec.close`, the removed
     mount/source/descriptor/pump/adapter run entry points, or a direct shim mount/unmount or
     post-run stop close (the removed-entry and direct-mount detector patterns are assembled at
     runtime, with affirmative and clean controls);
  6. **read-only:** the script performs no repository writes and leaves
     `git status --porcelain=v1 -uall` byte-identical before/after; temporary fixtures live
     under a temporary directory outside the repository and are removed by an exit trap.
- **Why:** the explicit entry-runtime, direct-`Service.handleRequestAsync`, async-control,
  blocking-pool placement, and startup-hook composition anchors are pinned deterministically on
  an unprivileged host, while the absence tokens are proven absent from the mounted server and
  example sources with affirmative and clean controls.

### P7S8

- **Actor:** a deterministic host caller running `bash tests/mounted/stale_api_census.sh` from
  the worktree root (no mount, KVM, or privilege required).
- **Boundary:** the whole scanned tree excluding `.git`, `.lake`, and build artifacts; the
  `tests/mounted/`, `tests/writable-mounted/`, `tests/extended-mounted/`, and `tests/dynamic/`
  paths; the six server sources `tests/mounted/MountedProjection/Server.lean`,
  `tests/writable-mounted/WritableMounted/{ProjectionServer,PassthroughServer}.lean`,
  `tests/extended-mounted/ExtendedMounted/{ProjectionServer,PassthroughServer}.lean`, and
  `tests/dynamic/DynamicMounted/Server.lean`; the nominated base revision `09ad16e` when the
  scanned root is a git worktree; temporary detector-control fixtures outside the scanned tree;
  stdout/stderr and exit status.
- **Given:** the worktree with the explicit-runtime migration, or an isolated archive of base
  `09ad16e` named by `LEANIN_FUSE_CENSUS_ROOT`; optional `LEANIN_FUSE_CENSUS_BASE`; temporary
  fixtures only under a temporary directory outside the scanned tree.
- **When:** the caller runs `bash tests/mounted/stale_api_census.sh` on the worktree and also
  points `LEANIN_FUSE_CENSUS_ROOT` at an extracted base archive for the stale-entry observation.
- **Then:**
  1. on the worktree the script exits `0` with no `FAIL CENSUS` line and one
     `ok CENSUS/<label>` line per check; `git status --porcelain=v1 -uall` is byte-identical
     before and after, and the exit trap removes all temporary fixtures;
  2. each removed mount/source/descriptor/pump/adapter entry-point detector and the stale
     documentation count and pump-range detectors match an affirmative fixture and do not match a
     clean fixture containing the current async entry points and current count/range values,
     printing `control-positive-<label>` and `control-negative-<label>` once per detector;
  3. on a git worktree `base-removed-entries-present` observes the nominated base revision and
     finds removed entry-point calls in the scanned server paths; on an archive without `.git`
     the same label checks the base-style affirmative fixture;
  4. the whole-tree scan prints zero matches for every detector in the four scanned path
     prefixes (`server-paths-zero-<label>` for each detector); any outside hit is printed as
     `CENSUS/outside-hit:` and must lie in the narrow approved-context allowlist of historical
     record, removal documentation, or detector/contract prose outside the scanned paths, which
     prints `outside-allowlist`; an unexpected outside hit fails the script;
  5. each of the six server files contains exactly one `LeanIn.Sched.Executor.new`,
     `withCarrierLoop`, `LeanIn.Runtime.runOn`, `LeanIn.Runtime.Io.stop`,
     `Device.runMountedAsync`, `Device.MountOptions`, and `stop.installSignalHandlers`, with no
     post-run `stop.close`, printing `anchors-<name>` once per file;
  6. none of the six server files contains a control-module executor, `startCarriers`, or another
     carrier set (`no-extra-runtime`);
  7. a git worktree path prints `readonly-git-status-unchanged`; an archive path prints
     `readonly-archive-root`;
  8. on the isolated base archive the script exits nonzero and reports
     `FAIL CENSUS/server-paths-zero-old-entry-*` for the removed entry calls still present in the
     archived server files, with the synthetic controls and base observation still reported.
- **Why:** the explicit-runtime migration is pinned by a whole-tree census with affirmative and
  clean detector controls, a base-revision observation, a narrow outside-context allowlist, and
  per-server runtime anchors, while keeping stale entry-point names and claims out of the scanned
  server paths and proving the census is read-only.
