#!/usr/bin/env bash
# WM11 contract: multi-session gate integration, per-session report bindings, host blocker
# honesty, and cleanup.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s3_gate_sessions_cleanup.sh
#
# The script invokes `timeout 600 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts gate steps and completion, per-session READY/STATS/
# DONE/clean-unmount bindings for main, fault, and backing sessions, host blocker accounting,
# and post-exit mount/process/temporary-tree cleanup. Any mismatch exits nonzero; nothing is
# skipped.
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
  echo "ok wm11: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm11: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm11-gate-sessions-cleanup-contract.XXXXXX")" || {
  echo "FAIL wm11: cannot create temporary directory"
  echo "wm11 gate sessions cleanup: 0 passed, 1 failed, 1 total"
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

# --- 1. gate completion and steps ---------------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"
for step in "ok build writable-projection example" "ok build leanin-fuse-device package" \
            "ok build writable-mounted package" "ok host projection evidence"; do
  check_exact_line "gate step $step" "$step"
done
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

# --- 2. per-session report bindings -------------------------------------------------------
declare -A ready_val=()
declare -A stats_val=()
declare -A sess_mountpoint=()

check_session() {
  local label="$1" mnt_re="$2"
  local ready_count ready_line done_count done_line cu_count cu_line stats_count stats_line
  local -A kv=()
  local k
  ready_count="$(grep -c "^ok ${label}: READY " "$out" 2>/dev/null || true)"
  ready_line="$(grep -m1 "^ok ${label}: READY " "$out" 2>/dev/null || true)"
  if [ "$ready_count" = "1" ] && parse_kv_payload "$ready_line" "ok ${label}: READY " kv; then
    ok "${label} READY line parsed"
    for k in "${!kv[@]}"; do
      ready_val["${label}:${k}"]="${kv[$k]}"
    done
  else
    failed "${label} READY line: expected exactly one parseable line, observed count $ready_count"
    ready_val["${label}:mountpoint"]=""
    ready_val["${label}:mountToolVersion"]=""
    ready_val["${label}:protocol"]=""
  fi
  local mp="${ready_val[${label}:mountpoint]:-}"
  sess_mountpoint["$label"]="$mp"
  if [ -n "$mp" ] && [[ "$mp" =~ $mnt_re ]]; then
    ok "${label} READY mountpoint=$mp"
  else
    failed "${label} READY mountpoint: value $(printf '%q' "$mp") does not match /$mnt_re/"
  fi

  stats_count="$(grep -c "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
  stats_line="$(grep -m1 "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
  kv=()
  if [ "$stats_count" = "1" ] && parse_kv_payload "$stats_line" "ok ${label}: STATS " kv; then
    ok "${label} STATS line parsed"
    for k in "${!kv[@]}"; do
      stats_val["${label}:${k}"]="${kv[$k]}"
    done
  else
    failed "${label} STATS line: expected exactly one parseable line, observed count $stats_count"
  fi

  done_count="$(grep -c "^ok ${label}: DONE " "$out" 2>/dev/null || true)"
  done_line="$(grep -m1 "^ok ${label}: DONE " "$out" 2>/dev/null || true)"
  kv=()
  if [ "$done_count" = "1" ] && parse_kv_payload "$done_line" "ok ${label}: DONE " kv; then
    ok "${label} DONE line parsed"
    check_eq "${label} DONE status" "ok" "${kv[status]:-}"
    check_eq "${label} DONE cleanUnmount" "ok" "${kv[cleanUnmount]:-}"
    check_eq "${label} DONE mountTool" "fusermount3" "${kv[mountTool]:-}"
    check_eq "${label} DONE mountToolVersion binds READY" "${ready_val[${label}:mountToolVersion]:-}" "${kv[mountToolVersion]:-}"
    check_eq "${label} DONE protocol binds READY" "${ready_val[${label}:protocol]:-}" "${kv[protocol]:-}"
    check_eq "${label} DONE mountpoint binds READY" "$mp" "${kv[mountpoint]:-}"
  else
    failed "${label} DONE line: expected exactly one parseable line, observed count $done_count"
  fi

  cu_count="$(grep -c "^ok ${label}: clean-unmount " "$out" 2>/dev/null || true)"
  cu_line="$(grep -m1 "^ok ${label}: clean-unmount " "$out" 2>/dev/null || true)"
  local cu_re="^ok ${label}: clean-unmount mountpoint=(.+) gone=1\$"
  if [ "$cu_count" = "1" ] && [[ "$cu_line" =~ $cu_re ]]; then
    check_eq "${label} clean-unmount mountpoint binds READY" "$mp" "${BASH_REMATCH[1]}"
  else
    failed "${label} clean-unmount line: expected exactly one parseable line, observed count $cu_count"
  fi
}

check_session "writable-mounted-host" \
  "^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\\.[^/]+/run/mnt$"
check_session "writable-mounted-host-faults" \
  "^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\\.[^/]+/run/faults/mnt$"
check_session "writable-mounted-host-backing" \
  "^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\\.[^/]+/run/backing/mnt$"

# --- 3. backing blocker honesty on host ---------------------------------------------------
bro_count="$(grep -c '^ok writable-mounted-host-backing: backing-read-open ' "$out" 2>/dev/null || true)"
bro_blocked_count="$(grep -Ec '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1 blocked-lines=1 ' "$out" 2>/dev/null || true)"
check_eq "backing read-open total line count" "1" "$bro_count"
check_eq "backing read-open blocked line count" "1" "$bro_blocked_count"
if grep -Eq ': backing-read-open .* mode=privileged ' "$out" 2>/dev/null; then
  failed "a session reported a backing-read-open success on the unprivileged host"
else
  ok "no session reported a backing-read-open success on the unprivileged host"
fi

check_num_eq "backing STATS opensBacking" "${stats_val[writable-mounted-host-backing:opensBacking]:-}" 0
check_num_eq "backing STATS kernelOpens" "${stats_val[writable-mounted-host-backing:kernelOpens]:-}" 0
check_num_eq "backing STATS kernelCloses" "${stats_val[writable-mounted-host-backing:kernelCloses]:-}" 0
check_num_ge "backing STATS registerFailures" "${stats_val[writable-mounted-host-backing:registerFailures]:-}" 1
check_num_eq "backing STATS activeEntries" "${stats_val[writable-mounted-host-backing:activeEntries]:-}" 0
check_num_eq "backing STATS activeHandles" "${stats_val[writable-mounted-host-backing:activeHandles]:-}" 0

check_num_eq "main STATS opensBacking" "${stats_val[writable-mounted-host:opensBacking]:-}" 0
check_num_eq "main STATS readsBacking" "${stats_val[writable-mounted-host:readsBacking]:-}" 0
check_num_eq "main STATS registerFailures" "${stats_val[writable-mounted-host:registerFailures]:-}" 0
check_num_eq "main STATS releaseFailures" "${stats_val[writable-mounted-host:releaseFailures]:-}" 0
check_num_eq "main STATS writeThroughFailures" "${stats_val[writable-mounted-host:writeThroughFailures]:-}" 0

check_num_ge "fault STATS writeThroughFailures" "${stats_val[writable-mounted-host-faults:writeThroughFailures]:-}" 4

# --- 4. cleanup ---------------------------------------------------------------------------
if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi

for label in "writable-mounted-host" "writable-mounted-host-faults" "writable-mounted-host-backing"; do
  mp="${sess_mountpoint[$label]:-}"
  if [ -n "$mp" ] && [ -e "$mp" ]; then
    failed "${label} mountpoint path still exists: $mp"
  else
    ok "${label} mountpoint path removed"
  fi
done
main_mp="${sess_mountpoint[writable-mounted-host]:-}"
host_tree=""
if [ -n "$main_mp" ] && [ "$main_mp" != "${main_mp%/run/mnt}" ]; then
  host_tree="${main_mp%/run/mnt}"
fi
if [ -n "$host_tree" ] && [ ! -e "$host_tree" ]; then
  ok "temporary host tree removed: $host_tree"
else
  failed "temporary host tree still exists or main mountpoint unrecognized: mountpoint=$(printf '%q' "$main_mp")"
fi

check_exact_line "fault suite complete" \
  "ok writable-mounted-host-faults: suite complete"
check_exact_line "backing suite complete" \
  "ok writable-mounted-host-backing: suite complete"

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
echo "wm11 gate sessions cleanup: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
