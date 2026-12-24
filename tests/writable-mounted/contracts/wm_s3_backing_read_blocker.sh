#!/usr/bin/env bash
# WM9 contract: backing read-open cache miss, exact nonterminal EPERM blocker, rollback, and
# clean backing session.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s3_backing_read_blocker.sh
#
# The script invokes `timeout 600 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the backing-session READY, blocked read-open, STATS,
# DONE/clean-unmount evidence, gate completion, and post-exit mount/process/tree cleanup. Any
# mismatch exits nonzero; nothing is skipped.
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
  echo "ok wm9: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm9: $*"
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
check_bit32() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( (10#$value & 32) != 0 )); then
    ok "$name=$value (flags2 & 32 != 0)"
  else
    failed "$name: expected numeric with bit 32 set, observed $(printf '%q' "$value")"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm9-backing-read-blocker-contract.XXXXXX")" || {
  echo "FAIL wm9: cannot create temporary directory"
  echo "wm9 backing read blocker: 0 passed, 1 failed, 1 total"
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
    tail -n 120 "$out" >&2 || true
    echo "--- tests/writable-mounted/run.sh stderr (tail) ---" >&2
    tail -n 160 "$err" >&2 || true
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

# --- 1. gate completion -------------------------------------------------------------------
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
if grep -Eq '^ERROR ' "$out" "$err" 2>/dev/null; then
  failed "ERROR line present in captured gate output"
else
  ok "no ERROR line in captured gate output"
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

# --- 2. backing READY ---------------------------------------------------------------------
bready_count="$(grep -c '^ok writable-mounted-host-backing: READY ' "$out" 2>/dev/null || true)"
bready_line="$(grep -m1 '^ok writable-mounted-host-backing: READY ' "$out" 2>/dev/null || true)"
declare -A bready_kv=()
bready_parsed=0
if [ "$bready_count" = "1" ] && parse_kv_payload "$bready_line" "ok writable-mounted-host-backing: READY " bready_kv; then
  ok "backing READY line parsed"
  bready_parsed=1
else
  failed "backing READY line: expected exactly one parseable line, observed count $bready_count"
fi
bready_mountpoint=""
if [ "$bready_parsed" -eq 1 ]; then
  check_eq "backing READY mountTool" "fusermount3" "${bready_kv[mountTool]:-}"
  check_regex "backing READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${bready_kv[mountToolVersion]:-}"
  check_regex "backing READY protocol" '^7\.[0-9]+$' "${bready_kv[protocol]:-}"
  check_regex "backing READY flags" '^[0-9]+$' "${bready_kv[flags]:-}"
  check_regex "backing READY flags2" '^[0-9]+$' "${bready_kv[flags2]:-}"
  check_bit32 "backing READY flags2 bit 32" "${bready_kv[flags2]:-}"
  check_eq "backing READY maxStackDepth" "1" "${bready_kv[maxStackDepth]:-}"
  check_eq "backing READY passthrough" "negotiated" "${bready_kv[passthrough]:-}"
  check_eq "backing READY mode" "writable" "${bready_kv[mode]:-}"
  check_eq "backing READY pump" "leanin-iosource" "${bready_kv[pump]:-}"
  bready_mountpoint="${bready_kv[mountpoint]:-}"
  if [[ "$bready_mountpoint" =~ ^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\.[^/]+/run/backing/mnt$ ]]; then
    ok "backing READY mountpoint=$bready_mountpoint"
  else
    failed "backing READY mountpoint: expected $tmpbase/leanin-fuse-writable-mounted-host.*/run/backing/mnt, observed $(printf '%q' "$bready_mountpoint")"
  fi
fi

# --- 3. blocked read-open line ------------------------------------------------------------
check_exact_line "backing read-open blocked" \
  "ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1 blocked-lines=1 registerFailures-delta=2 opensBacking-delta=0 kernelOpens-delta=0 readsBacking-delta=0 cache=exact remote=exact"
bro_total="$(grep -c '^ok writable-mounted-host-backing: backing-read-open ' "$out" 2>/dev/null || true)"
check_eq "backing read-open total line count" "1" "$bro_total"

# --- 4. backing STATS ---------------------------------------------------------------------
bstats_count="$(grep -c '^ok writable-mounted-host-backing: STATS ' "$out" 2>/dev/null || true)"
bstats_line="$(grep -m1 '^ok writable-mounted-host-backing: STATS ' "$out" 2>/dev/null || true)"
declare -A bstats_kv=()
bstats_parsed=0
if [ "$bstats_count" = "1" ] && parse_kv_payload "$bstats_line" "ok writable-mounted-host-backing: STATS " bstats_kv; then
  ok "backing STATS line parsed"
  bstats_parsed=1
else
  failed "backing STATS line: expected exactly one parseable line, observed count $bstats_count"
fi
if [ "$bstats_parsed" -eq 1 ]; then
  check_num_eq "backing STATS activeEntries" "${bstats_kv[activeEntries]:-}" 0
  check_num_eq "backing STATS activeHandles" "${bstats_kv[activeHandles]:-}" 0
  check_num_eq "backing STATS releaseFailures" "${bstats_kv[releaseFailures]:-}" 0
  check_num_eq "backing STATS readsBacking" "${bstats_kv[readsBacking]:-}" 0
  check_num_eq "backing STATS writeThroughFailures" "${bstats_kv[writeThroughFailures]:-}" 0
  check_num_eq "backing STATS fetchFailures" "${bstats_kv[fetchFailures]:-}" 0
  check_num_eq "backing STATS opensBacking" "${bstats_kv[opensBacking]:-}" 0
  check_num_eq "backing STATS kernelOpens" "${bstats_kv[kernelOpens]:-}" 0
  check_num_eq "backing STATS kernelCloses" "${bstats_kv[kernelCloses]:-}" 0
  check_num_ge "backing STATS registerFailures" "${bstats_kv[registerFailures]:-}" 1
  check_num_ge "backing STATS writeThroughs" "${bstats_kv[writeThroughs]:-}" 5
  check_num_ge "backing STATS fetches" "${bstats_kv[fetches]:-}" 2
  check_num_ge "backing STATS cacheHits" "${bstats_kv[cacheHits]:-}" 1
  check_num_ge "backing STATS invalidations" "${bstats_kv[invalidations]:-}" 1
  check_num_ge "backing STATS opensVirtual" "${bstats_kv[opensVirtual]:-}" 1
  check_num_ge "backing STATS readsVirtual" "${bstats_kv[readsVirtual]:-}" 1
  check_num_ge "backing STATS releases" "${bstats_kv[releases]:-}" 1
fi

# --- 5. backing DONE and clean unmount ----------------------------------------------------
bdone_count="$(grep -c '^ok writable-mounted-host-backing: DONE ' "$out" 2>/dev/null || true)"
bdone_line="$(grep -m1 '^ok writable-mounted-host-backing: DONE ' "$out" 2>/dev/null || true)"
declare -A bdone_kv=()
bdone_parsed=0
if [ "$bdone_count" = "1" ] && parse_kv_payload "$bdone_line" "ok writable-mounted-host-backing: DONE " bdone_kv; then
  ok "backing DONE line parsed"
  bdone_parsed=1
else
  failed "backing DONE line: expected exactly one parseable line, observed count $bdone_count"
fi
if [ "$bdone_parsed" -eq 1 ]; then
  check_eq "backing DONE status" "ok" "${bdone_kv[status]:-}"
  check_eq "backing DONE cleanUnmount" "ok" "${bdone_kv[cleanUnmount]:-}"
  check_eq "backing DONE mountTool" "fusermount3" "${bdone_kv[mountTool]:-}"
  check_eq "backing DONE mountToolVersion binds READY" "${bready_kv[mountToolVersion]:-}" "${bdone_kv[mountToolVersion]:-}"
  check_eq "backing DONE protocol binds READY" "${bready_kv[protocol]:-}" "${bdone_kv[protocol]:-}"
  check_eq "backing DONE mountpoint binds READY" "$bready_mountpoint" "${bdone_kv[mountpoint]:-}"
fi
bcu_count="$(grep -c '^ok writable-mounted-host-backing: clean-unmount ' "$out" 2>/dev/null || true)"
bcu_line="$(grep -m1 '^ok writable-mounted-host-backing: clean-unmount ' "$out" 2>/dev/null || true)"
bcu_re='^ok writable-mounted-host-backing: clean-unmount mountpoint=(.+) gone=1$'
if [ "$bcu_count" = "1" ] && [[ "$bcu_line" =~ $bcu_re ]]; then
  check_eq "backing clean-unmount mountpoint binds READY" "$bready_mountpoint" "${BASH_REMATCH[1]}"
else
  failed "backing clean-unmount line: expected exactly one parseable line, observed count $bcu_count"
fi
check_exact_line "backing suite complete" \
  "ok writable-mounted-host-backing: suite complete"

# --- 6. post-exit cleanup -----------------------------------------------------------------
if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi
if [ -n "$bready_mountpoint" ] && [ -e "$bready_mountpoint" ]; then
  failed "backing temporary mountpoint path still exists: $bready_mountpoint"
else
  ok "backing temporary mountpoint path removed"
fi
host_tree=""
if [ -n "$bready_mountpoint" ]; then
  host_tree="${bready_mountpoint%/run/backing/mnt}"
fi
if [ -n "$bready_mountpoint" ] && [ -n "$host_tree" ] && [ "$host_tree" != "$bready_mountpoint" ] && [ ! -e "$host_tree" ]; then
  ok "backing temporary host tree removed: $host_tree"
else
  failed "backing temporary host tree still exists or mountpoint unrecognized: mountpoint=$(printf '%q' "$bready_mountpoint")"
fi

for session_spec in "writable-mounted-host:main" "writable-mounted-host-faults:fault"; do
  s_label="${session_spec%%:*}"
  s_name="${session_spec##*:}"
  s_count="$(grep -c "^ok ${s_label}: clean-unmount " "$out" 2>/dev/null || true)"
  if [ "$s_count" = "1" ] && grep -Eq "^ok ${s_label}: clean-unmount mountpoint=.+ gone=1$" "$out" 2>/dev/null; then
    ok "$s_name session clean-unmount line count=1"
  else
    failed "$s_name session clean-unmount: expected exactly one gone=1 line, observed count $s_count"
  fi
done

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]] || { [ -n "$bready_mountpoint" ] && [[ "$cmd" == *"$bready_mountpoint"* ]]; }; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "wm9 backing read blocker: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
