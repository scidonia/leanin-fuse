#!/usr/bin/env bash
# WM3 contract: mounted virtual read and userspace write-through lifecycle with exact bytes.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s1_writable_through.sh
#
# The script invokes `timeout 300 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts the exact virtual read, writable-initial, write-through,
# fsync, and STATS evidence lines and the gate completion summary. Any mismatch exits nonzero;
# nothing is skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"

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
  echo "ok wm3: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm3: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm3-writable-through-contract.XXXXXX")" || {
  echo "FAIL wm3: cannot create temporary directory"
  echo "wm3 writable through: 0 passed, 1 failed, 1 total"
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

# --- 1. virtual read ---------------------------------------------------------------------
check_exact_line "virtual read" \
  "ok writable-mounted-host: virtual path=virtual.txt bytes=41 exact=1"

# --- 2. writable initial -----------------------------------------------------------------
check_exact_line "writable initial" \
  "ok writable-mounted-host: writable-initial path=notes.txt bytes=23 exact=1"

# --- 3. write-through relations ----------------------------------------------------------
check_exact_line "write-through overwrite" \
  "ok writable-mounted-host: write-through op=overwrite path=notes.txt bytes=23 remote=exact cache=exact"
check_exact_line "write-through append" \
  "ok writable-mounted-host: write-through op=append path=notes.txt bytes=32 remote=exact cache=exact"
check_exact_line "write-through fsync" \
  "ok writable-mounted-host: write-through op=fsync path=notes.txt bytes=32 remote=exact cache=exact"
check_exact_line "write-through truncate" \
  "ok writable-mounted-host: write-through op=truncate path=notes.txt bytes=6 remote=exact cache=exact"

# --- 4. fsync evidence -------------------------------------------------------------------
for fsync_line in \
  "ok writable-mounted-host: fsync op=append path=notes.txt result=ok" \
  "ok writable-mounted-host: fsync op=write path=notes.txt result=ok"; do
  if grep -Fq -- "$fsync_line" "$out" 2>/dev/null; then
    ok "fsync evidence present: ${fsync_line#ok writable-mounted-host: }"
  else
    failed "fsync evidence absent: $(printf '%q' "$fsync_line")"
  fi
done

# --- 5. STATS relations ------------------------------------------------------------------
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
  check_num_ge "STATS writeThroughs" "${stats_kv[writeThroughs]:-}" 4
  check_num_eq "STATS writeThroughFailures" "${stats_kv[writeThroughFailures]:-}" 0
  check_num_eq "STATS activeEntries" "${stats_kv[activeEntries]:-}" 0
  check_num_eq "STATS activeHandles" "${stats_kv[activeHandles]:-}" 0
  check_num_ge "STATS opensVirtual" "${stats_kv[opensVirtual]:-}" 1
  check_num_ge "STATS readsVirtual" "${stats_kv[readsVirtual]:-}" 1
  check_num_ge "STATS releases" "${stats_kv[releases]:-}" 1
fi

# --- 6. clean completion -----------------------------------------------------------------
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

total=$((pass + fail))
echo "wm3 writable through: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
