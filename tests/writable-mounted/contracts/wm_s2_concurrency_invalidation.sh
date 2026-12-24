#!/usr/bin/env bash
# WM7 contract: concurrent writers, invalidation controls, and missing-fetch error on the
# mounted projection.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s2_concurrency_invalidation.sh
#
# The script invokes `timeout 600 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the concurrency/invalidation/missing-fetch evidence
# lines, main STATS relations, gate completion, and post-exit mount/process cleanup. Any mismatch
# exits nonzero; nothing is skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
escaped_tmpbase="$(printf '%s' "$tmpbase" | sed 's/[][\.^$*+?(){}|]/\\&/g')"

tmp=""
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
  echo "ok wm7: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm7: $*"
  fail=$((fail + 1))
}
check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name=$actual"
  else
    failed "$name: expected $(printf '%q' "$expected"), observed $(printf '%q' "$actual")"
  fi
}
check_regex() {
  local name="$1" regex="$2" value="$3"
  if [[ "$value" =~ $regex ]]; then
    ok "$name=$value"
  else
    failed "$name: value $(printf '%q' "$value") does not match /$regex/"
  fi
}
check_num_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}
check_num_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    ok "$name=$value (>=$min)"
  else
    failed "$name: expected numeric >=$min, observed $(printf '%q' "$value")"
  fi
}

parse_kv_payload() {
  local line="$1" prefix="$2" out_name="$3"
  local -n out="$out_name"
  out=()
  if [[ "$line" != "$prefix"* ]]; then
    return 1
  fi
  local rest="${line#"$prefix"}"
  local -a tokens=()
  read -r -a tokens <<< "$rest"
  if [ "${#tokens[@]}" -eq 0 ]; then
    return 1
  fi
  local token key value
  for token in "${tokens[@]}"; do
    if [[ "$token" =~ ^([A-Za-z0-9_]+)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      if [ -n "${out[$key]+x}" ]; then
        return 1
      fi
      out[$key]="$value"
    else
      return 1
    fi
  done
  return 0
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm7-concurrency-invalidation-contract.XXXXXX")" || {
  echo "FAIL wm7: cannot create temporary directory"
  echo "wm7 concurrency invalidation: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
: > "$out"
: > "$err"

gate_exists=0
if [ -f "$root/tests/writable-mounted/run.sh" ]; then
  ok "tests/writable-mounted/run.sh present at $root/tests/writable-mounted/run.sh"
  gate_exists=1
else
  failed "tests/writable-mounted/run.sh is absent at $root/tests/writable-mounted/run.sh"
fi

gate_dispatched=0
gate_rc=1
if [ "$gate_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/writable-mounted/run.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 600 bash tests/writable-mounted/run.sh > "$out" 2> "$err"
    gate_rc=$?
    gate_dispatched=1
  fi
else
  failed "gate dispatch skipped because tests/writable-mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  if [ "$gate_rc" -eq 0 ]; then
    ok "gate exit status=0"
  else
    failed "gate exit status: expected 0, observed $gate_rc"
    echo "--- tests/writable-mounted/run.sh stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- tests/writable-mounted/run.sh stderr (tail) ---" >&2
    tail -n 120 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

check_exact_line() {
  local name="$1" line="$2"
  local count
  count="$(grep -Fxc -- "$line" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name line count=1"
  else
    failed "$name: expected exactly one line $(printf '%q' "$line"), observed count $count"
  fi
}
check_regex_line() {
  local name="$1" regex="$2"
  local count
  count="$(grep -Ec -- "$regex" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name line count=1"
  else
    failed "$name: expected exactly one line matching /$regex/, observed count $count"
  fi
}

# --- 1. concurrent writers ---------------------------------------------------------------
check_exact_line "concurrent writers" \
  "ok writable-mounted-host: concurrent writers=6 files=6 remote=exact cache=exact no-temp=1"

# --- 2. missing-fetch error --------------------------------------------------------------
check_exact_line "missing fetch error" \
  "ok writable-mounted-host: error op=fetch-missing path=missing-fetch.bin errno=2 fetches-delta=1 fetchFailures-delta=1 cache=absent"

# --- 3. invalidation ---------------------------------------------------------------------
check_exact_line "invalidate" \
  "ok writable-mounted-host: invalidate path=inval.txt cache=removed remote=present model=exact"
check_regex_line "invalidate scope" \
  '^ok writable-mounted-host: invalidate-scope scope=[0-9]+/[0-9]+ cache-tree=removed remote=present model=exact$'

# --- 4. main STATS relations -------------------------------------------------------------
stats_count="$(grep -c '^ok writable-mounted-host: STATS ' "$out" 2>/dev/null || true)"
stats_line="$(grep -m1 '^ok writable-mounted-host: STATS ' "$out" 2>/dev/null || true)"
declare -A stats_kv=()
stats_parsed=0
if [ "$stats_count" = "1" ] && parse_kv_payload "$stats_line" "ok writable-mounted-host: STATS " stats_kv; then
  ok "STATS line parsed"
  stats_parsed=1
else
  failed "STATS line: expected exactly one parseable line, observed count $stats_count"
fi
if [ "$stats_parsed" -eq 1 ]; then
  check_num_ge "STATS controlApplied" "${stats_kv[controlApplied]:-}" 10
  check_num_eq "STATS activeEntries" "${stats_kv[activeEntries]:-}" 0
  check_num_eq "STATS activeHandles" "${stats_kv[activeHandles]:-}" 0
  check_num_ge "STATS fetches" "${stats_kv[fetches]:-}" 1
  check_num_ge "STATS fetchFailures" "${stats_kv[fetchFailures]:-}" 1
  check_num_ge "STATS writeThroughs" "${stats_kv[writeThroughs]:-}" 1
  check_num_eq "STATS writeThroughFailures" "${stats_kv[writeThroughFailures]:-}" 0
  check_num_ge "STATS metadataLoads" "${stats_kv[metadataLoads]:-}" 1
  check_num_ge "STATS metadataPersists" "${stats_kv[metadataPersists]:-}" 1
  check_num_ge "STATS invalidations" "${stats_kv[invalidations]:-}" 1
  check_num_ge "STATS permissionRefusals" "${stats_kv[permissionRefusals]:-}" 1
  check_num_eq "STATS metadataRefusals" "${stats_kv[metadataRefusals]:-}" 1
  check_num_eq "STATS opensBacking" "${stats_kv[opensBacking]:-}" 0
  check_num_eq "STATS readsBacking" "${stats_kv[readsBacking]:-}" 0
  check_num_eq "STATS registerFailures" "${stats_kv[registerFailures]:-}" 0
  check_num_eq "STATS releaseFailures" "${stats_kv[releaseFailures]:-}" 0
fi

# --- 5. gate completion ------------------------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"
fail_out_count="$(grep -c '^FAIL ' "$out" 2>/dev/null || true)"
fail_err_count="$(grep -c '^FAIL ' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL line count" "0" "$fail_out_count"
check_eq "stderr FAIL line count" "0" "$fail_err_count"
if grep -Eq '^(BLOCKED|ERROR) ' "$out" "$err" 2>/dev/null; then
  failed "BLOCKED or ERROR line present in captured gate output"
else
  ok "no BLOCKED or ERROR line in captured gate output"
fi
if grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null; then
  failed "skip marker present in captured gate output"
else
  ok "no skip marker in captured gate output"
fi
if grep -Fq 'ok writable-mounted-host: projection evidence verified' "$out" 2>/dev/null; then
  ok "stdout contains ok writable-mounted-host: projection evidence verified"
else
  failed "stdout lacks ok writable-mounted-host: projection evidence verified"
fi

# --- 6. session report bindings and cleanup ---------------------------------------------
ready_count="$(grep -c '^ok writable-mounted-host: READY ' "$out" 2>/dev/null || true)"
ready_line="$(grep -m1 '^ok writable-mounted-host: READY ' "$out" 2>/dev/null || true)"
declare -A ready_kv=()
ready_parsed=0
if [ "$ready_count" = "1" ] && parse_kv_payload "$ready_line" "ok writable-mounted-host: READY " ready_kv; then
  ok "READY line parsed"
  ready_parsed=1
else
  failed "READY line: expected exactly one parseable line, observed count $ready_count"
fi
ready_mountpoint=""
if [ "$ready_parsed" -eq 1 ]; then
  check_eq "READY mountTool" "fusermount3" "${ready_kv[mountTool]:-}"
  check_regex "READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${ready_kv[mountToolVersion]:-}"
  check_regex "READY protocol" '^7\.[0-9]+$' "${ready_kv[protocol]:-}"
  check_eq "READY maxStackDepth" "1" "${ready_kv[maxStackDepth]:-}"
  check_eq "READY passthrough" "negotiated" "${ready_kv[passthrough]:-}"
  check_eq "READY mode" "writable" "${ready_kv[mode]:-}"
  check_eq "READY pump" "leanin-iosource" "${ready_kv[pump]:-}"
  ready_mountpoint="${ready_kv[mountpoint]:-}"
  if [[ "$ready_mountpoint" =~ ^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\.[^/]+/run/mnt$ ]]; then
    ok "READY mountpoint=$ready_mountpoint"
  else
    failed "READY mountpoint: expected $tmpbase/leanin-fuse-writable-mounted-host.*/run/mnt, observed $(printf '%q' "$ready_mountpoint")"
  fi
fi

done_count="$(grep -c '^ok writable-mounted-host: DONE ' "$out" 2>/dev/null || true)"
done_line="$(grep -m1 '^ok writable-mounted-host: DONE ' "$out" 2>/dev/null || true)"
declare -A done_kv=()
done_parsed=0
if [ "$done_count" = "1" ] && parse_kv_payload "$done_line" "ok writable-mounted-host: DONE " done_kv; then
  ok "DONE line parsed"
  done_parsed=1
else
  failed "DONE line: expected exactly one parseable line, observed count $done_count"
fi
if [ "$done_parsed" -eq 1 ]; then
  check_eq "DONE status" "ok" "${done_kv[status]:-}"
  check_eq "DONE cleanUnmount" "ok" "${done_kv[cleanUnmount]:-}"
  check_eq "DONE mountToolVersion binds READY" "${ready_kv[mountToolVersion]:-}" "${done_kv[mountToolVersion]:-}"
  check_eq "DONE protocol binds READY" "${ready_kv[protocol]:-}" "${done_kv[protocol]:-}"
  check_eq "DONE mountpoint binds READY" "$ready_mountpoint" "${done_kv[mountpoint]:-}"
fi

cu_count="$(grep -c '^ok writable-mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
cu_line="$(grep -m1 '^ok writable-mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
cu_re='^ok writable-mounted-host: clean-unmount mountpoint=(.+) gone=1$'
if [ "$cu_count" = "1" ] && [[ "$cu_line" =~ $cu_re ]]; then
  check_eq "clean-unmount mountpoint binds READY" "$ready_mountpoint" "${BASH_REMATCH[1]}"
else
  failed "clean-unmount line: expected exactly one parseable line, observed count $cu_count"
fi

fault_cu_count="$(grep -c '^ok writable-mounted-host-faults: clean-unmount ' "$out" 2>/dev/null || true)"
if [ "$fault_cu_count" = "1" ] && grep -Eq '^ok writable-mounted-host-faults: clean-unmount mountpoint=.+ gone=1$' "$out" 2>/dev/null; then
  ok "fault session clean-unmount line count=1"
else
  failed "fault session clean-unmount: expected exactly one gone=1 line, observed count $fault_cu_count"
fi

if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi
if [ -n "$ready_mountpoint" ] && [ -e "$ready_mountpoint" ]; then
  failed "temporary mountpoint path still exists: $ready_mountpoint"
else
  ok "temporary mountpoint path removed"
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]]; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "wm7 concurrency invalidation: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
