#!/usr/bin/env bash
# WM8 contract: injected write-through faults in the fresh fault session, typed errors, and
# recovery.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s2_faults.sh
#
# The script invokes `timeout 600 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the fault-session READY/fault/recovery/STATS/DONE/
# clean-unmount evidence, main-session writeThroughFailures=0, gate completion, and post-exit
# mount/process cleanup. Any mismatch exits nonzero; nothing is skipped.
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
  echo "ok wm8: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm8: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm8-faults-contract.XXXXXX")" || {
  echo "FAIL wm8: cannot create temporary directory"
  echo "wm8 faults: 0 passed, 1 failed, 1 total"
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

# --- 1. fault session READY --------------------------------------------------------------
fready_count="$(grep -c '^ok writable-mounted-host-faults: READY ' "$out" 2>/dev/null || true)"
fready_line="$(grep -m1 '^ok writable-mounted-host-faults: READY ' "$out" 2>/dev/null || true)"
declare -A fready_kv=()
fready_parsed=0
if [ "$fready_count" = "1" ] && parse_kv_payload "$fready_line" "ok writable-mounted-host-faults: READY " fready_kv; then
  ok "fault READY line parsed"
  fready_parsed=1
else
  failed "fault READY line: expected exactly one parseable line, observed count $fready_count"
fi
fready_mountpoint=""
if [ "$fready_parsed" -eq 1 ]; then
  check_eq "fault READY mountTool" "fusermount3" "${fready_kv[mountTool]:-}"
  check_regex "fault READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${fready_kv[mountToolVersion]:-}"
  check_regex "fault READY protocol" '^7\.[0-9]+$' "${fready_kv[protocol]:-}"
  check_regex "fault READY flags" '^[0-9]+$' "${fready_kv[flags]:-}"
  check_regex "fault READY flags2" '^[0-9]+$' "${fready_kv[flags2]:-}"
  check_bit32 "fault READY flags2 bit 32" "${fready_kv[flags2]:-}"
  check_eq "fault READY maxStackDepth" "1" "${fready_kv[maxStackDepth]:-}"
  check_eq "fault READY passthrough" "negotiated" "${fready_kv[passthrough]:-}"
  check_eq "fault READY mode" "writable" "${fready_kv[mode]:-}"
  check_eq "fault READY pump" "leanin-iosource" "${fready_kv[pump]:-}"
  fready_mountpoint="${fready_kv[mountpoint]:-}"
  if [[ "$fready_mountpoint" =~ ^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\.[^/]+/run/faults/mnt$ ]]; then
    ok "fault READY mountpoint=$fready_mountpoint"
  else
    failed "fault READY mountpoint: expected $tmpbase/leanin-fuse-writable-mounted-host.*/run/faults/mnt, observed $(printf '%q' "$fready_mountpoint")"
  fi
fi

# --- 2. put fault ------------------------------------------------------------------------
check_exact_line "fault put" \
  "ok writable-mounted-host-faults: fault op=put path=faultable.txt errno=28 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=absent cache=absent recovered=1 remote=exact cache=exact"

# --- 3. cache-path directory fault -------------------------------------------------------
check_exact_line "fault cache-dir" \
  "ok writable-mounted-host-faults: fault op=cache-dir path=cachefault.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=written cache=dir temp=absent recovered=1 remote=exact cache=exact"

# --- 4. delete fault ---------------------------------------------------------------------
check_exact_line "fault delete" \
  "ok writable-mounted-host-faults: fault op=delete path=fault-del.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 remote=present cache=present model=removed"

# --- 5. move fault -----------------------------------------------------------------------
check_exact_line "fault move" \
  "ok writable-mounted-host-faults: fault op=move path=fault-mv-old.txt errno=5 writeThroughFailures-delta=1 writeThroughs-delta=0 old-remote=present new-remote=absent old-cache=present new-cache=absent"

# --- 6. recovery -------------------------------------------------------------------------
check_exact_line "fault recovery" \
  "ok writable-mounted-host-faults: fault-recovery write path=health.txt bytes=8 remote=exact cache=exact"

# --- 7. fault-session STATS/DONE/cleanup -------------------------------------------------
fstats_count="$(grep -c '^ok writable-mounted-host-faults: STATS ' "$out" 2>/dev/null || true)"
fstats_line="$(grep -m1 '^ok writable-mounted-host-faults: STATS ' "$out" 2>/dev/null || true)"
declare -A fstats_kv=()
fstats_parsed=0
if [ "$fstats_count" = "1" ] && parse_kv_payload "$fstats_line" "ok writable-mounted-host-faults: STATS " fstats_kv; then
  ok "fault STATS line parsed"
  fstats_parsed=1
else
  failed "fault STATS line: expected exactly one parseable line, observed count $fstats_count"
fi
if [ "$fstats_parsed" -eq 1 ]; then
  check_num_eq "fault STATS activeEntries" "${fstats_kv[activeEntries]:-}" 0
  check_num_eq "fault STATS activeHandles" "${fstats_kv[activeHandles]:-}" 0
  check_num_ge "fault STATS writeThroughFailures" "${fstats_kv[writeThroughFailures]:-}" 4
fi

fdone_count="$(grep -c '^ok writable-mounted-host-faults: DONE ' "$out" 2>/dev/null || true)"
fdone_line="$(grep -m1 '^ok writable-mounted-host-faults: DONE ' "$out" 2>/dev/null || true)"
declare -A fdone_kv=()
fdone_parsed=0
if [ "$fdone_count" = "1" ] && parse_kv_payload "$fdone_line" "ok writable-mounted-host-faults: DONE " fdone_kv; then
  ok "fault DONE line parsed"
  fdone_parsed=1
else
  failed "fault DONE line: expected exactly one parseable line, observed count $fdone_count"
fi
if [ "$fdone_parsed" -eq 1 ]; then
  check_eq "fault DONE status" "ok" "${fdone_kv[status]:-}"
  check_eq "fault DONE cleanUnmount" "ok" "${fdone_kv[cleanUnmount]:-}"
  check_eq "fault DONE mountTool" "fusermount3" "${fdone_kv[mountTool]:-}"
  check_eq "fault DONE mountToolVersion binds READY" "${fready_kv[mountToolVersion]:-}" "${fdone_kv[mountToolVersion]:-}"
  check_eq "fault DONE protocol binds READY" "${fready_kv[protocol]:-}" "${fdone_kv[protocol]:-}"
  check_eq "fault DONE mountpoint binds READY" "$fready_mountpoint" "${fdone_kv[mountpoint]:-}"
fi

fcu_count="$(grep -c '^ok writable-mounted-host-faults: clean-unmount ' "$out" 2>/dev/null || true)"
fcu_line="$(grep -m1 '^ok writable-mounted-host-faults: clean-unmount ' "$out" 2>/dev/null || true)"
fcu_re='^ok writable-mounted-host-faults: clean-unmount mountpoint=(.+) gone=1$'
if [ "$fcu_count" = "1" ] && [[ "$fcu_line" =~ $fcu_re ]]; then
  check_eq "fault clean-unmount mountpoint binds READY" "$fready_mountpoint" "${BASH_REMATCH[1]}"
else
  failed "fault clean-unmount line: expected exactly one parseable line, observed count $fcu_count"
fi

if grep -Fq 'ok writable-mounted-host-faults: suite complete' "$out" 2>/dev/null; then
  ok "fault session suite complete evidence present"
else
  failed "fault session suite complete evidence absent"
fi

# --- 8. gate completion and main session -------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"

mstats_count="$(grep -c '^ok writable-mounted-host: STATS ' "$out" 2>/dev/null || true)"
mstats_line="$(grep -m1 '^ok writable-mounted-host: STATS ' "$out" 2>/dev/null || true)"
declare -A mstats_kv=()
mstats_parsed=0
if [ "$mstats_count" = "1" ] && parse_kv_payload "$mstats_line" "ok writable-mounted-host: STATS " mstats_kv; then
  ok "main STATS line parsed"
  mstats_parsed=1
else
  failed "main STATS line: expected exactly one parseable line, observed count $mstats_count"
fi
if [ "$mstats_parsed" -eq 1 ]; then
  check_num_eq "main STATS writeThroughFailures" "${mstats_kv[writeThroughFailures]:-}" 0
fi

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

mcu_count="$(grep -c '^ok writable-mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
if [ "$mcu_count" = "1" ] && grep -Eq '^ok writable-mounted-host: clean-unmount mountpoint=.+ gone=1$' "$out" 2>/dev/null; then
  ok "main session clean-unmount line count=1"
else
  failed "main session clean-unmount: expected exactly one gone=1 line, observed count $mcu_count"
fi

if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi
if [ -n "$fready_mountpoint" ] && [ -e "$fready_mountpoint" ]; then
  failed "fault-session mountpoint path still exists: $fready_mountpoint"
else
  ok "fault-session mountpoint path removed"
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
echo "wm8 faults: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
