#!/usr/bin/env bash
# Read-only whole-tree stale-entry and stale-claim census for the mounted server packages.
#
# Usage:
#   bash tests/mounted/stale_api_census.sh
#
# Environment overrides:
#   LEANIN_FUSE_CENSUS_ROOT  tree to scan (default: repository root containing this script)
#   LEANIN_FUSE_CENSUS_BASE  base revision for the affirmative base observation (default: 09ad16e)
#
# The script scans the whole tree (excluding .git, .lake, and build artifacts), requires zero
# matches for removed mount/source/descriptor/pump/adapter entry points and stale documentation
# count/range claims in tests/mounted/, tests/writable-mounted/, tests/extended-mounted/, and
# tests/dynamic/, reports outside matches against a narrow approved-context allowlist, checks
# explicit-runtime anchors in all six server files, and verifies the tree was left unchanged.
# Temporary fixtures live under a mktemp directory outside the tree and are removed on exit.
# Every removed identifier and stale claim is assembled from runtime string pieces so this file
# stays clear of the tokens it detects.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_CENSUS_ROOT:-$(cd "$script_dir/../.." && pwd)}"
base="${LEANIN_FUSE_CENSUS_BASE:-09ad16e}"

if [ ! -d "$root" ]; then
  echo "FAIL CENSUS/root: census root is not a directory: $root"
  exit 1
fi
root="$(cd "$root" && pwd)"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-census.XXXXXX")" || {
  echo "FAIL CENSUS/setup: mktemp failed"
  exit 1
}
cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass=0
fail=0
ok() {
  echo "ok CENSUS/$1"
  pass=$((pass + 1))
}
bad() {
  echo "FAIL CENSUS/$1: $2"
  fail=$((fail + 1))
}
first_hits() {
  printf '%s\n' "$1" | head -n 3 | tr '\n' ';'
}
dot_re() {
  printf '%s' "$1" | sed 's/\./\\./g'
}
boundary_re() {
  local escaped
  escaped="$(dot_re "$1")"
  printf '%s([^A-Za-z0-9_]|$)' "$escaped"
}

is_git=0
status_before=""
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  is_git=1
  status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"
fi

# Removed entry-point identifiers and stale claims, assembled at runtime.
old_device_mounted="Device.""run""Mounted"
old_device_sources="Device.""run""Sources"
old_device_descriptors="Device.""run""Descriptors"
old_pump_run="Pump.""run"
old_adapter_run="Adapter.""run"
old_count_token="75""7"
range_start="PUMP1"
range_end="PUMP26"
dash_en=$'\u2013'

# Current explicit-runtime anchors, assembled at runtime.
new_device_mounted="Device.""run""MountedAsync"
new_device_sources="Device.""run""SourcesAsync"
new_device_descriptors="Device.""run""DescriptorsAsync"
new_pump_run="Pump.""run""Async"
new_pump_blocking="Pump.""run""Blocking"
new_adapter_run="Adapter.""run""Async"
new_device_mount_options="Device.""MountOptions"
control_executor_token="Control.""Executor"
start_carriers_token="start""Carriers"

det_labels=(
  old-entry-device-mounted
  old-entry-device-sources
  old-entry-device-descriptors
  old-entry-pump-run
  old-entry-adapter-run
  old-count-claim
  old-pump-range-claim
)
det_patterns=(
  "$(boundary_re "$old_device_mounted")"
  "$(boundary_re "$old_device_sources")"
  "$(boundary_re "$old_device_descriptors")"
  "$(boundary_re "$old_pump_run")"
  "$(boundary_re "$old_adapter_run")"
  "$(printf '(^|[^A-Za-z0-9_])%s([^A-Za-z0-9_]|$)' "$old_count_token")"
  "$(printf '(^|[^A-Za-z0-9_])(%s%s%s|%s-%s)([^A-Za-z0-9_]|$)' \
    "$range_start" "$dash_en" "$range_end" "$range_start" "$range_end")"
)
det_affirm=(
  "$old_device_mounted mounted stop config handler hooks"
  "$old_device_sources config"
  "$old_device_descriptors 3 4"
  "$old_pump_run pump"
  "$old_adapter_run adapter"
  "$old_count_token cases"
  "${range_start}${dash_en}${range_end} and ${range_start}-${range_end}"
)

clean_fixture="$tmp/clean-fixture.txt"
{
  printf '%s\n' "${new_device_mounted} options stop config handler hooks"
  printf '%s\n' "${new_device_sources} config"
  printf '%s\n' "${new_device_descriptors} 3 4"
  printf '%s\n' "$new_pump_run"
  printf '%s\n' "${new_pump_blocking} pool hooks action"
  printf '%s\n' "$new_adapter_run"
  printf '%s\n' "${old_count_token%?} items"
  printf '%s\n' "${old_count_token}0 cases"
  printf '%s\n' "${range_start}${dash_en}PUMP27"
} > "$clean_fixture"

for i in "${!det_labels[@]}"; do
  label="${det_labels[$i]}"
  pattern="${det_patterns[$i]}"
  affirm="$tmp/$label-affirm.txt"
  printf '%s\n' "${det_affirm[$i]}" > "$affirm"
  if grep -Eq -- "$pattern" "$affirm"; then
    ok "control-positive-$label"
  else
    bad "control-positive-$label" "detector did not match its affirmative fixture"
  fi
  if grep -Eq -- "$pattern" "$clean_fixture"; then
    bad "control-negative-$label" "detector matched the clean fixture"
  else
    ok "control-negative-$label"
  fi
done

# Affirmative base observation: on a git worktree observe the nominated base revision directly;
# on an archive without .git check the assembled base-style affirmative fixture.
if [ "$is_git" -eq 1 ]; then
  if git -C "$root" cat-file -e "${base}^{commit}" 2>/dev/null; then
    combined_entry_pattern="$(printf '%s|%s|%s|%s|%s' \
      "$(boundary_re "$old_device_mounted")" \
      "$(boundary_re "$old_device_sources")" \
      "$(boundary_re "$old_device_descriptors")" \
      "$(boundary_re "$old_pump_run")" \
      "$(boundary_re "$old_adapter_run")")"
    base_hits="$(git -C "$root" grep -nE -e "$combined_entry_pattern" "$base" -- \
      tests/mounted tests/writable-mounted tests/extended-mounted tests/dynamic 2>/dev/null || true)"
    if [ -n "$base_hits" ]; then
      ok "base-removed-entries-present"
    else
      bad "base-removed-entries-present" "base $base has no removed entry-point matches in the scanned paths"
    fi
  else
    bad "base-removed-entries-present" "base revision $base is not reachable in $root"
  fi
else
  base_fixture="$tmp/base-fixture.txt"
  {
    printf '%s\n' "$old_device_mounted mounted stop config handler hooks"
    printf '%s\n' "$old_device_sources config"
    printf '%s\n' "$old_device_descriptors 3 4"
    printf '%s\n' "$old_pump_run pump"
    printf '%s\n' "$old_adapter_run adapter"
  } > "$base_fixture"
  base_present=1
  for pattern in \
    "$(boundary_re "$old_device_mounted")" \
    "$(boundary_re "$old_device_sources")" \
    "$(boundary_re "$old_device_descriptors")" \
    "$(boundary_re "$old_pump_run")" \
    "$(boundary_re "$old_adapter_run")"; do
    if ! grep -Eq -- "$pattern" "$base_fixture"; then
      base_present=0
    fi
  done
  if [ "$base_present" -eq 1 ]; then
    ok "base-removed-entries-present"
  else
    bad "base-removed-entries-present" "base-style affirmative fixture did not match every entry detector"
  fi
fi

# Whole-tree scan excluding repository and build artifacts.
find "$root" \( -name .git -o -name .lake -o -name build \) -prune -o -type f -print0 \
  > "$tmp/files.nul" 2>/dev/null

is_scanned_path() {
  case "$1" in
    tests/mounted/*|tests/writable-mounted/*|tests/extended-mounted/*|tests/dynamic/*)
      return 0 ;;
    *) return 1 ;;
  esac
}

# Approved outside-context matches by path and detector label:
# - ROADMAP.md: historical record entries naming the removed entries
# - packages/leanin-fuse-device/README.md: documentation of the removal
# - tests/passthrough/PassthroughScopeCheck.sh: affirmative and negative detector fixtures
# - tests/passthrough/passthrough.contract.md: contract prose naming the removed entry
approved_outside_hit() {
  local path="$1" label="$2"
  case "$path:$label" in
    ROADMAP.md:old-entry-device-mounted|\
    ROADMAP.md:old-entry-device-sources|\
    ROADMAP.md:old-entry-device-descriptors|\
    ROADMAP.md:old-entry-pump-run|\
    ROADMAP.md:old-entry-adapter-run|\
    packages/leanin-fuse-device/README.md:old-entry-device-mounted|\
    tests/passthrough/PassthroughScopeCheck.sh:old-entry-device-mounted|\
    tests/passthrough/passthrough.contract.md:old-entry-device-mounted)
      return 0 ;;
    *) return 1 ;;
  esac
}

outside_report=""
outside_bad=""
allowed_count=0
for i in "${!det_labels[@]}"; do
  label="${det_labels[$i]}"
  pattern="${det_patterns[$i]}"
  matches="$(xargs -0 -r grep -HInE -- "$pattern" < "$tmp/files.nul" 2>/dev/null || true)"
  r2_hits_here=""
  if [ -n "$matches" ]; then
    while IFS= read -r hit; do
      [ -n "$hit" ] || continue
      rel="${hit#"$root"/}"
      path="${rel%%:*}"
      if is_scanned_path "$path"; then
        r2_hits_here="${r2_hits_here}${r2_hits_here:+$'\n'}${rel}"
      else
        outside_report="${outside_report}${outside_report:+$'\n'}${label}: ${rel}"
        if approved_outside_hit "$path" "$label"; then
          allowed_count=$((allowed_count + 1))
        else
          outside_bad="${outside_bad}${outside_bad:+$'\n'}${label}: ${rel}"
        fi
      fi
    done <<< "$matches"
  fi
  if [ -z "$r2_hits_here" ]; then
    ok "server-paths-zero-$label"
  else
    bad "server-paths-zero-$label" "$(first_hits "$r2_hits_here")"
  fi
done

if [ -n "$outside_report" ]; then
  while IFS= read -r row; do
    [ -n "$row" ] && echo "CENSUS/outside-hit: $row"
  done <<< "$outside_report"
fi
if [ -z "$outside_bad" ]; then
  ok "outside-allowlist"
else
  bad "outside-allowlist" "$(first_hits "$outside_bad")"
fi

# New explicit-runtime anchors across all six server files.
anchor_labels=(
  withCarrierLoop
  runtime-run-on
  runtime-io-stop
  device-run-mounted-async
  device-mount-options
  stop-install-signal-handlers
)
anchor_patterns=(
  'withCarrierLoop'
  'LeanIn\.Runtime\.runOn'
  'LeanIn\.Runtime\.Io\.stop'
  "$(dot_re "$new_device_mounted")"
  "$(dot_re "$new_device_mount_options")"
  'stop\.installSignalHandlers'
)
server_specs=(
  "mounted|tests/mounted/MountedProjection/Server.lean"
  "writable-projection|tests/writable-mounted/WritableMounted/ProjectionServer.lean"
  "writable-passthrough|tests/writable-mounted/WritableMounted/PassthroughServer.lean"
  "extended-projection|tests/extended-mounted/ExtendedMounted/ProjectionServer.lean"
  "extended-passthrough|tests/extended-mounted/ExtendedMounted/PassthroughServer.lean"
  "dynamic|tests/dynamic/DynamicMounted/Server.lean"
)
for spec in "${server_specs[@]}"; do
  name="${spec%%|*}"
  relpath="${spec#*|}"
  file="$root/$relpath"
  if [ ! -f "$file" ]; then
    bad "anchors-$name" "missing server file $relpath"
    continue
  fi
  detail=""
  exec_count="$(grep -Ec -- 'LeanIn\.Sched\.Executor\.new' "$file" 2>/dev/null || true)"
  if [ "${exec_count:-0}" != "1" ]; then
    detail="${detail}${detail:+; }entry executor count=${exec_count:-0}"
  fi
  for j in "${!anchor_labels[@]}"; do
    if ! grep -Eq -- "${anchor_patterns[$j]}" "$file"; then
      detail="${detail}${detail:+; }missing ${anchor_labels[$j]}"
    fi
  done
  run_line="$(grep -nE -- "$(dot_re "$new_device_mounted")" "$file" 2>/dev/null | tail -n1 | cut -d: -f1)"
  if [[ "${run_line:-}" =~ ^[0-9]+$ ]]; then
    post_run="$(tail -n +"$((run_line + 1))" "$file" 2>/dev/null | grep -En -- 'stop\.close' || true)"
    if [ -n "$post_run" ]; then
      detail="${detail}${detail:+; }post-run stop close present"
    fi
  else
    detail="${detail}${detail:+; }missing device async entry"
  fi
  if [ -z "$detail" ]; then
    ok "anchors-$name"
  else
    bad "anchors-$name" "$detail"
  fi
done

# No extra control executor, carrier start, or extra carrier set in any server file.
no_extra_detail=""
for spec in "${server_specs[@]}"; do
  relpath="${spec#*|}"
  file="$root/$relpath"
  [ -f "$file" ] || continue
  for pattern in \
    "$(dot_re "$control_executor_token")" \
    "$start_carriers_token" \
    'Runtime\.Carriers' \
    'runCarriersWait'; do
    if grep -Eq -- "$pattern" "$file" 2>/dev/null; then
      no_extra_detail="${no_extra_detail}${no_extra_detail:+; }${relpath}"
    fi
  done
done
if [ -z "$no_extra_detail" ]; then
  ok "no-extra-runtime"
else
  bad "no-extra-runtime" "$no_extra_detail"
fi

# Read-only invariant.
if [ "$is_git" -eq 1 ]; then
  status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"
  if [ "$status_before" = "$status_after" ]; then
    ok "readonly-git-status-unchanged"
  else
    bad "readonly-git-status-unchanged" "git status changed during census"
  fi
else
  ok "readonly-archive-root"
fi

total=$((pass + fail))
if [ "$fail" -eq 0 ]; then
  echo "ok CENSUS ($total checks)"
  exit 0
fi
echo "FAIL CENSUS ($total checks, $fail failed)"
exit 1
