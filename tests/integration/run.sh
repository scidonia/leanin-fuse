#!/usr/bin/env bash
# Combined integration verification runner.
#
# Usage: tests/integration/run.sh
#
# Re-executes itself through `nix develop "path:<worktree>"` when `lake` is not on PATH. It builds
# and runs the deterministic `leanin-fuse-integration-check` executable for groups IN1-IN4, then
# runs the static pin census (IN5) and documentation/counts/audit phase (IN6). It never modifies
# the worktree and keeps temporary files under a mktemp directory outside the repository.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

if ! command -v lake >/dev/null 2>&1; then
  if command -v nix >/dev/null 2>&1; then
    exec nix develop "path:$root" -c bash "$script_dir/run.sh" "$@"
  fi
  echo "FAIL tests/integration/run.sh: lake is unavailable and nix is unavailable" >&2
  exit 1
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-integration.XXXXXX")" || {
  echo "FAIL tests/integration/run.sh: mktemp failed" >&2
  exit 1
}
cleanup() {
  rm -rf "$tmp"
}
trap cleanup EXIT

failed=0
pkg="$root/packages/leanin-fuse-device"

# --- Lean deterministic integration check (IN1-IN4) ------------------------------------------

lean_log="$tmp/lean-check.log"
lean_rc=0
(cd "$pkg" && lake build leanin-fuse-integration-check \
  && lake exe leanin-fuse-integration-check) >"$lean_log" 2>&1 || lean_rc=$?
cat "$lean_log"
lean_detail=""
if [ "$lean_rc" -ne 0 ]; then
  lean_detail="leanin-fuse-integration-check exited $lean_rc"
fi
if grep -qE '^FAIL ' "$lean_log"; then
  lean_detail="${lean_detail:+$lean_detail; }$(grep -m 1 -E '^FAIL ' "$lean_log")"
fi
for n in 1 2 3 4; do
  if ! grep -qE "^ok   IN${n} \([0-9]+ cases\)$" "$lean_log"; then
    lean_detail="${lean_detail:+$lean_detail; }missing ok IN${n} group line"
  fi
done
if [ -z "$lean_detail" ]; then
  echo "ok leanin-fuse-integration-check"
else
  echo "FAIL leanin-fuse-integration-check: $lean_detail"
  failed=1
fi

# --- Shared static helpers -------------------------------------------------------------------

STALE_TAG_OLD='v0.34.''0'
STALE_REV_OLD='49e73f''d50da0d53ab2f9dbf07b659b24ef84397d'
STALE_TAG_PREV='v0.34.''2'
STALE_REV_PREV='10af664''b9d93b25d63bb23b7f5d16472c01a5964'
STALE_TAG_OLD_RE="${STALE_TAG_OLD//./\\.}"
STALE_TAG_PREV_RE="${STALE_TAG_PREV//./\\.}"
STALE_PIN_PATTERN="v0\\.32\\.1|69a9c3a6415751ff5d0b8751c2cfabe79671caa0|v0\\.31\\.0|3eac1a15a77ece901ddb66cbfc07e9f195114cba|${STALE_TAG_OLD_RE}|${STALE_REV_OLD}|${STALE_TAG_PREV_RE}|${STALE_REV_PREV}"
PIN_TAG='v0.35.0'
PIN_REV='919801f4aae2acb81992d727fce05d5dc84fe33e'
REQUIRE_LINE='require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"'

stale_pin_matches() {
  local file="$1"
  if [ "$file" = "ROADMAP.md" ]; then
    awk '
      /^## 12\./ { in12 = 1; inblock = 0; next }
      !in12 { print; next }
      inblock && /^```/ { inblock = 0; next }
      inblock { next }
      /^```/ { inblock = 1; next }
      /^## / { in12 = 0; print; next }
      { print }
    ' "$root/ROADMAP.md" | grep -nE -- "$STALE_PIN_PATTERN" | head -n 1 || true
  else
    grep -nE -- "$STALE_PIN_PATTERN" "$root/$file" 2>/dev/null | head -n 1 || true
  fi
}

in5_pass=0
in5_fail=0
in5_report() {
  local label="$1" detail="$2"
  if [ -z "$detail" ]; then
    echo "ok IN5/$label"
    in5_pass=$((in5_pass + 1))
  else
    echo "FAIL IN5/$label: $detail"
    in5_fail=$((in5_fail + 1))
  fi
}

# IN5/1: all nine LeanIn-dependent directories exist and pin v0.35.0.
in5_detail=""
leanin_dirs=(
  packages/leanin-fuse
  packages/leanin-fuse-device
  examples/cached-projection
  examples/writable-projection
  examples/dynamic-projection
  tests/dynamic
  tests/mounted
  tests/writable-mounted
  tests/extended-mounted
)
for dir in "${leanin_dirs[@]}"; do
  lakefile="$root/$dir/lakefile.lean"
  manifest="$root/$dir/lake-manifest.json"
  if [ ! -f "$lakefile" ]; then
    in5_detail="${in5_detail:+$in5_detail; }$dir missing lakefile.lean"
    continue
  fi
  if [ ! -f "$manifest" ]; then
    in5_detail="${in5_detail:+$in5_detail; }$dir missing lake-manifest.json"
    continue
  fi
  grep -qxF -- "$REQUIRE_LINE" "$lakefile" \
    || in5_detail="${in5_detail:+$in5_detail; }$dir lakefile missing exact v0.35.0 require line"
  grep -qF -- "\"rev\": \"$PIN_REV\"" "$manifest" \
    || in5_detail="${in5_detail:+$in5_detail; }$dir manifest missing rev $PIN_REV"
  grep -qF -- "\"inputRev\": \"$PIN_TAG\"" "$manifest" \
    || in5_detail="${in5_detail:+$in5_detail; }$dir manifest missing inputRev $PIN_TAG"
done
in5_report manifests-exist-and-pin-v0.35.0 "$in5_detail"

# IN5/2: no stale pin tag or revision in pins, contracts, or owned documentation.
in5_detail=""
stale_files=()
for dir in "${leanin_dirs[@]}"; do
  stale_files+=("$dir/lakefile.lean" "$dir/lake-manifest.json")
done
while IFS= read -r file; do
  [ -n "$file" ] && stale_files+=("$file")
done < <(git -C "$root" ls-files '*.md')
for file in "${stale_files[@]}"; do
  [ -f "$root/$file" ] || continue
  matches="$(stale_pin_matches "$file")"
  if [ -n "$matches" ]; then
    in5_detail="${in5_detail:+$in5_detail; }$file contains stale pin: $matches"
  fi
done
in5_report no-stale-pin-in-pins-audits-contracts-docs "$in5_detail"

# IN5/3: owned audit pin assertions target v0.35.0 and its revision.
in5_detail=""
audit_pin_files=(
  tests/device/docs_audit.sh
  tests/example/audit.sh
  tests/writable-example/audit.sh
  tests/dynamic-example/audit.sh
  tests/writable-mounted/scope_audit.sh
  tests/extended-mounted/scope_audit.sh
)
for file in "${audit_pin_files[@]}"; do
  [ -f "$root/$file" ] || { in5_detail="${in5_detail:+$in5_detail; }$file missing"; continue; }
  grep -qF -- "$PIN_TAG" "$root/$file" \
    || in5_detail="${in5_detail:+$in5_detail; }$file missing $PIN_TAG pin assertion"
  grep -qF -- "$PIN_REV" "$root/$file" \
    || in5_detail="${in5_detail:+$in5_detail; }$file missing $PIN_REV pin assertion"
  if old="$(grep -nE '@ "v0\.32\.1"|"inputRev": "v0\.32\.1"|"rev": "69a9c3a6415751ff5d0b8751c2cfabe79671caa0"|${STALE_TAG_OLD_RE}|${STALE_REV_OLD}|${STALE_TAG_PREV_RE}|${STALE_REV_PREV}' "$root/$file" 2>/dev/null | head -n 1)" \
      && [ -n "$old" ]; then
    in5_detail="${in5_detail:+$in5_detail; }$file keeps old pin assertion: $old"
  fi
done
in5_report audit-pin-assertions-target-v0.35.0 "$in5_detail"

# IN5/4: the stale-pin detector matches an affirmative fixture and not a clean one.
in5_detail=""
printf '%s\n' 'v0.32.1' \
  '69a9c3a6415751ff5d0b8751c2cfabe79671caa0' \
  'v0.31.0' \
  '3eac1a15a77ece901ddb66cbfc07e9f195114cba' \
  "$STALE_TAG_OLD" \
  "$STALE_REV_OLD" \
  "$STALE_TAG_PREV" \
  "$STALE_REV_PREV" > "$tmp/stale.affirm"
printf '%s\n' "clean pin $PIN_TAG $PIN_REV" > "$tmp/stale.clean"
if ! grep -qE -- "$STALE_PIN_PATTERN" "$tmp/stale.affirm"; then
  in5_detail="${in5_detail:+$in5_detail; }detector failed to match affirmative stale-pin fixture"
fi
if grep -qE -- "$STALE_PIN_PATTERN" "$tmp/stale.clean"; then
  in5_detail="${in5_detail:+$in5_detail; }detector matched clean v0.35.0 fixture"
fi
in5_report stale-pin-detector-affirmative-control "$in5_detail"

# IN5/5: final tracked tree carries zero stale pin tags/revisions outside detector shell scripts.
in5_detail=""
while IFS= read -r file; do
  [ -n "$file" ] || continue
  case "$file" in
    *.sh) continue ;;
  esac
  [ -f "$root/$file" ] || continue
  matches="$(stale_pin_matches "$file")"
  if [ -n "$matches" ]; then
    in5_detail="${in5_detail:+$in5_detail; }$file contains stale pin: $matches"
    break
  fi
done < <(git -C "$root" ls-files)
in5_report final-tree-zero-stale-pins "$in5_detail"

if [ "$in5_fail" -eq 0 ]; then
  echo "ok IN5 ($in5_pass checks)"
else
  echo "FAIL IN5 ($in5_fail of $((in5_pass + in5_fail)) checks failed)"
  failed=1
fi

# --- IN6: documentation, counts, commands, and owned static audits ---------------------------

in6_pass=0
in6_fail=0
in6_other_failed=0
in6_report() {
  local label="$1" detail="$2"
  if [ -z "$detail" ]; then
    echo "ok IN6/$label"
    in6_pass=$((in6_pass + 1))
  else
    echo "FAIL IN6/$label: $detail"
    in6_fail=$((in6_fail + 1))
    in6_other_failed=1
  fi
}

owned_docs=(
  README.md
  AGENTS.md
  ROADMAP.md
  packages/leanin-fuse-device/README.md
  examples/cached-projection/README.md
  examples/writable-projection/README.md
  examples/dynamic-projection/README.md
  tests/mounted/README.md
  tests/writable-mounted/README.md
  tests/dynamic/README.md
  tests/extended-mounted/README.md
)

READONLY_PATTERN='This remains a read-only filesystem; no write-support path is included\.|\(read-only; no write support\)|includes no write-support path'
STALE_COUNT_PATTERN='all checks passed \(50 cases\)|all contract checks passed \(56 cases\)|all contract checks passed \(208 cases\)|all contract checks passed \(57 cases\)|all contract checks passed \(345 cases\)|all contract checks passed \(666 cases\)|950 cases|560 cases|1108 cases|384 cases|652 wire|589 cases|674 cases|8103 cases|518 cases|407 cases|PUMP1–PUMP24|all checks passed \(560 cases\)|all contract checks passed \(560 cases\)|all contract checks passed \(1108 cases\)'
DOCS_FORBIDDEN_PATTERN="${READONLY_PATTERN}|${STALE_COUNT_PATTERN}"

# IN6/1: owned static audits pass with no FAIL line.
audit_scripts=(
  tests/device/docs_audit.sh
  tests/example/audit.sh
  tests/writable-example/audit.sh
  tests/dynamic-example/audit.sh
  tests/passthrough/PassthroughScopeCheck.sh
  tests/mounted/scope_audit.sh
  tests/writable-mounted/scope_audit.sh
  tests/extended-mounted/scope_audit.sh
)
in6_detail=""
audits_ok=1
declare -A audit_status=()
for script in "${audit_scripts[@]}"; do
  log="$tmp/$(basename "$script").log"
  rc=0
  if [ ! -f "$root/$script" ]; then
    audit_status["$script"]=127
    audits_ok=0
    in6_detail="${in6_detail:+$in6_detail; }$script missing"
    continue
  fi
  bash "$root/$script" >"$log" 2>&1 || rc=$?
  audit_status["$script"]=$rc
  if [ "$rc" -ne 0 ]; then
    audits_ok=0
    first="$(grep -m 1 -E '^FAIL ' "$log" 2>/dev/null || true)"
    in6_detail="${in6_detail:+$in6_detail; }$script exited $rc${first:+ ($first)}"
  elif grep -qE '^FAIL ' "$log"; then
    audits_ok=0
    first="$(grep -m 1 -E '^FAIL ' "$log")"
    in6_detail="${in6_detail:+$in6_detail; }$script printed $first"
  fi
done
in6_report owned-static-audits-pass "$in6_detail"

# IN6/2: root docs name both dynamic and write-support surfaces.
in6_detail=""
for file in README.md AGENTS.md ROADMAP.md; do
  [ -f "$root/$file" ] || { in6_detail="${in6_detail:+$in6_detail; }$file missing"; continue; }
  grep -qE 'examples/dynamic-projection|tests/dynamic|Fuse\.Provider' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing dynamic surface"
  grep -qF -- 'examples/writable-projection' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing examples/writable-projection"
  grep -qF -- 'tests/writable-mounted' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing tests/writable-mounted"
  grep -qE 'mountWritable|openWritable|write-intent|WRITE' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing writable operation claim"
  grep -qF -- 'tests/extended-mounted' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing tests/extended-mounted"
  grep -qE 'setAliasGroup|extended[ -]operation' "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing extended operation claim"
done
in6_report combined-docs-name-dynamic-and-writable-surfaces "$in6_detail"

# IN6/3: no contradictory read-only or status claim in owned docs.
in6_detail=""
for file in "${owned_docs[@]}"; do
  [ -f "$root/$file" ] || continue
  tr '\n' ' ' < "$root/$file" | tr -s '[:space:]' ' ' > "$tmp/doc.norm"
  if grep -qE -- "$READONLY_PATTERN" "$tmp/doc.norm"; then
    in6_detail="${in6_detail:+$in6_detail; }$file carries a contradictory read-only claim"
  fi
done
in6_report no-contradictory-read-only-or-duplicate-status-claim "$in6_detail"

# IN6/4: pin tag and revision are stated in README, AGENTS, and ROADMAP.
in6_detail=""
for file in README.md AGENTS.md ROADMAP.md; do
  [ -f "$root/$file" ] || { in6_detail="${in6_detail:+$in6_detail; }$file missing"; continue; }
  grep -qF -- "$PIN_TAG" "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing $PIN_TAG"
  grep -qF -- "$PIN_REV" "$root/$file" \
    || in6_detail="${in6_detail:+$in6_detail; }$file missing $PIN_REV"
  old="$(stale_pin_matches "$file")"
  if [ -n "$old" ]; then
    in6_detail="${in6_detail:+$in6_detail; }$file contains stale pin: $old"
  fi
done
in6_report pin-and-rev-stated-in-readme-agents-roadmap "$in6_detail"

# IN6/5: integration and combined commands are documented in README and AGENTS.
in6_detail=""
for file in README.md AGENTS.md; do
  for cmd in tests/integration/run.sh tests/device/run.sh tests/passthrough/run.sh \
      tests/mounted/run.sh tests/writable-mounted/run.sh tests/dynamic/run.sh \
      tests/extended-mounted/run.sh; do
    grep -qF -- "$cmd" "$root/$file" \
      || in6_detail="${in6_detail:+$in6_detail; }$file missing command $cmd"
  done
done
in6_report integration-and-combined-commands-documented "$in6_detail"

# IN6/6: owned count/claim assertions agree; no stale count tokens in owned docs/contracts.
in6_detail=""
for script in tests/device/docs_audit.sh tests/example/audit.sh \
    tests/writable-example/audit.sh tests/dynamic-example/audit.sh \
    tests/mounted/scope_audit.sh tests/writable-mounted/scope_audit.sh \
    tests/extended-mounted/scope_audit.sh; do
  [ "${audit_status["$script"]:-1}" -eq 0 ] \
    || in6_detail="${in6_detail:+$in6_detail; }$script did not pass"
done
count_files=(
  README.md
  AGENTS.md
  ROADMAP.md
  packages/leanin-fuse-device/README.md
  examples/cached-projection/README.md
  examples/writable-projection/README.md
  tests/mounted/README.md
  tests/writable-mounted/README.md
  tests/extended-mounted/README.md
  tests/device/mounted-smoke.contract.md
  tests/passthrough/passthrough.contract.md
)
for file in "${count_files[@]}"; do
  [ -f "$root/$file" ] || continue
  tr '\n' ' ' < "$root/$file" | tr -s '[:space:]' ' ' > "$tmp/count.norm"
  if grep -qE -- "$STALE_COUNT_PATTERN" "$tmp/count.norm"; then
    in6_detail="${in6_detail:+$in6_detail; }$file contains stale count claim"
  fi
done
if ! grep -qF -- 'ok DOCS (14 checks)' "$tmp/docs_audit.sh.log" 2>/dev/null; then
  in6_detail="${in6_detail:+$in6_detail; }docs audit did not report ok DOCS (14 checks)"
fi
in6_report contract-counts-match-final-checks "$in6_detail"

# IN6/7: the docs detector matches an affirmative stale fixture and not a clean one.
in6_detail=""
{
  printf '%s\n' 'This remains a read-only filesystem; no write-support path is included.'
  printf '%s\n' '(read-only; no write support)'
  printf '%s\n' 'includes no write-support path'
  printf '%s\n' 'all contract checks passed (666 cases)'
  printf '%s\n' 'all checks passed (50 cases)'
  printf '%s\n' '560 cases'
  printf '%s\n' '1108 cases'
  printf '%s\n' 'PUMP1–PUMP24'
  printf '%s\n' 'all checks passed (560 cases)'
  printf '%s\n' 'all contract checks passed (560 cases)'
  printf '%s\n' 'all contract checks passed (1108 cases)'
} | tr '\n' ' ' > "$tmp/docs.affirm"
tr '\n' ' ' <<EOF > "$tmp/docs.clean"
combined dynamic and writable tree with v0.35.0 and current counts
EOF
if ! grep -qE -- "$DOCS_FORBIDDEN_PATTERN" "$tmp/docs.affirm"; then
  in6_detail="${in6_detail:+$in6_detail; }detector failed to match affirmative stale-doc fixture"
fi
if grep -qE -- "$DOCS_FORBIDDEN_PATTERN" "$tmp/docs.clean"; then
  in6_detail="${in6_detail:+$in6_detail; }detector matched clean combined-doc fixture"
fi
in6_report docs-detector-affirmative-control "$in6_detail"

# IN6/8: final-tree documentation is consistent overall.
if [ "$in6_other_failed" -eq 0 ] && [ "$audits_ok" -eq 1 ]; then
  in6_report final-tree-docs-consistent ""
else
  in6_report final-tree-docs-consistent "earlier documentation/audit checks failed"
fi

if [ "$in6_fail" -eq 0 ]; then
  echo "ok IN6 ($in6_pass checks)"
else
  echo "FAIL IN6 ($in6_fail of $((in6_pass + in6_fail)) checks failed)"
  failed=1
fi

if [ "$failed" -eq 0 ]; then
  exit 0
fi
exit 1
