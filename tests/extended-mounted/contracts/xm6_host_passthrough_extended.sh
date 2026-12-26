#!/usr/bin/env bash
# XM6 contract: host passthrough session verifies every extended operation and reports the
# exact EPERM writable-backing blocker while continuing virtual operations.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm6_host_passthrough_extended.sh
#
# The script runs host_suite.sh with an evidence directory, captures stdout/stderr/status, binds
# the passthrough READY/DONE/STATS fields and the raw BLOCKED report line to READY, checks the
# fixture, extended-operation, permission/refusal, blocker ordering, cleanup, and repository
# status. Any failure exits nonzero; nothing is skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
escaped_tmpbase="$(printf '%s' "$tmpbase" | sed 's/[][\.^$*+?(){}|]/\\&/g')"
label="extended-mounted-host-passthrough"
proj_label="extended-mounted-host-projection"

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
  echo "ok xm6: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm6: $*"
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
check_match() {
  local name="$1" pattern="$2" value="$3"
  if [[ "$value" =~ $pattern ]]; then
    ok "$name=$value"
  else
    failed "$name: value $(printf '%q' "$value") does not match /$pattern/"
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
check_bit() {
  local name="$1" value="$2" bit="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( (10#$value & bit) != 0 )); then
    ok "$name=$value (bit $bit set)"
  else
    failed "$name: expected numeric with bit $bit set, observed $(printf '%q' "$value")"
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
is_mounted() {
  local path="$1" line fields
  while IFS= read -r line; do
    read -r -a fields <<< "$line"
    if [ "${fields[4]:-}" = "$path" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm6.XXXXXX")" || {
  echo "FAIL xm6: cannot create temporary directory"
  echo "xm6 host passthrough extended: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
evidence_dir="$tmp/evidence"
report="$evidence_dir/report.passthrough"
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
    tail -n 80 "$out" >&2 || true
    echo "--- host_suite stderr (tail) ---" >&2
    tail -n 80 "$err" >&2 || true
  fi
else
  failed "host_suite invocation was not dispatched"
fi

# --- completion and compatibility --------------------------------------------------------
last_line="$(tail -n 1 "$out" 2>/dev/null || true)"
check_eq "stdout final line" "ok extended-mounted-host: projection evidence verified" "$last_line"
check_line_once "passthrough evidence verified line" \
  "ok extended-mounted-host: passthrough evidence verified" "$out"
fail_hits="$(grep -Eh '^FAIL ' "$out" "$err" 2>/dev/null || true)"
check_eq "no FAIL line in stdout or stderr" "" "$fail_hits"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in stdout or stderr" "" "$skip_hits"
raw_leaks="$(grep -Eh '^(BLOCKED|ERROR) ' "$out" "$err" 2>/dev/null || true)"
check_eq "no raw BLOCKED or ERROR line in captured output" "" "$raw_leaks"

# --- passthrough READY bindings ----------------------------------------------------------
ready_count="$(grep -Ec "^ok ${label}: READY " "$out" 2>/dev/null || true)"
check_eq "passthrough READY evidence line count" "1" "$ready_count"
ready_line="$(grep -m1 "^ok ${label}: READY " "$out" || true)"
declare -A ready=()
if parse_kv_payload "$ready_line" "ok ${label}: READY " ready; then
  ok "passthrough READY line parses as key=value fields"
else
  failed "passthrough READY line does not parse as key=value fields: $(printf '%q' "$ready_line")"
fi
mnt="${ready[mountpoint]:-}"
protocol="${ready[protocol]:-}"
ready_version="${ready[mountToolVersion]:-}"
check_eq "passthrough READY mountTool" "fusermount3" "${ready[mountTool]:-}"
check_match "passthrough READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "$ready_version"
check_match "passthrough READY protocol" '^7\.[0-9]+$' "$protocol"
check_bit "passthrough READY flags" "${ready[flags]:-}" 8192
check_bit "passthrough READY flags2" "${ready[flags2]:-}" 32
check_eq "passthrough READY maxStackDepth" "1" "${ready[maxStackDepth]:-}"
check_eq "passthrough READY passthrough" "negotiated" "${ready[passthrough]:-}"
check_eq "passthrough READY mode" "writable" "${ready[mode]:-}"
check_eq "passthrough READY pump" "leanin-iosource" "${ready[pump]:-}"
check_match "passthrough READY mountpoint under host temp tree" \
  "^${escaped_tmpbase}/leanin-fuse-extended-mounted-host\\.[A-Za-z0-9]+/run-passthrough/mnt$" "$mnt"
case "$mnt" in
  "$root"/*) failed "passthrough mountpoint $mnt is inside the repository" ;;
  *) ok "passthrough mountpoint is outside the repository" ;;
esac

proj_ready_count="$(grep -Ec "^ok ${proj_label}: READY " "$out" 2>/dev/null || true)"
check_eq "projection READY evidence line count" "1" "$proj_ready_count"
proj_ready_line="$(grep -m1 "^ok ${proj_label}: READY " "$out" || true)"
declare -A proj_ready=()
if parse_kv_payload "$proj_ready_line" "ok ${proj_label}: READY " proj_ready; then
  ok "projection READY line parses as key=value fields"
else
  failed "projection READY line does not parse as key=value fields: $(printf '%q' "$proj_ready_line")"
fi
proj_mnt="${proj_ready[mountpoint]:-}"

# --- DONE / STATS / clean-unmount bindings -----------------------------------------------
done_count="$(grep -Ec "^ok ${label}: DONE " "$out" 2>/dev/null || true)"
check_eq "passthrough DONE evidence line count" "1" "$done_count"
done_line="$(grep -m1 "^ok ${label}: DONE " "$out" || true)"
declare -A done_fields=()
if parse_kv_payload "$done_line" "ok ${label}: DONE " done_fields; then
  ok "passthrough DONE line parses as key=value fields"
else
  failed "passthrough DONE line does not parse as key=value fields: $(printf '%q' "$done_line")"
fi
check_eq "DONE status" "ok" "${done_fields[status]:-}"
check_eq "DONE cleanUnmount" "ok" "${done_fields[cleanUnmount]:-}"
check_eq "DONE mountTool" "fusermount3" "${done_fields[mountTool]:-}"
check_eq "DONE mountToolVersion matches READY" "$ready_version" "${done_fields[mountToolVersion]:-}"
check_eq "DONE protocol matches READY" "$protocol" "${done_fields[protocol]:-}"
check_eq "DONE mountpoint matches READY" "$mnt" "${done_fields[mountpoint]:-}"

stats_count="$(grep -Ec "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
check_eq "passthrough STATS evidence line count" "1" "$stats_count"
stats_line="$(grep -m1 "^ok ${label}: STATS " "$out" || true)"
declare -A stats=()
if parse_kv_payload "$stats_line" "ok ${label}: STATS " stats; then
  ok "passthrough STATS line parses as key=value fields"
else
  failed "passthrough STATS line does not parse as key=value fields: $(printf '%q' "$stats_line")"
fi
for key in readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod \
           setxattr removexattr fallocate copy_file_range; do
  check_num_ge "STATS $key" "${stats[$key]:-}" 1
done
for key in activeEntries activeHandles releaseFailures closeFailures readsBacking \
           backingWriteRefusals opensBacking opensBackingWritable kernelOpens kernelCloses; do
  check_num_eq "STATS $key" "${stats[$key]:-}" 0
done
for key in opensVirtual readsVirtual releases metadataRequests writeRequests userspaceWrites \
           deniedOpens registerFailures adapterRegisterFailures; do
  check_num_ge "STATS $key" "${stats[$key]:-}" 1
done
check_line_once "clean-unmount bound to READY mountpoint" \
  "ok ${label}: clean-unmount mountpoint=${mnt} gone=1" "$out"
check_line_once "suite complete" "ok ${label}: suite complete" "$out"

# --- fixture, listings, and readdirplus evidence -----------------------------------------
for path in / /ext /cred /sub; do
  check_line_once "readdirplus ${path}" \
    "ok ${label}: readdirplus path=${path} exact=1 attrs=exact" "$out"
done
check_line_once "fixture ext/mutable.txt" \
  "ok ${label}: fixture path=ext/mutable.txt bytes=25 exact=1" "$out"
check_line_once "fixture ext/readonly.txt" \
  "ok ${label}: fixture path=ext/readonly.txt bytes=26 exact=1" "$out"
check_line_once "fixture ext/perm-0444.txt" \
  "ok ${label}: fixture path=ext/perm-0444.txt bytes=25 exact=1" "$out"
check_line_once "fixture ext/deny.txt" \
  "ok ${label}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm" "$out"
check_line_once "fixture backing.txt" \
  "ok ${label}: fixture path=backing.txt size=262144 mode=438" "$out"
check_line_once "fixture cred/owned.txt" \
  "ok ${label}: fixture path=cred/owned.txt bytes=26 mode=420" "$out"
check_line_once "fixture cred/policy.txt" \
  "ok ${label}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm" "$out"
check_line_once "statx ext/mutable.txt" \
  "ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact" "$out"
check_line_once "statx cred/owned.txt" \
  "ok ${label}: statx path=cred/owned.txt attrs=exact" "$out"
check_line_once "statx ext/xe-missing" \
  "ok ${label}: statx path=ext/xe-missing errno=2" "$out"

# --- extended-operation and permission/refusal evidence ----------------------------------
symlink_line="ok ${label}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk"
hardlink_line="ok ${label}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1"
mknod_line="ok ${label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1"
fsyncdir_line="ok ${label}: fsyncdir paths=root,ext ok=1"
xattr_line="ok ${label}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1"
xattr_link_line="ok ${label}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1"
fallocate_line="ok ${label}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1"
copy_range_line="ok ${label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact"
lseek_line="ok ${label}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1"
perm_readonly_line="ok ${label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged"
perm_mode_line="ok ${label}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged"
perm_policy_line="ok ${label}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged"
perm_dir_line="ok ${label}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged"
refusal_state_line="ok ${label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged"
statx_mutable_line="ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact"
statx_cred_line="ok ${label}: statx path=cred/owned.txt attrs=exact"
statx_missing_line="ok ${label}: statx path=ext/xe-missing errno=2"

check_line_once "symlink" "$symlink_line" "$out"
check_line_once "hardlink" "$hardlink_line" "$out"
check_line_once "mknod" "$mknod_line" "$out"
check_line_once "fsyncdir" "$fsyncdir_line" "$out"
check_line_once "xattr" "$xattr_line" "$out"
check_line_once "xattr-link" "$xattr_link_line" "$out"
check_line_once "fallocate" "$fallocate_line" "$out"
check_line_once "copy-file-range" "$copy_range_line" "$out"
check_line_once "lseek" "$lseek_line" "$out"
check_line_once "perm-readonly" "$perm_readonly_line" "$out"
check_line_once "perm-mode" "$perm_mode_line" "$out"
check_line_once "perm-policy" "$perm_policy_line" "$out"
check_line_once "perm-dir" "$perm_dir_line" "$out"
check_line_once "refusal-state" "$refusal_state_line" "$out"

# --- exact EPERM writable-backing blocker ------------------------------------------------
backing_write_line="ok ${label}: backing-write-open path=backing.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged"
check_line_once "backing-write-open blocked" "$backing_write_line" "$out"
blocker_line="ok ${label}: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=${protocol} mountpoint=${mnt} blocked-lines=1"
check_line_once "structured relayed blocker bound to READY" "$blocker_line" "$out"

if [ -f "$report" ]; then
  ok "copied passthrough server report exists at $report"
else
  failed "copied passthrough server report is absent at $report"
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

# --- blocker and backing-write-open precede the extended-operation lines -----------------
backing_num="$(line_number_exact "$backing_write_line" "$out")"
blocker_num="$(line_number_exact "$blocker_line" "$out")"
check_num_ge "backing-write-open line number" "$backing_num" 1
check_num_ge "blocker line number" "$blocker_num" 1

order_names=(perm-readonly symlink hardlink mknod fsyncdir xattr xattr-link fallocate \
             copy-file-range lseek statx-mutable statx-cred statx-missing)
order_lines=("$perm_readonly_line" "$symlink_line" "$hardlink_line" "$mknod_line" \
             "$fsyncdir_line" "$xattr_line" "$xattr_link_line" "$fallocate_line" \
             "$copy_range_line" "$lseek_line" "$statx_mutable_line" "$statx_cred_line" \
             "$statx_missing_line")
for i in "${!order_names[@]}"; do
  ext_num="$(line_number_exact "${order_lines[$i]}" "$out")"
  if [[ "$ext_num" =~ ^[0-9]+$ ]] && [[ "$blocker_num" =~ ^[0-9]+$ ]] && \
     (( 10#$ext_num > 10#$blocker_num )); then
    ok "blocker precedes extended operation line ${order_names[$i]}"
  else
    failed "blocker line ($blocker_num) does not precede ${order_names[$i]} line ($ext_num)"
  fi
  if [[ "$ext_num" =~ ^[0-9]+$ ]] && [[ "$backing_num" =~ ^[0-9]+$ ]] && \
     (( 10#$ext_num > 10#$backing_num )); then
    ok "backing-write-open precedes extended operation line ${order_names[$i]}"
  else
    failed "backing-write-open line ($backing_num) does not precede ${order_names[$i]} line ($ext_num)"
  fi
done

# --- no repository writes and cleanup ----------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by host_suite" "$status_before" "$status_after"
pycache_hits="$(find "$root/tests/extended-mounted" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"
if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references an extended-mounted host mount"
else
  ok "mountinfo has no extended-mounted host mount"
fi
if [ -n "$proj_mnt" ] && is_mounted "$proj_mnt"; then
  failed "projection mountpoint $proj_mnt is still mounted"
else
  ok "projection mountpoint is not mounted"
fi
if [ -n "$mnt" ] && is_mounted "$mnt"; then
  failed "passthrough mountpoint $mnt is still mounted"
else
  ok "passthrough mountpoint is not mounted"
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
     { [ -n "$mnt" ] && [[ "$cmd" == *"$mnt"* ]]; } || \
     { [ -n "$proj_mnt" ] && [[ "$cmd" == *"$proj_mnt"* ]]; }; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process naming the server or mountpoints"
else
  failed "leftover server process: $leftover"
fi

total=$((pass + fail))
echo "xm6 host passthrough extended: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
