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
