# Device documentation and contract claim audit scenarios

Behavior of the deterministic read-only documentation audit `tests/device/docs_audit.sh` over
the owned READMEs, lakefiles/manifests, mounted-smoke contract counts, owned contracts, audit
scripts, owned source docstrings, and root reference documentation.

Each scenario names its actor, the public boundary it crosses, the observable state and actions,
the observable outcome, and why it matters.

### DOCS1 — Owned documentation, contracts, counts, and source docstrings match delivered behavior and observed counts

- **Actor:** a deterministic host caller running `bash tests/device/docs_audit.sh` from the
  worktree root (no package build, mount, network, VM, or privilege required), together with the
  deterministic device/passthrough/example runners and static audits in the final regression.
- **Boundary:** stdout/stderr and exit status of `bash tests/device/docs_audit.sh`; the owned
  READMEs (`packages/leanin-fuse-device/README.md`, `examples/cached-projection/README.md`,
  `examples/writable-projection/README.md`, `tests/mounted/README.md`,
  `tests/writable-mounted/README.md`, `tests/extended-mounted/README.md`, and the pin claim in
  `examples/dynamic-projection/README.md`);
  the lakefiles/manifests for `packages/leanin-fuse`, `packages/leanin-fuse-device`,
  `examples/cached-projection`, `examples/writable-projection`, `examples/dynamic-projection`,
  `tests/dynamic`, `tests/mounted`, `tests/writable-mounted`, and `tests/extended-mounted`; the
  six owned contract files (`tests/example/cached-projection.contract.md`,
  `tests/device/pump.contract.md`, `tests/device/shim.contract.md`,
  `tests/device/mounted-smoke.contract.md`, `tests/mounted/mounted.contract.md`,
  `tests/passthrough/passthrough.contract.md`), the extended-mounted behavior contract
  (`tests/extended-mounted/extended-mounted.contract.md`), and the extended suite's
  static/runtime audit script (`tests/extended-mounted/scope_audit.sh`); the three
  neutralized audit scripts (`tests/example/audit.sh`, `tests/mounted/scope_audit.sh`,
  `tests/passthrough/PassthroughScopeCheck.sh`); the owned source docstrings
  (`packages/leanin-fuse-device/LeanInFuseDevice.lean`,
  `packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean`, and the owned module docstrings of
  `Passthrough.lean`, `Backing.lean`, `Pump.lean`, `Device.lean`, and the adapter root,
  `Device`, and `FakeDevice` modules); the non-owned reference files (`README.md`, `AGENTS.md`,
  `ROADMAP.md`); and `git status --porcelain=v1 -uall` before/after (read-only invariant).
- **Given:** the worktree contents; `LEANIN_FUSE_WORKTREE` may point the script at a disposable
  checkout for an isolated run; temporary affirmative/clean detector fixtures under
  `$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-docs-audit.XXXXXX")` outside the
  repository; the script uses bash, git, grep, and coreutils only and performs no repository
  writes.
- **When:** run `bash tests/device/docs_audit.sh` from the worktree root. The script prints one
  `ok DOCS/<label>` or `FAIL DOCS/<label>: <detail>` line per check and ends with
  `ok DOCS (14 checks)` or `FAIL DOCS: <n> of 14 checks failed`.
- **Then:**
  1. the script exits `0`, prints no `FAIL DOCS` line, its final line is `ok DOCS (14 checks)`,
     and each required label appears exactly once: `pins`, `device-docs`, `example-docs`,
     `mounted-docs`, `contract-counts`, `stale-claims`, `stale-claims-control`,
     `neutral-vocabulary`, `neutral-vocabulary-control`, `contract-vocabulary`,
     `contract-vocabulary-control`, `source-docstrings`, `root-docs`, `readonly-status`;
  2. **pins:** for each of `packages/leanin-fuse`, `packages/leanin-fuse-device`,
     `examples/cached-projection`, `examples/writable-projection`,
     `examples/dynamic-projection`, `tests/dynamic`, `tests/mounted`, `tests/writable-mounted`,
     and `tests/extended-mounted`, the `lakefile.lean` contains exactly
     `require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"` and
     `lake-manifest.json` contains `"rev": "919801f4aae2acb81992d727fce05d5dc84fe33e"` and
     `"inputRev": "v0.35.0"`; the device and cached-projection READMEs contain `v0.35.0` and the
     rev `919801f4aae2acb81992d727fce05d5dc84fe33e`, and the writable-projection, mounted,
     writable-mounted, dynamic-projection, and extended-mounted READMEs contain `v0.35.0`; the
     device, cached-projection, writable-projection, mounted, writable-mounted, and
     extended-mounted READMEs scanned for stale pins contain no stale pre-`v0.35.0` LeanIn tag
     or revision;
  3. **device-docs:** `packages/leanin-fuse-device/README.md` contains
     `LeanIn.Task.Async`, `Pump.Handler.ofIO`, `Pump.Handler.ofBlockingIO`,
     `Pump.runBlocking`, `Pump.runAsync`, `Device.runMountedAsync`, `MountOptions`,
     `mountFailed`, `LeanIn.Runtime.BlockingPool`,
     `Pump.InterruptContext.awaitSignal`, `no dedicated reader or writer threads`, the
     current counts `79 cases`, `101 cases`, `811 cases`, `PUMP1–PUMP27`, and `1706 cases`, the
     extended-documentation tokens `PUMP25`, `PUMP26`, `PUMP27`, `PASS25`,
     `tests/extended-mounted`, `Fuse.setxattrExt`, `READDIRPLUS`, `STATX`, `writeRequests`,
     `metadataRequests`, and `runCarriersWait`, and the writable entries `mountWritable` and
     `openWritable`; the `runCarriersWait` token is the explicit caller-owned multi-carrier
     mounted-smoke runtime description (`LeanIn.Runtime.runCarriersWait` with 3 carriers and no
     `LeanIn.Runtime.Io.stop`);
  4. **example-docs:** `examples/cached-projection/README.md` contains `v0.35.0`,
     `Service.handleRequestAsync`, `BlockingPool`, the clause
     `no bridge, second executor, or carrier set`, `866 cases total`, `READLINK`, and
     `READDIRPLUS`; it contains none of `CachedProjection/Bridge.lean`, `Bridge.new`,
     `Bridge.handle`, `Bridge.close`, or `Sched.Executor`;
  5. **mounted-docs:** `tests/mounted/README.md` contains `v0.35.0`,
     `Service.handleRequestAsync`, `single pump runtime`, `Pump.Hooks.onStart`,
     `Pump.BlockingRunner`, the clause
     `No `Bridge`, control executor, or second executor/carrier set exists`,
     `Static mode (44 checks)`, `62 total`, and `tests/extended-mounted`; it contains none of
     `Control.Executor`, `Bridge.new`, `Bridge.handle`, `dedicated control executor`,
     `34 checks`, or `52 checks`;
  6. **contract-counts:** `tests/device/mounted-smoke.contract.md` contains
     `all checks passed (79 cases)`, `all contract checks passed (101 cases)`, and
     `all contract checks passed (811 cases)`, records the explicit caller-owned multi-carrier
     mounted runtime wording (`LeanIn.Runtime.runCarriersWait` with 3 carriers on the caller
     thread and no `LeanIn.Runtime.Io.stop`, and zero `withCarrierLoop`/`runOn`/`Io.stop` use in
     `tests/device/MountedSmoke.lean`) in its mounted-smoke scenarios, and contains none of the
     stale count lines rejected by the audit, including `all checks passed (560 cases)` and
     `all contract checks passed (560 cases)`; `tests/passthrough/passthrough.contract.md`
     contains `all contract checks passed (1706 cases)` and none of the stale count lines
     rejected by the audit, including `all contract checks passed (1108 cases)`;
  7. **stale-claims:** `README.md`, `AGENTS.md`, `ROADMAP.md`, the five package/example/mounted
     READMEs (`packages/leanin-fuse-device/README.md`, `examples/cached-projection/README.md`,
     `examples/writable-projection/README.md`, `tests/mounted/README.md`,
     `tests/writable-mounted/README.md`), `tests/extended-mounted/README.md`,
     `tests/device/mounted-smoke.contract.md` (including its explicit multi-carrier
     `runCarriersWait` runtime wording),
     `tests/passthrough/passthrough.contract.md`, and
     `packages/leanin-fuse-device/LeanInFuseDevice.lean` contain zero matches for the configured
     stale-claim detector in `tests/device/docs_audit.sh` (covering the superseded earlier pin
     tags and revisions, including the just-superseded old pin tag and old revision tokens and
     every earlier pin tag and revision, removed bridge and executor tokens, old case counts
     such as `560 cases`, `1108 cases`,
     `652 cases`, `589 cases`, `674 cases`, `8103 cases`, `518 cases`, `407 cases`,
     `384 cases`, and `PUMP1–PUMP24`, stale out-of-scope operation wording variants, and
     pre-combined audit base revisions); the stale-claim scan exempts only the fenced JSON
     manifest block in `ROADMAP.md` section 12 and scans every other file and region, including
     section 11's manifest and prose; the affirmative fixture containing every configured stale
     token (including the just-superseded old pin tag and old revision) is matched by the same
     detector and the clean fixture containing current documentation wording with `v0.35.0` and
     the `79/101/811/1706` counts matches nothing (`stale-claims-control` passes);
  8. **neutral-vocabulary:** the three READMEs (`packages/leanin-fuse-device/README.md`,
     `examples/cached-projection/README.md`, `tests/mounted/README.md`) and the three audit scripts
     (`tests/example/audit.sh`, `tests/mounted/scope_audit.sh`,
     `tests/passthrough/PassthroughScopeCheck.sh`) contain zero matches for the configured
     neutral-vocabulary path-phrase detector in `tests/device/docs_audit.sh`; the affirmative
     fixture containing each configured token is matched by the same detector and the clean
     fixture matches nothing (`neutral-vocabulary-control` passes); check labels (`A1`,
     `ok SCOPE/<label>`, `ok PASS7 scope/absence audit`) and counts stay unchanged;
  9. **contract-vocabulary:** the configured contract-vocabulary detector in
     `tests/device/docs_audit.sh` reports zero matches over the six owned contract files named in
     the Boundary; its affirmative fixture containing every configured decision-record/process
     field label and slice reference is matched by the same detector and its clean fixture
     matches nothing (`contract-vocabulary-control` passes); `docs.contract.md` itself is not
     one of the six scanned files and records only repository behavior;
  10. **source-docstrings:** `packages/leanin-fuse-device/LeanInFuseDevice.lean` contains the
      literals `mountWritable`, `openWritable`, `opensBackingWritable`, and `userspaceWrites` in
      its module docstring, and `packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean` contains
      the normalized clause
      ``the read-only and writable backing path open helpers (`openReadOnly`/`openWritable`)``;
      the audit makes no further literal token assertions over the owned source docstrings, and
      the adapter and device source docstrings (`Pump.runAsync`, `Device.lean`'s `MountOptions`,
      `runSourcesAsync`, `runDescriptorsAsync`, `runMountedAsync`, and `Pump.Error.mountFailed`)
      describe their explicit-runtime behavior on the caller's LeanIn runtime;
  11. **root-docs:** `README.md`, `AGENTS.md`, and `ROADMAP.md` each contain `v0.35.0` and the
      LeanIn rev `919801f4aae2acb81992d727fce05d5dc84fe33e`; `README.md` and `AGENTS.md` carry
      `tests/integration/run.sh`, the write-support token `tests/writable-mounted`, `ENOSYS`,
      the current counts `1220`, `964`, `752`, `14936`, `1667`, `136`, `562`, `79`, `101`,
      `811`, `1706`, `866`, `1489`, and `577`, and the extended-operation/API/group tokens
      `LINK`, `SYMLINK`, `READLINK`, `MKNOD`, `FALLOCATE`, `COPY_FILE_RANGE`, `SETXATTR`,
      `GETXATTR`, `LISTXATTR`, `REMOVEXATTR`, `FSYNCDIR`, `READDIRPLUS`, `LSEEK`, `STATX`,
      `tests/extended-mounted`, `setAliasGroup`, `linkGroup`, `TMPFILE`, `IOCTL`, `SYNCFS`,
      `removemapping`, `Fuse.setxattrExt`, `negotiatedFlags`, `sessionConfig`,
      `zeroValidityPolicy`, `DirentPlus.entry`, `StatxOut`, `ADP19`, `ADP20`, `ALIAS1–ALIAS9`,
      `XW1–XW9`, `XS1–XS5`, `PUMP25`, `PUMP26`, `PUMP27`, `PASS25`, `SMOKE12`, `SMOKE13`, and
      `XM1–XM11`; `ROADMAP.md` carries `write-intent`, `tests/writable-mounted`, `ENOSYS`,
      `CAP_SYS_ADMIN`, and `tests/extended-mounted`;
      `packages/leanin-fuse-device/README.md` carries the current device/passthrough counts
      `79 cases`, `101 cases`, `811 cases`, `1706 cases`, the group range `PUMP1–PUMP27`, the
      extended tokens `PUMP25`, `PUMP26`, `PUMP27`, and `PASS25`, and writable mount/open
      entries; none of the root documents contains a stale pin, count, or scope token rejected
      by the audit, and the `ROADMAP.md` stale-token scan exempts only the fenced JSON manifest
      block in section 12 while scanning the rest of the document, including section 11's
      manifest and prose;
  12. **read-only:** `git status --porcelain=v1 -uall` before and after the run is byte-identical;
      the temporary fixture directory is removed by an EXIT trap; the script uses no network,
      clock, sleep, timeout, mount, or `/dev/fuse`.
- **Why:** so the root, package, example, and mounted documentation, contracts, and source
  docstrings state the delivered combined LeanIn pin, writable behavior, and observed check
  counts, and stale claims are rejected with an affirmative/negative control.
