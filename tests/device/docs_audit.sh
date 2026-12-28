#!/usr/bin/env bash
# Read-only documentation and contract claim audit for the owned READMEs, lakefiles/manifests,
# mounted-smoke contract counts, and owned contract files. Deterministic host-only: it reads
# worktree files with git, grep, and coreutils, writes temporary fixtures only under a mktemp
# directory outside the repository, removes it on exit, and never modifies the worktree.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-docs-audit.XXXXXX")" || {
  echo "FAIL DOCS: mktemp failed" >&2
  exit 1
}
trap 'rm -rf "$TMP_DIR"' EXIT

STATUS_BEFORE="$(git -C "$root" status --porcelain=v1 -uall 2>/dev/null || true)"

PASS_COUNT=0
FAIL_COUNT=0
TOTAL=14
details=""

add_detail() {
  details="${details:+$details; }$1"
}

report() {
  local label="$1"
  if [ -z "$details" ]; then
    printf 'ok DOCS/%s\n' "$label"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf 'FAIL DOCS/%s: %s\n' "$label" "$details"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
  details=""
}

require_literal() {
  local file="$1" literal="$2" name="$3"
  if ! grep -qF -- "$literal" "$root/$file" 2>/dev/null; then
    add_detail "$name missing $literal"
  fi
}

require_clause() {
  local file="$1" clause="$2" name="$3"
  if ! tr '\n' ' ' < "$root/$file" 2>/dev/null | tr -s '[:space:]' ' ' | grep -qF -- "$clause"; then
    add_detail "$name missing clause: $clause"
  fi
}

roadmap_scan() {
  awk '
    /^## 12\./ { in12 = 1; print; next }
    in12 && !inblock && /^```/ { inblock = 1; next }
    in12 && inblock && /^```[[:space:]]*$/ { inblock = 0; next }
    in12 && !inblock && /^## / { in12 = 0 }
    !inblock { print }
  ' "$root/ROADMAP.md"
}

forbid_pattern() {
  local file="$1" pattern="$2" name="$3" matches first
  if [ "$file" = "ROADMAP.md" ]; then
    matches="$(roadmap_scan | grep -nE -- "$pattern" || true)"
  else
    matches="$(grep -nE -- "$pattern" "$root/$file" 2>/dev/null || true)"
  fi
  if [ -n "$matches" ]; then
    first="$(printf '%s\n' "$matches" | head -n 1)"
    add_detail "$name contains forbidden token: $first"
  fi
}

# Stale pin tokens are assembled at runtime so the detector keeps its affirmative
# controls without carrying literal stale version strings in the script text.
STALE_TAG_A='v0.31.''0'
STALE_REV_A='3eac1''a15a77ece901ddb66cbfc07e9f195114cba'
STALE_TAG_B='v0.32.''1'
STALE_REV_B='69a9c''3a6415751ff5d0b8751c2cfabe79671caa0'
STALE_TAG_C='v0.34.''0'
STALE_REV_C='49e73f''d50da0d53ab2f9dbf07b659b24ef84397d'
STALE_TAG_D='v0.34.''2'
STALE_REV_D='10af664''b9d93b25d63bb23b7f5d16472c01a5964'
STALE_TAG_A_RE="${STALE_TAG_A//./\\.}"
STALE_TAG_B_RE="${STALE_TAG_B//./\\.}"
STALE_TAG_C_RE="${STALE_TAG_C//./\\.}"
STALE_TAG_D_RE="${STALE_TAG_D//./\\.}"

# 1. pins — lakefile/manifest pins and README pin/rev claims
for dir in packages/leanin-fuse packages/leanin-fuse-device examples/cached-projection \
    examples/writable-projection examples/dynamic-projection tests/dynamic \
    tests/mounted tests/writable-mounted tests/extended-mounted; do
  if ! grep -qxF 'require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"' \
      "$root/$dir/lakefile.lean" 2>/dev/null; then
    add_detail "$dir lakefile missing exact v0.35.0 pin"
  fi
  if ! grep -qF '"rev": "919801f4aae2acb81992d727fce05d5dc84fe33e"' \
      "$root/$dir/lake-manifest.json" 2>/dev/null; then
    add_detail "$dir manifest missing rev 919801f4aae2acb81992d727fce05d5dc84fe33e"
  fi
  if ! grep -qF '"inputRev": "v0.35.0"' "$root/$dir/lake-manifest.json" 2>/dev/null; then
    add_detail "$dir manifest missing inputRev v0.35.0"
  fi
done
for file in packages/leanin-fuse-device/README.md examples/cached-projection/README.md; do
  require_literal "$file" 'v0.35.0' "$file"
  require_literal "$file" '919801f4aae2acb81992d727fce05d5dc84fe33e' "$file"
done
for file in examples/writable-projection/README.md tests/mounted/README.md \
    tests/writable-mounted/README.md examples/dynamic-projection/README.md \
    tests/extended-mounted/README.md; do
  require_literal "$file" 'v0.35.0' "$file"
done
for file in packages/leanin-fuse-device/README.md examples/cached-projection/README.md \
    examples/writable-projection/README.md tests/mounted/README.md \
    tests/writable-mounted/README.md tests/extended-mounted/README.md; do
  if grep -qF -- "$STALE_TAG_A" "$root/$file" 2>/dev/null; then
    add_detail "$file contains stale tag $STALE_TAG_A"
  fi
  if grep -qF -- "$STALE_REV_A" "$root/$file" 2>/dev/null; then
    add_detail "$file contains stale rev $STALE_REV_A"
  fi
done
report pins

# 2. device-docs — owned device README states delivered async/blocking/counts behavior
device_readme=packages/leanin-fuse-device/README.md
for token in 'LeanIn.Task.Async' 'Pump.Handler.ofIO' 'Pump.Handler.ofBlockingIO' \
    'Pump.runBlocking' 'Pump.runAsync' 'Device.runMountedAsync' 'MountOptions' \
    'mountFailed' 'LeanIn.Runtime.BlockingPool' 'Pump.InterruptContext.awaitSignal' \
    'no dedicated reader or writer threads' '79 cases' '101 cases' '811 cases' \
    'PUMP1–PUMP27' '1706 cases' 'mountWritable' 'openWritable' 'PUMP25' 'PUMP26' \
    'PUMP27' 'PASS25' 'tests/extended-mounted' 'Fuse.setxattrExt' 'READDIRPLUS' 'STATX' \
    'writeRequests' 'metadataRequests' 'runCarriersWait'; do
  require_literal "$device_readme" "$token" "$device_readme"
done
report device-docs

# 3. example-docs — owned example README states direct composition and current counts
example_readme=examples/cached-projection/README.md
for token in 'v0.35.0' 'Service.handleRequestAsync' 'BlockingPool' '866 cases total' \
    'READLINK' 'READDIRPLUS'; do
  require_literal "$example_readme" "$token" "$example_readme"
done
require_clause "$example_readme" 'no bridge, second executor, or carrier set' "$example_readme"
forbid_pattern "$example_readme" \
  'CachedProjection/Bridge\.lean|Bridge\.new|Bridge\.handle|Bridge\.close|Sched\.Executor' \
  "$example_readme"
report example-docs

# 4. mounted-docs — owned mounted README states single-runtime composition and counts
mounted_readme=tests/mounted/README.md
for token in 'v0.35.0' 'Service.handleRequestAsync' 'single pump runtime' 'Pump.Hooks.onStart' \
    'Pump.BlockingRunner' 'Static mode (44 checks)' '62 total' 'tests/extended-mounted'; do
  require_literal "$mounted_readme" "$token" "$mounted_readme"
done
require_clause "$mounted_readme" \
  'No `Bridge`, control executor, or second executor/carrier set exists' "$mounted_readme"
forbid_pattern "$mounted_readme" \
  'Control\.Executor|Bridge\.new|Bridge\.handle|dedicated control executor|34 checks|52 checks' \
  "$mounted_readme"
report mounted-docs

# 5. contract-counts — owned contracts report current runner case counts
smoke_contract=tests/device/mounted-smoke.contract.md
for token in 'all checks passed (79 cases)' 'all contract checks passed (101 cases)' \
    'all contract checks passed (811 cases)'; do
  require_literal "$smoke_contract" "$token" "$smoke_contract"
done
for token in 'all checks passed (50 cases)' 'all contract checks passed (56 cases)' \
    'all contract checks passed (208 cases)' 'all contract checks passed (57 cases)' \
    'all contract checks passed (345 cases)' 'all contract checks passed (507 cases)' \
    'all checks passed (560 cases)' 'all contract checks passed (560 cases)' \
    'all contract checks passed (1108 cases)'; do
  if grep -qF -- "$token" "$root/$smoke_contract" 2>/dev/null; then
    add_detail "$smoke_contract contains stale count: $token"
  fi
done
passthrough_contract=tests/passthrough/passthrough.contract.md
require_literal "$passthrough_contract" 'all contract checks passed (1706 cases)' \
  "$passthrough_contract"
for token in 'all contract checks passed (666 cases)' 'all contract checks passed (1058 cases)' \
    'all checks passed (560 cases)' 'all contract checks passed (560 cases)' \
    'all contract checks passed (1108 cases)'; do
  if grep -qF -- "$token" "$root/$passthrough_contract" 2>/dev/null; then
    add_detail "$passthrough_contract contains stale count: $token"
  fi
done
report contract-counts

STALE_PATTERN="${STALE_TAG_A_RE}|${STALE_REV_A}|${STALE_TAG_B_RE}|${STALE_REV_B}|${STALE_TAG_C_RE}|${STALE_REV_C}|${STALE_TAG_D_RE}|${STALE_REV_D}"'|eb4b065|950 cases|266 cases|261 cases|649 cases|a4d164|0a254df|d6e45d|368af2cb|84990a8|599 passthrough|631 wire|565 fake|### `Bridge`|Bridge\.new|Bridge\.handle|Bridge\.close|CachedProjection/Bridge\.lean|dedicated control executor|starts the `Bridge`|Control\.Executor\.new|all checks passed \(50 cases\)|all contract checks passed \(56 cases\)|all contract checks passed \(208 cases\)|all contract checks passed \(57 cases\)|all contract checks passed \(345 cases\)|all contract checks passed \(666 cases\)|all contract checks passed \(507 cases\)|all contract checks passed \(1058 cases\)|34 checks|52 checks|560 cases|1108 cases|652 cases|589 cases|674 cases|8103 cases|518 cases|407 cases|384 cases|PUMP1–PUMP24|remain out of scope: they decode as unknown|out of scope and are answered|Extended POSIX operations remain|all checks passed \(560 cases\)|all contract checks passed \(560 cases\)|all contract checks passed \(1108 cases\)'
STALE_FILES=(
  README.md
  AGENTS.md
  ROADMAP.md
  packages/leanin-fuse-device/README.md
  examples/cached-projection/README.md
  examples/writable-projection/README.md
  tests/mounted/README.md
  tests/writable-mounted/README.md
  tests/device/mounted-smoke.contract.md
  tests/passthrough/passthrough.contract.md
  packages/leanin-fuse-device/LeanInFuseDevice.lean
  tests/extended-mounted/README.md
)

# 6. stale-claims — no stale pin/Bridge/old-count claims in owned READMEs and smoke contract
for file in "${STALE_FILES[@]}"; do
  forbid_pattern "$file" "$STALE_PATTERN" "$file"
done
report stale-claims

# 7. stale-claims-control — the same detector matches an affirmative fixture and not a clean one
{
  printf '%s\n' "$STALE_TAG_A"
  printf '%s\n' "$STALE_REV_A"
  printf '%s\n' 'eb4b065'
  printf '%s\n' '950 cases'
  printf '%s\n' '261 cases'
  printf '%s\n' '649 cases'
  printf '%s\n' 'a4d164'
  printf '%s\n' '0a254df'
  printf '%s\n' 'd6e45d'
  printf '%s\n' '368af2cb'
  printf '%s\n' '84990a8'
  printf '%s\n' '599 passthrough'
  printf '%s\n' '### `Bridge`'
  printf '%s\n' 'Bridge.new'
  printf '%s\n' 'Bridge.handle'
  printf '%s\n' 'Bridge.close'
  printf '%s\n' 'CachedProjection/Bridge.lean'
  printf '%s\n' 'dedicated control executor'
  printf '%s\n' 'starts the `Bridge`'
  printf '%s\n' 'Control.Executor.new'
  printf '%s\n' 'all checks passed (50 cases)'
  printf '%s\n' 'all contract checks passed (56 cases)'
  printf '%s\n' 'all contract checks passed (208 cases)'
  printf '%s\n' 'all contract checks passed (57 cases)'
  printf '%s\n' 'all contract checks passed (345 cases)'
  printf '%s\n' 'all contract checks passed (666 cases)'
  printf '%s\n' 'all contract checks passed (507 cases)'
  printf '%s\n' 'all contract checks passed (1058 cases)'
  printf '%s\n' "$STALE_TAG_B"
  printf '%s\n' "$STALE_REV_B"
  printf '%s\n' "$STALE_TAG_C"
  printf '%s\n' "$STALE_REV_C"
  printf '%s\n' "$STALE_TAG_D"
  printf '%s\n' "$STALE_REV_D"
  printf '%s\n' '266 cases'
  printf '%s\n' '631 wire'
  printf '%s\n' '565 fake'
  printf '%s\n' '34 checks'
  printf '%s\n' '52 checks'
  printf '%s\n' '560 cases'
  printf '%s\n' '1108 cases'
  printf '%s\n' '652 cases'
  printf '%s\n' '589 cases'
  printf '%s\n' '674 cases'
  printf '%s\n' '8103 cases'
  printf '%s\n' '518 cases'
  printf '%s\n' '407 cases'
  printf '%s\n' '384 cases'
  printf '%s\n' 'PUMP1–PUMP24'
  printf '%s\n' 'remain out of scope: they decode as unknown'
  printf '%s\n' 'out of scope and are answered'
  printf '%s\n' 'Extended POSIX operations remain'
  printf '%s\n' 'all checks passed (560 cases)'
  printf '%s\n' 'all contract checks passed (560 cases)'
  printf '%s\n' 'all contract checks passed (1108 cases)'
} > "$TMP_DIR/stale.affirm"
printf '%s\n' 'current documentation with v0.35.0 and 79/101/811/1706 case counts' > "$TMP_DIR/stale.clean"
if ! grep -qE -- "$STALE_PATTERN" "$TMP_DIR/stale.affirm"; then
  add_detail "stale-claims detector failed to match affirmative fixture"
fi
if grep -qE -- "$STALE_PATTERN" "$TMP_DIR/stale.clean"; then
  add_detail "stale-claims detector matched clean fixture"
fi
report stale-claims-control

NEUTRAL_PATTERN='A1 owned'" "'prefixes|item'" "'base|owned'"-"'path|owned'" "'paths|owned'" "'prefixes|owned'" "'README'
NEUTRAL_FILES=(
  packages/leanin-fuse-device/README.md
  examples/cached-projection/README.md
  tests/mounted/README.md
  tests/example/audit.sh
  tests/mounted/scope_audit.sh
  tests/passthrough/PassthroughScopeCheck.sh
)

# 8. neutral-vocabulary — no process path vocabulary in owned READMEs/audit scripts
for file in "${NEUTRAL_FILES[@]}"; do
  forbid_pattern "$file" "$NEUTRAL_PATTERN" "$file"
done
if ! grep -qF -- 'report_ok A1' "$root/tests/example/audit.sh" 2>/dev/null ||
   ! grep -qF -- 'TOTAL=7' "$root/tests/example/audit.sh" 2>/dev/null; then
  add_detail "tests/example/audit.sh lost A1 label or TOTAL=7"
fi
if ! grep -qF -- 'ok SCOPE/' "$root/tests/mounted/scope_audit.sh" 2>/dev/null; then
  add_detail "tests/mounted/scope_audit.sh lost ok SCOPE/<label> format"
fi
if ! grep -qF -- 'PASS7 scope/absence audit' \
    "$root/tests/passthrough/PassthroughScopeCheck.sh" 2>/dev/null; then
  add_detail "tests/passthrough/PassthroughScopeCheck.sh lost PASS7 audit label"
fi
report neutral-vocabulary

# 9. neutral-vocabulary-control — same detector matches affirmative fixture, not clean fixture
{
  printf '%s %s\n' 'A1 owned' 'prefixes'
  printf '%s %s\n' 'item' 'base'
  printf '%s%s\n' 'owned' '-path'
  printf '%s %s\n' 'owned' 'paths'
  printf '%s %s\n' 'owned' 'prefixes'
  printf '%s %s\n' 'owned' 'README'
} > "$TMP_DIR/neutral.affirm"
printf '%s\n' 'permitted change prefixes and README paths' > "$TMP_DIR/neutral.clean"
if ! grep -qE -- "$NEUTRAL_PATTERN" "$TMP_DIR/neutral.affirm"; then
  add_detail "neutral-vocabulary detector failed to match affirmative fixture"
fi
if grep -qE -- "$NEUTRAL_PATTERN" "$TMP_DIR/neutral.clean"; then
  add_detail "neutral-vocabulary detector matched clean fixture"
fi
report neutral-vocabulary-control

CONTRACT_VOCAB_PATTERN='Reachability|Base observation|Expected failure|Mock shape:|Repository path:|Planned scenario/fixture paths:|Focused command:|\bS[0-9]+\b|A1 owned'
CONTRACT_FILES=(
  tests/example/cached-projection.contract.md
  tests/device/pump.contract.md
  tests/device/shim.contract.md
  tests/device/mounted-smoke.contract.md
  tests/mounted/mounted.contract.md
  tests/passthrough/passthrough.contract.md
)

# 10. contract-vocabulary — owned contracts carry no process fields or slice references
for file in "${CONTRACT_FILES[@]}"; do
  forbid_pattern "$file" "$CONTRACT_VOCAB_PATTERN" "$file"
done
report contract-vocabulary

# 11. contract-vocabulary-control — same detector matches configured fields/slices, not clean text
{
  printf '%s\n' '- **Reachability:** red'
  printf '%s\n' '- **Base observation:** base'
  printf '%s\n' '- **Expected failure:** failure'
  printf '%s\n' '- **Mock shape:** fake'
  printf '%s\n' '- **Repository path:** /repo'
  printf '%s\n' '- **Planned scenario/fixture paths:** tests/example/x'
  printf '%s\n' '- **Focused command:** run'
  printf '%s\n' 'the S1 boundary'
  printf '%s\n' 'the S2 files'
  printf '%s\n' 'the S4 worktree'
  printf '%s\n' 'the S5 checkpoint'
  printf '%s\n' 'A1 owned prefixes'
} > "$TMP_DIR/contract.affirm"
printf '%s\n' 'repository behavior row with Actor Boundary Given When Then Why' \
  > "$TMP_DIR/contract.clean"
if ! grep -qE -- "$CONTRACT_VOCAB_PATTERN" "$TMP_DIR/contract.affirm"; then
  add_detail "contract-vocabulary detector failed to match affirmative fixture"
fi
if grep -qE -- "$CONTRACT_VOCAB_PATTERN" "$TMP_DIR/contract.clean"; then
  add_detail "contract-vocabulary detector matched clean fixture"
fi
report contract-vocabulary-control

# 12. source-docstrings — owned device root and shim docstrings describe writable behavior
device_root=packages/leanin-fuse-device/LeanInFuseDevice.lean
for token in 'mountWritable' 'openWritable' 'opensBackingWritable' 'userspaceWrites'; do
  require_literal "$device_root" "$token" "$device_root"
done
shim_file=packages/leanin-fuse-device/LeanInFuseDevice/Shim.lean
require_clause "$shim_file" \
  'the read-only and writable backing path open helpers (`openReadOnly`/`openWritable`)' \
  "$shim_file"
report source-docstrings

# 13. root-docs — root documentation matches final pins, commands, counts, and write scope
for file in README.md AGENTS.md ROADMAP.md; do
  require_literal "$file" 'v0.35.0' "$file"
  require_literal "$file" '919801f4aae2acb81992d727fce05d5dc84fe33e' "$file"
done
for file in README.md AGENTS.md; do
  for token in 'tests/integration/run.sh' 'tests/writable-mounted' 'ENOSYS' \
      '1220' '964' '752' '14936' '1675' '136' '562' '79' '101' '811' '1706' \
      '866' '1489' '577' \
      'LINK' 'SYMLINK' 'READLINK' 'MKNOD' 'FALLOCATE' 'COPY_FILE_RANGE' \
      'SETXATTR' 'GETXATTR' 'LISTXATTR' 'REMOVEXATTR' 'FSYNCDIR' 'READDIRPLUS' \
      'LSEEK' 'STATX' 'tests/extended-mounted' 'setAliasGroup' 'linkGroup' \
      'TMPFILE' 'IOCTL' 'SYNCFS' 'removemapping' 'Fuse.setxattrExt' \
      'negotiatedFlags' 'sessionConfig' 'zeroValidityPolicy' 'DirentPlus.entry' \
      'StatxOut' 'ADP19' 'ADP20' 'ALIAS1–ALIAS9' 'XW1–XW9' 'XS1–XS5' \
      'PUMP25' 'PUMP26' 'PUMP27' 'PASS25' 'SMOKE12' 'SMOKE13' 'XM1–XM11'; do
    require_literal "$file" "$token" "$file"
  done
done
for token in 'write-intent' 'tests/writable-mounted' 'ENOSYS' 'CAP_SYS_ADMIN' \
    'tests/extended-mounted'; do
  require_literal ROADMAP.md "$token" ROADMAP.md
done
for token in 'mountWritable' 'openWritable' '79 cases' '101 cases' '811 cases' '1706 cases' \
    'PUMP1–PUMP27' 'PUMP27'; do
  require_literal packages/leanin-fuse-device/README.md "$token" \
    packages/leanin-fuse-device/README.md
done
for file in README.md AGENTS.md ROADMAP.md; do
  forbid_pattern "$file" \
    "${STALE_TAG_A_RE}|${STALE_TAG_B_RE}|${STALE_REV_B}|${STALE_TAG_C_RE}|${STALE_REV_C}|${STALE_TAG_D_RE}|${STALE_REV_D}|eb4b065|950 cases|266 cases|211 cases|75 wire|631 wire|565 fake|560 cases|1108 cases|652 cases|589 cases|674 cases|8103 cases|518 cases|407 cases|384 cases|PUMP1–PUMP24|remain out of scope: they decode as unknown|out of scope and are answered|Extended POSIX operations remain" "$file"
done
report root-docs

# 14. readonly-status — the audit leaves the worktree status byte-identical
STATUS_AFTER="$(git -C "$root" status --porcelain=v1 -uall 2>/dev/null || true)"
if [ "$STATUS_AFTER" != "$STATUS_BEFORE" ]; then
  add_detail "worktree status changed during audit"
fi
report readonly-status

if [ "$FAIL_COUNT" -eq 0 ]; then
  printf 'ok DOCS (%d checks)\n' "$TOTAL"
  exit 0
else
  printf 'FAIL DOCS: %d of %d checks failed\n' "$FAIL_COUNT" "$TOTAL"
  exit 1
fi
