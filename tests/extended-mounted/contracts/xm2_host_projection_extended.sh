#!/usr/bin/env bash
# XM2 contract: host projection suite verifies namespace/metadata extended operations,
# permissions, relational READY/DONE/STATS bindings, clean unmount, and no repository writes.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm2_host_projection_extended.sh
#
# The script runs host_suite.sh under a bounded watchdog, captures stdout/stderr/status, parses
# the relayed READY/DONE/STATS fields, checks every exact evidence line and relation, compares
# repository status before/after, and checks cleanup. Any failure exits nonzero; nothing is
# skipped.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
escaped_tmpbase="$(printf '%s' "$tmpbase" | sed 's/[][\.^$*+?(){}|]/\\&/g')"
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
  echo "ok xm2: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm2: $*"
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
check_no_line_prefix() {
  local name="$1" pattern="$2" file1="$3" file2="$4"
  local hits
  hits="$(grep -Eh -- "$pattern" "$file1" "$file2" 2>/dev/null || true)"
  check_eq "$name" "" "$hits"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm2.XXXXXX")" || {
  echo "FAIL xm2: cannot create temporary directory"
  echo "xm2 host projection extended: 0 passed, 1 failed, 1 total"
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
check_no_line_prefix "no FAIL line in stdout or stderr" '^FAIL ' "$out" "$err"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in stdout or stderr" "" "$skip_hits"
check_no_line_prefix "no raw BLOCKED or ERROR line in captured output" '^(BLOCKED|ERROR) ' "$out" "$err"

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
check_eq "READY mountTool" "fusermount3" "${ready[mountTool]:-}"
check_match "READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "$ready_version"
check_match "READY protocol" '^7\.[0-9]+$' "$protocol"
check_bit "READY flags" "${ready[flags]:-}" 8192
check_bit "READY flags2" "${ready[flags2]:-}" 32
check_eq "READY maxStackDepth" "1" "${ready[maxStackDepth]:-}"
check_eq "READY passthrough" "negotiated" "${ready[passthrough]:-}"
check_eq "READY mode" "writable" "${ready[mode]:-}"
check_eq "READY pump" "leanin-iosource" "${ready[pump]:-}"
check_match "READY mountpoint under host temp tree" \
  "^${escaped_tmpbase}/leanin-fuse-extended-mounted-host\\.[A-Za-z0-9]+/run/mnt$" "$mnt"
case "$mnt" in
  "$root"/*) failed "READY mountpoint $mnt is inside the repository" ;;
  *) ok "READY mountpoint is outside the repository" ;;
esac

# --- DONE / STATS / clean-unmount bindings ------------------------------------------------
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

stats_count="$(grep -Ec "^ok ${label}: STATS " "$out" 2>/dev/null || true)"
check_eq "STATS evidence line count" "1" "$stats_count"
stats_line="$(grep -m1 "^ok ${label}: STATS " "$out" || true)"
declare -A stats=()
if parse_kv_payload "$stats_line" "ok ${label}: STATS " stats; then
  ok "STATS line parses as key=value fields"
else
  failed "STATS line does not parse as key=value fields: $(printf '%q' "$stats_line")"
fi
for key in readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod \
           setxattr removexattr fallocate copy_file_range; do
  check_num_ge "STATS $key" "${stats[$key]:-}" 1
done
for key in activeEntries activeHandles openHandles releaseFailures closeFailures readsBacking \
           opensBackingWritable writeThroughFailures fetchFailures; do
  check_num_eq "STATS $key" "${stats[$key]:-}" 0
done

check_line_once "clean-unmount bound to READY mountpoint" \
  "ok ${label}: clean-unmount mountpoint=${mnt} gone=1" "$out"
check_line_once "suite complete" "ok ${label}: suite complete" "$out"

# --- fixture and readdirplus evidence -----------------------------------------------------
for path in / /ext /data /cred; do
  check_line_once "readdirplus ${path}" \
    "ok ${label}: readdirplus path=${path} exact=1 attrs=exact" "$out"
done
check_line_once "fixture mutable" \
  "ok ${label}: fixture path=ext/mutable.txt bytes=25 exact=1" "$out"
check_line_once "fixture readonly" \
  "ok ${label}: fixture path=ext/readonly.txt bytes=26 exact=1" "$out"
check_line_once "fixture perm-0444" \
  "ok ${label}: fixture path=ext/perm-0444.txt bytes=25 exact=1" "$out"
check_line_once "fixture deny" \
  "ok ${label}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm" "$out"
check_line_once "fixture backing" \
  "ok ${label}: fixture path=data/backing.bin size=262144 mode=438" "$out"
check_line_once "fixture cred/owned" \
  "ok ${label}: fixture path=cred/owned.txt bytes=26 mode=420" "$out"
check_line_once "fixture cred/policy" \
  "ok ${label}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm" "$out"

# --- namespace and metadata operations ----------------------------------------------------
check_line_once "symlink" \
  "ok ${label}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk" "$out"
check_line_once "hardlink" \
  "ok ${label}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1" "$out"
check_line_once "mknod" \
  "ok ${label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1" "$out"
check_line_once "fsyncdir" \
  "ok ${label}: fsyncdir paths=root,ext ok=1" "$out"
check_line_once "lseek" \
  "ok ${label}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1" "$out"
check_line_once "statx mutable" \
  "ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact" "$out"
check_line_once "statx cred/owned" \
  "ok ${label}: statx path=cred/owned.txt attrs=exact" "$out"
check_line_once "statx missing" \
  "ok ${label}: statx path=ext/xe-missing errno=2" "$out"

# --- host permission and policy refusals --------------------------------------------------
check_line_once "perm-readonly" \
  "ok ${label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged" "$out"
check_line_once "perm-mode" \
  "ok ${label}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged" "$out"
check_line_once "perm-policy" \
  "ok ${label}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged" "$out"
check_line_once "perm-dir" \
  "ok ${label}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged" "$out"
check_line_once "refusal-state" \
  "ok ${label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged" "$out"

# --- no repository writes -----------------------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by host_suite" "$status_before" "$status_after"
pycache_hits="$(find "$root/tests/extended-mounted" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"

# --- cleanup ------------------------------------------------------------------------------
if grep -Fq 'leanin-fuse-extended-mounted-host.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references an extended-mounted host mount"
else
  ok "mountinfo has no extended-mounted host mount"
fi
if [ -n "$mnt" ] && grep -Fq -- "$mnt" /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references READY mountpoint $mnt"
else
  ok "mountinfo has no entry for READY mountpoint"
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

total=$((pass + fail))
echo "xm2 host projection extended: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
