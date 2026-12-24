#!/usr/bin/env bash
# WM2 contract: projection mount report protocol, relational bindings, and clean unmount.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s1_mount_report_clean_unmount.sh
#
# The script invokes `timeout 300 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, parses the relayed host evidence lines, binds READY/STATS/DONE and
# the clean-unmount line to the same run, and asserts mountinfo/temporary-tree/process cleanup
# after the gate returns. The timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok wm2: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm2: $*"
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

# Parse a `key=value ...` token sequence after a fixed prefix into an associative array.
# Values must not contain spaces; duplicate keys or non key=value tokens are rejected.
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm2-mount-report-clean-unmount-contract.XXXXXX")" || {
  echo "FAIL wm2: cannot create temporary directory"
  echo "wm2 mount report clean unmount: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
: > "$out"
: > "$err"

# --- dispatch the gate -------------------------------------------------------------------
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
    timeout 300 bash tests/writable-mounted/run.sh > "$out" 2> "$err"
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

# --- 1. gate completion ------------------------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"

host_ok_count="$(grep -c '^ok host projection evidence$' "$out" 2>/dev/null || true)"
check_eq "stdout ok host projection evidence line count" "1" "$host_ok_count"

for step in "build writable-projection example" "build leanin-fuse-device package" \
            "build writable-mounted package" "host projection evidence"; do
  step_count="$(grep -c "^ok ${step}$" "$out" 2>/dev/null || true)"
  check_eq "stdout ok step '${step}' count" "1" "$step_count"
done

fail_out_count="$(grep -c '^FAIL ' "$out" 2>/dev/null || true)"
fail_err_count="$(grep -c '^FAIL ' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL line count" "0" "$fail_out_count"
check_eq "stderr FAIL line count" "0" "$fail_err_count"

if grep -Fq 'ok writable-mounted-host: projection evidence verified' "$out" 2>/dev/null; then
  ok "stdout contains ok writable-mounted-host: projection evidence verified"
else
  failed "stdout lacks ok writable-mounted-host: projection evidence verified"
fi

if grep -Eq '^(BLOCKED|ERROR) ' "$out" "$err" 2>/dev/null; then
  failed "BLOCKED or ERROR line present in captured gate output"
else
  ok "no BLOCKED or ERROR line in captured gate output"
fi

# --- 2. READY line and fields ------------------------------------------------------------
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
  check_regex "READY flags" '^[0-9]+$' "${ready_kv[flags]:-}"
  check_regex "READY flags2" '^[0-9]+$' "${ready_kv[flags2]:-}"
  check_bit32 "READY flags2 bit 32" "${ready_kv[flags2]:-}"
  check_eq "READY maxStackDepth" "1" "${ready_kv[maxStackDepth]:-}"
  check_eq "READY passthrough" "negotiated" "${ready_kv[passthrough]:-}"
  check_eq "READY mode" "writable" "${ready_kv[mode]:-}"
  check_eq "READY pump" "leanin-iosource" "${ready_kv[pump]:-}"
  ready_mountpoint="${ready_kv[mountpoint]:-}"
  case "$ready_mountpoint" in
    "$root"/*)
      failed "READY mountpoint lies inside repository: $ready_mountpoint"
      ;;
    *)
      if [[ "$ready_mountpoint" =~ ^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\.[^/]+/run/mnt$ ]]; then
        ok "READY mountpoint=$ready_mountpoint"
      else
        failed "READY mountpoint: expected $tmpbase/leanin-fuse-writable-mounted-host.*/run/mnt, observed $(printf '%q' "$ready_mountpoint")"
      fi
      ;;
  esac
fi

# --- 3. STATS and DONE relational bindings -----------------------------------------------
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
  check_eq "STATS activeEntries" "0" "${stats_kv[activeEntries]:-}"
  check_eq "STATS activeHandles" "0" "${stats_kv[activeHandles]:-}"
  check_eq "STATS opensBacking" "0" "${stats_kv[opensBacking]:-}"
  check_eq "STATS readsBacking" "0" "${stats_kv[readsBacking]:-}"
  check_eq "STATS registerFailures" "0" "${stats_kv[registerFailures]:-}"
  check_eq "STATS releaseFailures" "0" "${stats_kv[releaseFailures]:-}"
  check_num_ge "STATS opensVirtual" "${stats_kv[opensVirtual]:-}" 1
  check_num_ge "STATS readsVirtual" "${stats_kv[readsVirtual]:-}" 1
  check_num_ge "STATS releases" "${stats_kv[releases]:-}" 1
  check_num_ge "STATS writeThroughs" "${stats_kv[writeThroughs]:-}" 4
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
  check_eq "DONE mountTool" "fusermount3" "${done_kv[mountTool]:-}"
  check_eq "DONE mountToolVersion binds READY" "${ready_kv[mountToolVersion]:-}" "${done_kv[mountToolVersion]:-}"
  check_eq "DONE protocol binds READY" "${ready_kv[protocol]:-}" "${done_kv[protocol]:-}"
  check_eq "DONE mountpoint binds READY" "$ready_mountpoint" "${done_kv[mountpoint]:-}"
fi

# --- 4. clean unmount and cleanup --------------------------------------------------------
cu_count="$(grep -c '^ok writable-mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
cu_line="$(grep -m1 '^ok writable-mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
cu_re='^ok writable-mounted-host: clean-unmount mountpoint=(.+) gone=1$'
if [ "$cu_count" = "1" ] && [[ "$cu_line" =~ $cu_re ]]; then
  cu_mountpoint="${BASH_REMATCH[1]}"
  check_eq "clean-unmount mountpoint binds READY" "$ready_mountpoint" "$cu_mountpoint"
else
  failed "clean-unmount line: expected exactly one parseable line, observed count $cu_count"
fi

mountinfo_has_path() {
  local want="$1" line fields
  while IFS= read -r line; do
    read -r -a fields <<< "$line"
    if [ "${fields[4]:-}" = "$want" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

if [ -n "$ready_mountpoint" ]; then
  if mountinfo_has_path "$ready_mountpoint"; then
    failed "mountinfo still lists READY mountpoint $ready_mountpoint"
  else
    ok "mountinfo has no entry for READY mountpoint"
  fi
  temp_root="$(dirname "$(dirname "$ready_mountpoint")")"
  if grep -Fq "$temp_root" /proc/self/mountinfo 2>/dev/null; then
    failed "mountinfo still references temporary tree $temp_root"
  else
    ok "mountinfo has no entry for the temporary tree"
  fi
  if [ -e "$ready_mountpoint" ]; then
    failed "temporary mountpoint path still exists: $ready_mountpoint"
  else
    ok "temporary mountpoint path removed"
  fi
  if [ -e "$temp_root" ]; then
    failed "temporary host tree still exists: $temp_root"
  else
    ok "temporary host tree removed"
  fi
else
  failed "cannot check mountinfo/temporary cleanup because READY mountpoint was not parsed"
fi

if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if { [ -n "$ready_mountpoint" ] && [[ "$cmd" == *"$ready_mountpoint"* ]]; } ||
     [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]]; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process"
else
  failed "leftover server process: $leftover"
fi

# --- 5. no masking / no skip -------------------------------------------------------------
if grep -Eq '^(BLOCKED|FAIL) ' "$out" "$err" 2>/dev/null; then
  failed "BLOCKED or FAIL line present in captured gate output"
else
  ok "no BLOCKED or FAIL line in captured gate output"
fi
if grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null; then
  failed "skip marker present in captured gate output"
else
  ok "no skip marker in captured gate output"
fi

total=$((pass + fail))
echo "wm2 mount report clean unmount: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
