#!/usr/bin/env bash
# XM5 contract: unprivileged host reports the exact backing-registration EPERM blocker bound to
# READY protocol/mountpoint while continuing extended operations, without masking.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm5_host_projection_blocker.sh
#
# The script runs host_suite.sh with an evidence directory, captures stdout/stderr/status,
# inspects the copied server report and the relayed evidence lines, binds the raw BLOCKED line
# and DONE/STATS fields to READY, verifies extended operations follow the blocker on the same
# mount, and checks cleanup and repository status. Any failure exits nonzero; nothing is skipped.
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
  echo "ok xm5: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm5: $*"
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
line_number_exact() {
  local line="$1" file="$2"
  grep -F -n -m 1 -- "$line" "$file" 2>/dev/null | cut -d: -f1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm5.XXXXXX")" || {
  echo "FAIL xm5: cannot create temporary directory"
  echo "xm5 host projection blocker: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
evidence_dir="$tmp/evidence"
report="$evidence_dir/report.projection"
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
    LEANIN_FUSE_EXTENDED_MOUNTED_EVIDENCE_DIR="$evidence_dir" \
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

# --- READY bindings ----------------------------------------------------------------------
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

# --- blocked branch and exact raw report line --------------------------------------------
check_line_once "backing-read-open blocked" \
  "ok ${label}: backing-read-open path=data/backing.bin mode=blocked errno=1 blocked-lines=1 cache=exact remote=exact" "$out"

if [ -f "$report" ]; then
  ok "copied server report exists at $report"
else
  failed "copied server report is absent at $report"
fi
if [ -f "$report" ]; then
  blocked_count="$(grep -c '^BLOCKED ' "$report" 2>/dev/null || true)"
  check_eq "report BLOCKED line count" "1" "$blocked_count"
  blocked_line="$(grep -m1 '^BLOCKED ' "$report" || true)"
  if [[ "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]]; then
    ok "report BLOCKED line matches exact shape"
    blocked_protocol="${BASH_REMATCH[1]}"
    blocked_mountpoint="${BASH_REMATCH[2]}"
    check_eq "report BLOCKED protocol matches READY protocol" "$protocol" "$blocked_protocol"
    check_eq "report BLOCKED mountpoint matches READY mountpoint" "$mnt" "$blocked_mountpoint"
  else
    failed "report BLOCKED line does not match exact shape: $(printf '%q' "$blocked_line")"
  fi
  report_errors="$(grep -E '^(ERROR|ERROR-DETAIL) ' "$report" 2>/dev/null || true)"
  check_eq "report has no ERROR or ERROR-DETAIL line" "" "$report_errors"
fi

# --- structured relayed blocker and no leak/masking --------------------------------------
blocker_line="ok ${label}: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=${protocol} mountpoint=${mnt} blocked-lines=1"
check_line_once "structured relayed blocker bound to READY" "$blocker_line" "$out"
raw_leaks="$(grep -Eh '^(BLOCKED|ERROR) ' "$out" "$err" 2>/dev/null || true)"
check_eq "no raw BLOCKED or ERROR line in stdout or stderr" "" "$raw_leaks"

# --- honest STATS ------------------------------------------------------------------------
stats_count="$(grep -Ec "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
check_eq "STATS evidence line count" "1" "$stats_count"
stats_line="$(grep -m1 "^ok ${label}: STATS " "$out" || true)"
declare -A stats=()
if parse_kv_payload "$stats_line" "ok ${label}: STATS " stats; then
  ok "STATS line parses as key=value fields"
else
  failed "STATS line does not parse as key=value fields: $(printf '%q' "$stats_line")"
fi
for key in registerFailures adapterRegisterFailures; do
  check_num_eq "STATS $key" "${stats[$key]:-}" 1
done
for key in opensBacking kernelOpens kernelCloses readsBacking opensBackingWritable \
           releaseFailures closeFailures activeEntries activeHandles openHandles; do
  check_num_eq "STATS $key" "${stats[$key]:-}" 0
done

# --- continued extended operations after the blocker -------------------------------------
ext_names=()
ext_nums=()
check_ext_line() {
  local name="$1" line="$2"
  check_line_once "$name" "$line" "$out"
  ext_names+=("$name")
  ext_nums+=("$(line_number_exact "$line" "$out")")
}

check_ext_line "perm-readonly" \
  "ok ${label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged"
check_ext_line "symlink" \
  "ok ${label}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk"
check_ext_line "hardlink" \
  "ok ${label}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1"
check_ext_line "mknod" \
  "ok ${label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1"
check_ext_line "fsyncdir" \
  "ok ${label}: fsyncdir paths=root,ext ok=1"
check_ext_line "xattr" \
  "ok ${label}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1"
check_ext_line "xattr-link" \
  "ok ${label}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1"
check_ext_line "fallocate" \
  "ok ${label}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1"
check_ext_line "copy-file-range" \
  "ok ${label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact"
check_ext_line "lseek" \
  "ok ${label}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1"
check_ext_line "statx" \
  "ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact"

backing_read_line="ok ${label}: backing-read-open path=data/backing.bin mode=blocked errno=1 blocked-lines=1 cache=exact remote=exact"
backing_num="$(line_number_exact "$backing_read_line" "$out")"
blocker_num="$(line_number_exact "$blocker_line" "$out")"
check_num_ge "backing-read-open line number" "$backing_num" 1
check_num_ge "blocker line number" "$blocker_num" 1
for i in "${!ext_names[@]}"; do
  ext_num="${ext_nums[$i]}"
  if [[ "$ext_num" =~ ^[0-9]+$ ]] && [[ "$blocker_num" =~ ^[0-9]+$ ]] && \
     (( 10#$ext_num > 10#$blocker_num )); then
    ok "blocker precedes extended operation line ${ext_names[$i]}"
  else
    failed "blocker line ($blocker_num) does not precede ${ext_names[$i]} line ($ext_num)"
  fi
  if [[ "$ext_num" =~ ^[0-9]+$ ]] && [[ "$backing_num" =~ ^[0-9]+$ ]] && \
     (( 10#$ext_num > 10#$backing_num )); then
    ok "backing-read-open precedes extended operation line ${ext_names[$i]}"
  else
    failed "backing-read-open line ($backing_num) does not precede ${ext_names[$i]} line ($ext_num)"
  fi
done

# --- completion and cleanup ---------------------------------------------------------------
done_count="$(grep -Ec "^ok ${label}: DONE " "$out" 2>/dev/null || true)"
check_eq "DONE evidence line count" "1" "$done_count"
done_line="$(grep -m1 "^ok ${label}: DONE " "$out" || true)"
declare -A done_fields=()
if parse_kv_payload "$done_line" "ok ${label}: DONE " done_fields; then
  ok "DONE line parses as key=value fields"
else
  failed "DONE line does not parse as key=value fields: $(printf '%q' "$done_line")"
fi
check_eq "DONE status" "ok" "${done_fields[status]:-}"
check_eq "DONE cleanUnmount" "ok" "${done_fields[cleanUnmount]:-}"
check_eq "DONE mountTool" "fusermount3" "${done_fields[mountTool]:-}"
check_eq "DONE mountToolVersion matches READY" "$ready_version" "${done_fields[mountToolVersion]:-}"
check_eq "DONE protocol matches READY" "$protocol" "${done_fields[protocol]:-}"
check_eq "DONE mountpoint matches READY" "$mnt" "${done_fields[mountpoint]:-}"

check_line_once "clean-unmount bound to READY mountpoint" \
  "ok ${label}: clean-unmount mountpoint=${mnt} gone=1" "$out"
check_line_once "suite complete" "ok ${label}: suite complete" "$out"

if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references an extended-mounted host mount"
else
  ok "mountinfo has no extended-mounted host mount"
fi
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

pycache_hits="$(find "$root/tests/extended-mounted" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by host_suite" "$status_before" "$status_after"

total=$((pass + fail))
echo "xm5 host projection blocker: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
