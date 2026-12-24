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
  `tests/writable-mounted/README.md`); the lakefiles/manifests for `packages/leanin-fuse`,
  `packages/leanin-fuse-device`, `examples/cached-projection`, `examples/writable-projection`,
  `tests/mounted`, and `tests/writable-mounted`; the six owned contract files
  (`tests/example/cached-projection.contract.md`, `tests/device/pump.contract.md`,
  `tests/device/shim.contract.md`, `tests/device/mounted-smoke.contract.md`,
  `tests/mounted/mounted.contract.md`, `tests/passthrough/passthrough.contract.md`); the three
  neutralized audit scripts (`tests/example/audit.sh`, `tests/mounted/scope_audit.sh`,
  `tests/passthrough/PassthroughScopeCheck.sh`); the owned source docstrings
  (`packages/leanin-fuse-device/LeanInFuseDevice.lean`,
  `packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean`, and the checked unchanged docstrings
  of `Passthrough.lean`, `Backing.lean`, `Pump.lean`, `Device.lean`, and the adapter root,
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
     `examples/cached-projection`, `examples/writable-projection`, `tests/mounted`, and
     `tests/writable-mounted`, the `lakefile.lean` contains exactly
     `require leanin from git "https://github.com/scidonia/leanin" @ "v0.32.1"` and
     `lake-manifest.json` contains `"rev": "69a9c3a6415751ff5d0b8751c2cfabe79671caa0"` and
     `"inputRev": "v0.32.1"`; the device and cached-projection READMEs contain `v0.32.1` and the
     rev `69a9c3a6415751ff5d0b8751c2cfabe79671caa0`, and the writable-projection, mounted, and
     writable-mounted READMEs contain `v0.32.1`; none of those files contains `v0.31.0` or the
     old rev `3eac1a15a77ece901ddb66cbfc07e9f195114cba`;
  3. **device-docs:** `packages/leanin-fuse-device/README.md` contains
     `LeanIn.Task.Async`, `Pump.Handler.ofIO`, `Pump.Handler.ofBlockingIO`,
     `Pump.runBlocking`, `LeanIn.Runtime.BlockingPool`,
     `Pump.InterruptContext.awaitSignal`, `no dedicated reader or writer threads`, the
     current counts `79 cases`, `101 cases`, `507 cases`, and `1058 cases`, and the writable
     entries `mountWritable` and `openWritable`;
  4. **example-docs:** `examples/cached-projection/README.md` contains `v0.32.1`,
     `Service.handleRequestAsync`, `BlockingPool`, the clause
     `no bridge, second executor, or carrier set`, and `866 cases total`; it contains none of
     `CachedProjection/Bridge.lean`, `Bridge.new`, `Bridge.handle`, `Bridge.close`, or
     `Sched.Executor`;
  5. **mounted-docs:** `tests/mounted/README.md` contains `v0.32.1`,
     `Service.handleRequestAsync`, `single pump runtime`, `Pump.Hooks.onStart`,
     `Pump.BlockingRunner`, the clause
     `No `Bridge`, control executor, or second executor/carrier set exists`,
     `Static mode (44 checks)`, and `62 total`; it contains none of `Control.Executor`,
     `Bridge.new`, `Bridge.handle`, `dedicated control executor`, `34 checks`, or `52 checks`;
  6. **contract-counts:** `tests/device/mounted-smoke.contract.md` contains
     `all checks passed (79 cases)`, `all contract checks passed (101 cases)`, and
     `all contract checks passed (507 cases)`, and contains none of
     `all checks passed (50 cases)`, `all contract checks passed (56 cases)`,
     `all contract checks passed (208 cases)`, `all contract checks passed (57 cases)`, or
     `all contract checks passed (345 cases)`; `tests/passthrough/passthrough.contract.md`
     contains `all contract checks passed (1058 cases)` and none of
     `all contract checks passed (666 cases)`;
  7. **stale-claims:** `README.md`, `AGENTS.md`, `ROADMAP.md`, the five package/example/mounted
     READMEs (`packages/leanin-fuse-device/README.md`, `examples/cached-projection/README.md`,
     `examples/writable-projection/README.md`, `tests/mounted/README.md`,
     `tests/writable-mounted/README.md`), `tests/device/mounted-smoke.contract.md`,
     `tests/passthrough/passthrough.contract.md`, and
     `packages/leanin-fuse-device/LeanInFuseDevice.lean` contain zero matches for the
     stale-claim detector tokens `v0\.31\.0`,
     `3eac1a15a77ece901ddb66cbfc07e9f195114cba`, `eb4b065`, `950 cases`, `### \`Bridge\``,
     `Bridge\.new`, `Bridge\.handle`, `Bridge\.close`, `CachedProjection/Bridge\.lean`,
     `dedicated control executor`, `starts the \`Bridge\``, `Control\.Executor\.new`,
     `all checks passed \(50 cases\)`, `all contract checks passed \(56 cases\)`,
     `all contract checks passed \(208 cases\)`, `all contract checks passed \(57 cases\)`,
     `all contract checks passed \(345 cases\)`, `all contract checks passed \(666 cases\)`,
     `34 checks`, and `52 checks`; the affirmative fixture containing every listed token is
     matched by the same detector and the clean fixture containing current documentation wording
     with `v0.32.1` and the `79/101/507/1058` counts matches nothing (`stale-claims-control`
     passes);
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
      its module docstring (no stale `eb4b065`, covered by stale-claims), and
      `packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean` contains the normalized clause
      ``the read-only and writable backing path open helpers (`openReadOnly`/`openWritable`)``;
      the remaining checked owned docstrings (`Passthrough.lean`, `Backing.lean`, `Pump.lean`,
      `Device.lean`, and the adapter root, `Device`, and `FakeDevice` modules) already describe
      their delivered behavior accurately and need no edit;
  11. **root-docs:** `README.md`, `AGENTS.md`, and `ROADMAP.md` each contain `v0.32.1` and
      the LeanIn rev `69a9c3a6415751ff5d0b8751c2cfabe79671caa0`; `README.md` and `AGENTS.md`
      carry the current check counts and write-scope tokens `tests/writable-mounted`, `ENOSYS`,
      `631`, `565`, `407`, `866`, and `384`; `ROADMAP.md` carries `write-intent`,
      `tests/writable-mounted`, `ENOSYS`, and `CAP_SYS_ADMIN`; `packages/leanin-fuse-device/README.md`
      carries the current device/passthrough counts and writable mount/open entries; none of the
      root documents contains stale tokens `v0.31.0`, `eb4b065`, `950 cases`, `266 cases`,
      `211 cases`, or `75 wire`;
  12. **read-only:** `git status --porcelain=v1 -uall` before and after the run is byte-identical;
      the temporary fixture directory is removed by an EXIT trap; the script uses no network,
      clock, sleep, timeout, mount, or `/dev/fuse`.
- **Why:** so the root, package, example, and mounted documentation, contracts, and source
  docstrings state the delivered LeanIn pin, writable behavior, and observed check counts, and
  stale claims are rejected with an affirmative/negative control.
