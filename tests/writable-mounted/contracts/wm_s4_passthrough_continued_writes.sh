#!/usr/bin/env bash
# WM14 contract: continued userspace virtual writes/namespace after the blocker and
# passthrough STATS relations.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s4_passthrough_continued_writes.sh
#
# The script invokes `timeout 600 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the exact virtual-write and virtual-namespace
# evidence lines, passthrough STATS relations, DONE/clean-unmount/suite-complete session
# integrity, gate completion, and post-exit mount/process/tree cleanup. Any mismatch exits
# nonzero; nothing is skipped.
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
  echo "ok wm14: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm14: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm14-passthrough-continued-writes-contract.XXXXXX")" || {
  echo "FAIL wm14: cannot create temporary directory"
  echo "wm14 passthrough continued writes: 0 passed, 1 failed, 1 total"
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

pt_label="writable-mounted-host-passthrough"

# --- 1. virtual writes --------------------------------------------------------------------
check_exact_line "virtual-write overwrite" \
  "ok ${pt_label}: virtual-write op=overwrite path=virtual.txt bytes=18 exact=1"
check_exact_line "virtual-write append" \
  "ok ${pt_label}: virtual-write op=append path=virtual.txt bytes=40 exact=1"
check_exact_line "virtual-write truncate" \
  "ok ${pt_label}: virtual-write op=truncate path=virtual.txt bytes=8 exact=1"
check_exact_line "virtual-write fsync" \
  "ok ${pt_label}: virtual-write op=fsync path=passthrough-fsync.bin bytes=4096 exact=1"

# --- 2. namespace mutations ---------------------------------------------------------------
check_exact_line "virtual-namespace mkdir" \
  "ok ${pt_label}: virtual-namespace op=mkdir path=pt-dir file=pt-file.txt bytes=16 exact=1"
check_exact_line "virtual-namespace rename" \
  "ok ${pt_label}: virtual-namespace op=rename path=pt-dir/moved.txt bytes=16 old-absent=1 exact=1"
check_exact_line "virtual-namespace unlink" \
  "ok ${pt_label}: virtual-namespace op=unlink path=pt-dir/moved.txt absent=1"
check_exact_line "virtual-namespace rmdir" \
  "ok ${pt_label}: virtual-namespace op=rmdir path=pt-dir absent=1"

# --- 3. passthrough READY and STATS relations ---------------------------------------------
ready_count="$(grep -c "^ok ${pt_label}: READY " "$out" 2>/dev/null || true)"
ready_line="$(grep -m1 "^ok ${pt_label}: READY " "$out" 2>/dev/null || true)"
declare -A ready_kv=()
ready_parsed=0
if [ "$ready_count" = "1" ] && parse_kv_payload "$ready_line" "ok ${pt_label}: READY " ready_kv; then
  ok "passthrough READY line parsed"
  ready_parsed=1
else
  failed "passthrough READY line: expected exactly one parseable line, observed count $ready_count"
fi
pt_mountpoint=""
if [ "$ready_parsed" -eq 1 ]; then
  check_eq "passthrough READY mountTool" "fusermount3" "${ready_kv[mountTool]:-}"
  check_regex "passthrough READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${ready_kv[mountToolVersion]:-}"
  check_regex "passthrough READY protocol" '^7\.[0-9]+$' "${ready_kv[protocol]:-}"
  check_regex "passthrough READY flags" '^[0-9]+$' "${ready_kv[flags]:-}"
  check_regex "passthrough READY flags2" '^[0-9]+$' "${ready_kv[flags2]:-}"
  check_bit32 "passthrough READY flags2 bit 32" "${ready_kv[flags2]:-}"
  check_eq "passthrough READY mode" "writable" "${ready_kv[mode]:-}"
  pt_mountpoint="${ready_kv[mountpoint]:-}"
  if [[ "$pt_mountpoint" =~ ^${escaped_tmpbase}/leanin-fuse-writable-mounted-host\.[^/]+/run/passthrough/mnt$ ]]; then
    ok "passthrough READY mountpoint=$pt_mountpoint"
  else
    failed "passthrough READY mountpoint: expected $tmpbase/leanin-fuse-writable-mounted-host.*/run/passthrough/mnt, observed $(printf '%q' "$pt_mountpoint")"
  fi
fi

stats_count="$(grep -c "^ok ${pt_label}: STATS " "$out" 2>/dev/null || true)"
stats_line="$(grep -m1 "^ok ${pt_label}: STATS " "$out" 2>/dev/null || true)"
declare -A stats_kv=()
stats_parsed=0
if [ "$stats_count" = "1" ] && parse_kv_payload "$stats_line" "ok ${pt_label}: STATS " stats_kv; then
  ok "passthrough STATS line parsed"
  stats_parsed=1
else
  failed "passthrough STATS line: expected exactly one parseable line, observed count $stats_count"
fi
if [ "$stats_parsed" -eq 1 ]; then
  check_num_eq "passthrough STATS activeEntries" "${stats_kv[activeEntries]:-}" 0
  check_num_eq "passthrough STATS activeHandles" "${stats_kv[activeHandles]:-}" 0
  check_num_eq "passthrough STATS releaseFailures" "${stats_kv[releaseFailures]:-}" 0
  check_num_eq "passthrough STATS closeFailures" "${stats_kv[closeFailures]:-}" 0
  check_num_eq "passthrough STATS readsBacking" "${stats_kv[readsBacking]:-}" 0
  check_num_eq "passthrough STATS backingWriteRefusals" "${stats_kv[backingWriteRefusals]:-}" 0
  check_num_eq "passthrough STATS opensBacking" "${stats_kv[opensBacking]:-}" 0
  check_num_eq "passthrough STATS opensBackingWritable" "${stats_kv[opensBackingWritable]:-}" 0
  check_num_eq "passthrough STATS kernelOpens" "${stats_kv[kernelOpens]:-}" 0
  check_num_eq "passthrough STATS kernelCloses" "${stats_kv[kernelCloses]:-}" 0
  check_num_ge "passthrough STATS registerFailures" "${stats_kv[registerFailures]:-}" 1
  check_num_ge "passthrough STATS userspaceWrites" "${stats_kv[userspaceWrites]:-}" 1
  check_num_ge "passthrough STATS writeRequests" "${stats_kv[writeRequests]:-}" 1
  check_num_ge "passthrough STATS opensVirtual" "${stats_kv[opensVirtual]:-}" 1
  check_num_ge "passthrough STATS readsVirtual" "${stats_kv[readsVirtual]:-}" 1
  check_num_ge "passthrough STATS releases" "${stats_kv[releases]:-}" 1
fi

# --- 4. session and gate completion -------------------------------------------------------
done_count="$(grep -c "^ok ${pt_label}: DONE " "$out" 2>/dev/null || true)"
done_line="$(grep -m1 "^ok ${pt_label}: DONE " "$out" 2>/dev/null || true)"
declare -A done_kv=()
done_parsed=0
if [ "$done_count" = "1" ] && parse_kv_payload "$done_line" "ok ${pt_label}: DONE " done_kv; then
  ok "passthrough DONE line parsed"
  done_parsed=1
else
  failed "passthrough DONE line: expected exactly one parseable line, observed count $done_count"
fi
if [ "$done_parsed" -eq 1 ]; then
  check_eq "passthrough DONE status" "ok" "${done_kv[status]:-}"
  check_eq "passthrough DONE cleanUnmount" "ok" "${done_kv[cleanUnmount]:-}"
  check_eq "passthrough DONE mountTool" "fusermount3" "${done_kv[mountTool]:-}"
  check_eq "passthrough DONE mountToolVersion binds READY" "${ready_kv[mountToolVersion]:-}" "${done_kv[mountToolVersion]:-}"
  check_eq "passthrough DONE protocol binds READY" "${ready_kv[protocol]:-}" "${done_kv[protocol]:-}"
  check_eq "passthrough DONE mountpoint binds READY" "$pt_mountpoint" "${done_kv[mountpoint]:-}"
fi
cu_count="$(grep -c "^ok ${pt_label}: clean-unmount " "$out" 2>/dev/null || true)"
cu_line="$(grep -m1 "^ok ${pt_label}: clean-unmount " "$out" 2>/dev/null || true)"
cu_re="^ok ${pt_label}: clean-unmount mountpoint=(.+) gone=1\$"
if [ "$cu_count" = "1" ] && [[ "$cu_line" =~ $cu_re ]]; then
  check_eq "passthrough clean-unmount mountpoint binds READY" "$pt_mountpoint" "${BASH_REMATCH[1]}"
else
  failed "passthrough clean-unmount line: expected exactly one parseable line, observed count $cu_count"
fi
check_exact_line "passthrough suite complete" \
  "ok ${pt_label}: suite complete"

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
if grep -Eq '^BLOCKED ' "$out" "$err" 2>/dev/null; then
  failed "raw BLOCKED line leaked into captured gate output"
else
  ok "no raw BLOCKED line in captured gate output"
fi

# --- 5. cleanup ---------------------------------------------------------------------------
if grep -Fq 'leanin-fuse-writable-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a leanin-fuse-writable-mounted-host. tree"
else
  ok "no leanin-fuse-writable-mounted-host. tree in mountinfo"
fi
if [ -n "$pt_mountpoint" ] && [ -e "$pt_mountpoint" ]; then
  failed "passthrough temporary mountpoint path still exists: $pt_mountpoint"
else
  ok "passthrough temporary mountpoint path removed"
fi
host_tree=""
if [ -n "$pt_mountpoint" ]; then
  host_tree="${pt_mountpoint%/run/passthrough/mnt}"
fi
if [ -n "$pt_mountpoint" ] && [ -n "$host_tree" ] && [ "$host_tree" != "$pt_mountpoint" ] && [ ! -e "$host_tree" ]; then
  ok "temporary host tree removed: $host_tree"
else
  failed "temporary host tree still exists or passthrough mountpoint unrecognized: mountpoint=$(printf '%q' "$pt_mountpoint")"
fi

for session_spec in "writable-mounted-host:main" "writable-mounted-host-faults:fault" "writable-mounted-host-backing:backing"; do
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
  if [[ "$cmd" == *"leanin-fuse-writable-mounted passthrough"* ]] || \
     [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]] || \
     { [ -n "$pt_mountpoint" ] && [[ "$cmd" == *"$pt_mountpoint"* ]]; }; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "wm14 passthrough continued writes: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
