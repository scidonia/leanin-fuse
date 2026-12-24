#!/usr/bin/env bash
# XM4 contract: host projection fallocate and copy_file_range verify content operations,
# kernel-filtered error matrix, destination refusal isolation, and no repository writes.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm4_host_projection_content.sh
#
# The script runs host_suite.sh under a bounded watchdog, captures stdout/stderr/status, asserts
# the fallocate and copy-file-range evidence lines, destination refusals, STATS, READY/DONE
# bindings, completion, cleanup, and repository status. Any failure exits nonzero; nothing is
# skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
label="extended-mounted-host-projection"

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
  echo "ok xm4: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm4: $*"
  fail=$((fail + 1))
}
check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$name"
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
check_line_once() {
  local name="$1" line="$2" file="$3"
  local count
  count="$(grep -Fxc -- "$line" "$file" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name present exactly once"
  else
    failed "$name: expected exactly one occurrence, observed $count: $(printf '%q' "$line")"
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
host_tree_list() {
  ls -d "${tmpbase}"/leanin-fuse-extended-mounted-host.* 2>/dev/null | sort | tr '\n' ' '
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm4.XXXXXX")" || {
  echo "FAIL xm4: cannot create temporary directory"
  echo "xm4 host projection content: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
: > "$out"
: > "$err"

host_suite="$root/tests/extended-mounted/host_suite.sh"
server="$root/tests/extended-mounted/.lake/build/bin/leanin-fuse-extended-mounted"
if [ ! -f "$host_suite" ]; then
  failed "tests/extended-mounted/host_suite.sh is absent at $host_suite"
fi

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
host_trees_before="$(host_tree_list)"

run_dispatched=0
run_rc=1
if [ -f "$host_suite" ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to invoke host_suite.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 180 bash tests/extended-mounted/host_suite.sh > "$out" 2> "$err"
    run_rc=$?
    run_dispatched=1
  fi
fi

if [ "$run_dispatched" -eq 1 ]; then
  check_num_eq "host_suite exit status" "$run_rc" 0
  if [ "$run_rc" -ne 0 ]; then
    echo "--- host_suite stdout (tail) ---" >&2
    tail -n 60 "$out" >&2 || true
    echo "--- host_suite stderr (tail) ---" >&2
    tail -n 60 "$err" >&2 || true
  fi
else
  failed "host_suite invocation was not dispatched"
fi

last_line="$(tail -n 1 "$out" 2>/dev/null || true)"
check_eq "stdout final line" "ok extended-mounted-host: projection evidence verified" "$last_line"
fail_hits="$(grep -Eh '^FAIL ' "$out" "$err" 2>/dev/null || true)"
check_eq "no FAIL line in stdout or stderr" "" "$fail_hits"

# --- READY / DONE bindings ----------------------------------------------------------------
ready_count="$(grep -Ec "^ok ${label}: READY " "$out" 2>/dev/null || true)"
check_eq "READY evidence line count" "1" "$ready_count"
ready_line="$(grep -m1 "^ok ${label}: READY " "$out" || true)"
declare -A ready=()
if parse_kv_payload "$ready_line" "ok ${label}: READY " ready; then
  ok "READY line parses as key=value fields"
else
  failed "READY line does not parse as key=value fields: $(printf '%q' "$ready_line")"
fi
mnt="${ready[mountpoint]:-}"
protocol="${ready[protocol]:-}"
ready_version="${ready[mountToolVersion]:-}"
done_count="$(grep -Ec "^ok ${label}: DONE " "$out" 2>/dev/null || true)"
check_eq "DONE evidence line count" "1" "$done_count"
done_line="$(grep -m1 "^ok ${label}: DONE " "$out" || true)"
declare -A done_fields=()
if parse_kv_payload "$done_line" "ok ${label}: DONE " done_fields; then
  ok "DONE line parses as key=value fields"
else
  failed "DONE line does not parse as key=value fields: $(printf '%q' "$done_line")"
fi
check_eq "DONE mountToolVersion matches READY" "$ready_version" "${done_fields[mountToolVersion]:-}"
check_eq "DONE protocol matches READY" "$protocol" "${done_fields[protocol]:-}"
check_eq "DONE mountpoint matches READY" "$mnt" "${done_fields[mountpoint]:-}"

# --- fallocate and copy_file_range evidence ----------------------------------------------
check_line_once "fallocate" \
  "ok ${label}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1" "$out"
check_line_once "copy-file-range" \
  "ok ${label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact" "$out"

# --- destination refusal isolation --------------------------------------------------------
check_line_once "perm-readonly" \
  "ok ${label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged" "$out"
check_line_once "perm-mode" \
  "ok ${label}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged" "$out"
check_line_once "refusal-state" \
  "ok ${label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged" "$out"

# --- STATS and completion -----------------------------------------------------------------
stats_count="$(grep -Ec "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
check_eq "STATS evidence line count" "1" "$stats_count"
stats_line="$(grep -m1 "^ok ${label}: STATS " "$out" || true)"
declare -A stats=()
if parse_kv_payload "$stats_line" "ok ${label}: STATS " stats; then
  ok "STATS line parses as key=value fields"
else
  failed "STATS line does not parse as key=value fields: $(printf '%q' "$stats_line")"
fi
for key in fallocate copy_file_range; do
  check_num_ge "STATS $key" "${stats[$key]:-}" 1
done
for key in activeEntries activeHandles; do
  check_num_eq "STATS $key" "${stats[$key]:-}" 0
done
check_line_once "clean-unmount bound to READY mountpoint" \
  "ok ${label}: clean-unmount mountpoint=${mnt} gone=1" "$out"

if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references an extended-mounted host mount"
else
  ok "mountinfo has no extended-mounted host mount"
fi

# --- no repository writes -----------------------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by host_suite" "$status_before" "$status_after"
pycache_hits="$(find "$root/tests/extended-mounted" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"

# --- cleanup ------------------------------------------------------------------------------
host_trees_after="$(host_tree_list)"
check_eq "no new extended-mounted host temporary tree remains" "$host_trees_before" "$host_trees_after"
leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if { [ -n "$server" ] && [[ "$cmd" == *"$server"* ]]; } || \
     { [ -n "$mnt" ] && [[ "$cmd" == *"$mnt"* ]]; }; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process naming the server or READY mountpoint"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "xm4 host projection content: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
