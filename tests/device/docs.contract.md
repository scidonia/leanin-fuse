# Device documentation and contract claim audit scenarios

Behavior of the deterministic read-only documentation audit `tests/device/docs_audit.sh` over
the owned READMEs, lakefiles/manifests, mounted-smoke contract counts, owned contracts, audit
scripts, and non-owned reference documentation.

Each scenario names its actor, the public boundary it crosses, the observable state and actions,
the observable outcome, and why it matters.

### DOCS1 — Owned documentation, manifests, contracts, and audit wording match the delivered API, LeanIn `v0.32.1`, and observed check counts; non-owned gaps are reported without editing

- **Actor:** a deterministic host caller running `bash tests/device/docs_audit.sh` from the
  worktree root (no package build, mount, network, VM, or privilege required), together with the
  deterministic device/passthrough/example runners and static audits in the final regression.
- **Boundary:** stdout/stderr and exit status of `bash tests/device/docs_audit.sh`; the owned
  READMEs (`packages/leanin-fuse-device/README.md`, `examples/cached-projection/README.md`,
  `tests/mounted/README.md`); the owned lakefiles/manifests for `packages/leanin-fuse-device`,
  `examples/cached-projection`, and `tests/mounted`; `tests/device/mounted-smoke.contract.md`;
  the six existing owned contract files (`tests/example/cached-projection.contract.md`,
  `tests/device/pump.contract.md`, `tests/device/shim.contract.md`,
  `tests/device/mounted-smoke.contract.md`, `tests/mounted/mounted.contract.md`,
  `tests/passthrough/passthrough.contract.md`); the three neutralized audit scripts
  (`tests/example/audit.sh`, `tests/mounted/scope_audit.sh`,
  `tests/passthrough/PassthroughScopeCheck.sh`); the non-owned reference files
  (`README.md`, `AGENTS.md`, `ROADMAP.md`, `packages/leanin-fuse-device/LeanInFuseDevice.lean`);
  and `git status --porcelain=v1 -uall` before/after (read-only invariant).
- **Given:** the worktree contents; base revision `a4d164bd0813801ad49b166dcc1ce298289a488d`
  reachable in the worktree; `LEANIN_FUSE_WORKTREE` may point the script at a disposable base
  clone/checkout for the base observation; temporary affirmative/clean detector fixtures under
  `$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-docs-audit.XXXXXX")` outside the repository; the
  script uses bash, git, grep, and coreutils only and performs no repository writes.
- **When:** run `bash tests/device/docs_audit.sh` from the worktree root. The script prints one
  `ok DOCS/<label>` or `FAIL DOCS/<label>: <detail>` line per check, prints `gap <path>: <detail>`
  advisory lines for non-owned stale documentation, and ends with `ok DOCS (13 checks)` or
  `FAIL DOCS: <n> of 13 checks failed`.
- **Then:**
  1. the script exits `0`, prints no `FAIL DOCS` line, its final line is `ok DOCS (13 checks)`,
     and each required label appears exactly once: `pins`, `device-docs`, `example-docs`,
     `mounted-docs`, `contract-counts`, `stale-claims`, `stale-claims-control`,
     `neutral-vocabulary`, `neutral-vocabulary-control`, `contract-vocabulary`,
     `contract-vocabulary-control`, `non-owned-gaps`, `readonly-status`;
  2. **pins:** for each of `packages/leanin-fuse-device`, `examples/cached-projection`, and
     `tests/mounted`, the `lakefile.lean` contains exactly
     `require leanin from git "https://github.com/scidonia/leanin" @ "v0.32.1"` and
     `lake-manifest.json` contains `"rev": "69a9c3a6415751ff5d0b8751c2cfabe79671caa0"` and
     `"inputRev": "v0.32.1"`; the device and example READMEs contain `v0.32.1` and the rev
     `69a9c3a6415751ff5d0b8751c2cfabe79671caa0`, and the mounted README contains `v0.32.1`; none
     of those files contains `v0.31.0` or the old rev `3eac1a15a77ece901ddb66cbfc07e9f195114cba`;
  3. **device-docs:** `packages/leanin-fuse-device/README.md` contains `LeanIn.Task.Async`,
     `Pump.Handler.ofIO`, `Pump.Handler.ofBlockingIO`, `Pump.runBlocking`,
     `LeanIn.Runtime.BlockingPool`, `Pump.InterruptContext.awaitSignal`,
     `no dedicated reader or writer threads`, and the current counts `79 cases`, `57 cases`,
     `345 cases`, and `666 cases`;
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
     `all checks passed (79 cases)`, `all contract checks passed (57 cases)`, and
     `all contract checks passed (345 cases)`, and contains none of `all checks passed (50 cases)`,
     `all contract checks passed (56 cases)`, or `all contract checks passed (208 cases)`;
  7. **stale-claims:** the three READMEs and `tests/device/mounted-smoke.contract.md` contain zero
     matches for the stale-claim detector tokens `v0\.31\.0`,
     `3eac1a15a77ece901ddb66cbfc07e9f195114cba`, `950 cases`, `### \`Bridge\``, `Bridge\.new`,
     `Bridge\.handle`, `Bridge\.close`, `CachedProjection/Bridge\.lean`,
     `dedicated control executor`, `starts the \`Bridge\``, `Control\.Executor\.new`,
     `all checks passed \(50 cases\)`, `all contract checks passed \(56 cases\)`,
     `all contract checks passed \(208 cases\)`, `34 checks`, and `52 checks`; the affirmative
     fixture containing every listed token is matched by the same detector and the clean fixture
     matches nothing (`stale-claims-control` passes);
  8. **neutral-vocabulary:** the three READMEs and the three audit scripts
     (`tests/example/audit.sh`, `tests/mounted/scope_audit.sh`,
     `tests/passthrough/PassthroughScopeCheck.sh`) contain zero matches for `A1 owned prefixes`,
     `item base`, `owned-path`, `owned paths`, `owned prefixes`, and `owned README`; the
     affirmative fixture containing each token is matched by the same detector and the clean
     fixture matches nothing (`neutral-vocabulary-control` passes); check labels (`A1`,
     `ok SCOPE/<label>`, `ok PASS7 scope/absence audit`) and counts stay unchanged;
  9. **contract-vocabulary:** the configured contract-vocabulary detector in
     `tests/device/docs_audit.sh` reports zero matches over the six owned contract files named in
     the Boundary; its affirmative fixture containing every configured decision-record/process
     field label and slice reference is matched by the same detector and its clean fixture
     matches nothing (`contract-vocabulary-control` passes); `docs.contract.md` itself is not
     one of the six scanned files and records only repository behavior;
  10. **non-owned-gaps:** `git -C "$root" diff --quiet "$BASE" -- README.md AGENTS.md ROADMAP.md
      packages/leanin-fuse-device/LeanInFuseDevice.lean` succeeds (non-owned files byte-identical
      to base `a4d164bd0813801ad49b166dcc1ce298289a488d`), and stdout contains the advisory gap
      lines naming `README.md`, `AGENTS.md`, `ROADMAP.md` (`v0.31.0` pin), and
      `packages/leanin-fuse-device/LeanInFuseDevice.lean` (`eb4b065`/pre-async docstring); those
      files are reported only and never edited;
  11. **read-only:** `git status --porcelain=v1 -uall` before and after the run is byte-identical;
      the temporary fixture directory is removed by an EXIT trap; the script uses no network,
      clock, sleep, timeout, mount, or `/dev/fuse`.
- **Why:** the owned READMEs, manifests, contract rows, and audit wording must state the delivered
  async/single-runtime/blocking-pool behavior and LeanIn `v0.32.1` without stale Bridge/v0.31.0 or
  old-count claims or workflow/decision-record vocabulary, while non-owned stale documentation is
  surfaced for a separate owner without widening the change's scope or editing those files.
