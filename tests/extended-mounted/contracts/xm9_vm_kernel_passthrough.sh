#!/usr/bin/env bash
# XM9 contract: the privileged NixOS QEMU guest proves kernel backing read and write passthrough
# with exact bytes and balanced STATS while extended operations remain served.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm9_vm_kernel_passthrough.sh
#
# The script runs the full gate under a bounded watchdog, captures stdout/stderr/status, checks
# the guest markers, privileged backing-read/backing-write evidence lines, raw report
# READY/STATS/DONE fields, kernel-backing METRIC lines bound to report READY, continued VM
# extended-operation evidence lines, summary lines, and repository/temp/process cleanup. Any
# failure exits nonzero; nothing is skipped.
set -u
export PYTHONDONTWRITEBYTECODE=1

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"
package_dir="$root/tests/extended-mounted"
server="$package_dir/.lake/build/bin/leanin-fuse-extended-mounted"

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
  echo "ok xm9: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm9: $*"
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
  if [[ "$value" =~ ^[0-9]+$ ]] && [[ "$expected" =~ ^[0-9]+$ ]] &&
     (( 10#$value == 10#$expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}
check_uint_eq() {
  local name="$1" value="$2" expected="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == 10#$expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
  fi
}
check_uint_ge() {
  local name="$1" value="$2" min="$3"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min )); then
    ok "$name=$value (>=$min)"
  else
    failed "$name: expected numeric >=$min, observed $(printf '%q' "$value")"
  fi
}
check_line_once() {
  local name="$1" line="$2"
  local count
  count="$(grep -Fxc -- "$line" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name present exactly once"
  else
    failed "$name: expected exactly one occurrence, observed $count: $(printf '%q' "$line")"
  fi
}
check_regex_once() {
  local name="$1" pattern="$2"
  local count
  count="$(grep -Ec -- "$pattern" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name present exactly once"
  else
    failed "$name: expected exactly one match for /$pattern/, observed $count"
  fi
}
check_no_line_prefix() {
  local name="$1" pattern="$2" file1="$3" file2="$4"
  local hits
  hits="$(grep -Eh -- "$pattern" "$file1" "$file2" 2>/dev/null || true)"
  check_eq "$name" "" "$hits"
}
parse_kv_tokens() {
  local rest="$1" out_name="$2"
  local -n out="$out_name"
  out=()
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
parse_kv_payload() {
  local line="$1" prefix="$2" out_name="$3"
  if [[ "$line" != "$prefix"* ]]; then
    return 1
  fi
  parse_kv_tokens "${line#"$prefix"}" "$out_name"
}
load_report_line() {
  local report="$1" kind="$2" out_name="$3"
  local line payload
  line="$(grep -m1 -E "report\\.${report}:${kind} " "$out" || true)"
  if [ -z "$line" ]; then
    return 1
  fi
  payload="${line#*report.${report}:${kind} }"
  parse_kv_tokens "$payload" "$out_name"
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm9.XXXXXX")" || {
  echo "FAIL xm9: cannot create temporary directory"
  echo "xm9 privileged VM kernel passthrough: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
: > "$out"
: > "$err"

gate="$root/tests/extended-mounted/run.sh"
if [ -f "$gate" ]; then
  ok "full gate exists at $gate"
else
  failed "full gate is absent at $gate"
fi
if ! command -v timeout >/dev/null 2>&1; then
  failed "watchdog timeout command is required to invoke the full gate"
fi

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
gate_trees_before="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-gate.* 2>/dev/null | sort || true)"
xmvm_trees_before="$(ls -d "${tmpbase}"/xmvm.* 2>/dev/null | sort || true)"

run_dispatched=0
run_rc=1
if [ -f "$gate" ] && command -v timeout >/dev/null 2>&1; then
  if cd "$root"; then
    timeout 420 bash tests/extended-mounted/run.sh > "$out" 2> "$err"
    run_rc=$?
    run_dispatched=1
  else
    failed "cannot enter worktree root $root"
  fi
fi

if [ "$run_dispatched" -eq 1 ]; then
  check_num_eq "full gate exit status" "$run_rc" 0
  if [ "$run_rc" -ne 0 ]; then
    echo "--- full gate stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- full gate stderr (tail) ---" >&2
    tail -n 80 "$err" >&2 || true
  fi
else
  failed "full gate invocation was not dispatched"
fi

last_line="$(tail -n 1 "$out" 2>/dev/null || true)"
check_eq "stdout final line" "ok tests/extended-mounted/run.sh" "$last_line"

# --- 1. gate and guest markers -----------------------------------------------------------
check_regex_once "guest kernel config CONFIG_FUSE_FS" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$'
check_regex_once "guest kernel config CONFIG_FUSE_PASSTHROUGH" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$'
check_regex_once "guest device /dev/fuse" '^GUEST-DEVICE /dev/fuse char=1$'
check_regex_once "guest module fuse" '^GUEST-MODULE fuse loaded=1$'
check_regex_once "guest preflight server usage" '^GUEST-PREFLIGHT server-usage-rc=2$'
check_regex_once "guest staged libs and loader" '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*/ld-linux-x86-64[.]so[.]2$'
check_regex_once "guest pass marker" '^GUEST-PASS extended-vm$'
check_regex_once "vm guest status summary" '^ok vm: guest status=0 elapsed=[0-9]+s$'

# --- 2. privileged kernel read passthrough (projection) ----------------------------------
proj_backing_line="ok extended-vm-projection: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact"
check_line_once "projection privileged backing-read-open evidence" "$proj_backing_line"
proj_blocker_hits="$(grep -Ec '^ok extended-vm-projection: blocker ' "$out" 2>/dev/null || true)"
check_eq "projection blocker evidence line count" "0" "$proj_blocker_hits"

check_eq "report.projection READY line count" "1" \
  "$(grep -Ec 'report\.projection:READY ' "$out" 2>/dev/null || true)"
check_eq "report.projection STATS line count" "1" \
  "$(grep -Ec 'report\.projection:STATS ' "$out" 2>/dev/null || true)"
check_eq "report.projection DONE line count" "1" \
  "$(grep -Ec 'report\.projection:DONE ' "$out" 2>/dev/null || true)"

declare -A proj_ready=()
if load_report_line projection READY proj_ready; then
  ok "report.projection READY line parses as key=value fields"
else
  failed "report.projection READY line missing or unparseable"
fi
declare -A proj_stats=()
if load_report_line projection STATS proj_stats; then
  ok "report.projection STATS line parses as key=value fields"
else
  failed "report.projection STATS line missing or unparseable"
fi
declare -A proj_done=()
if load_report_line projection DONE proj_done; then
  ok "report.projection DONE line parses as key=value fields"
else
  failed "report.projection DONE line missing or unparseable"
fi
check_eq "report.projection DONE status" "ok" "${proj_done[status]:-}"
check_eq "report.projection DONE cleanUnmount" "ok" "${proj_done[cleanUnmount]:-}"
check_uint_ge "report.projection STATS opensBacking" "${proj_stats[opensBacking]:-}" 1
check_uint_ge "report.projection STATS kernelOpens" "${proj_stats[kernelOpens]:-}" 1
check_uint_eq "report.projection STATS kernelCloses==kernelOpens" \
  "${proj_stats[kernelCloses]:-}" "${proj_stats[kernelOpens]:-}"
check_uint_eq "report.projection STATS registerFailures" "${proj_stats[registerFailures]:-}" 0
check_uint_eq "report.projection STATS readsBacking" "${proj_stats[readsBacking]:-}" 0
check_uint_eq "report.projection STATS activeEntries" "${proj_stats[activeEntries]:-}" 0
check_uint_eq "report.projection STATS activeHandles" "${proj_stats[activeHandles]:-}" 0

metric_common="METRIC mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ pump=leanin-iosource"
latency_tail="elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+"
throughput_tail="elapsedNs=[0-9]+ rateMiBps=[0-9]+[.][0-9]{3}"

check_regex_once "projection kernel-backing-read latency METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=kernel-backing-read op=read phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "projection kernel-backing-read throughput METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=kernel-backing-read op=read phase=throughput count=64 bytes=262144 ${throughput_tail}\$"

bind_kernel_metric_label() {
  local label="$1" scope="$2" ready_version="$3" ready_protocol="$4"
  local bound=0 bad=0 metric_line
  while IFS= read -r metric_line; do
    [ -n "$metric_line" ] || continue
    bound=$((bound + 1))
    declare -A metric_fields=()
    if ! parse_kv_payload "$metric_line" "ok ${label}: METRIC " metric_fields; then
      failed "$label METRIC line does not parse: $(printf '%q' "$metric_line")"
      bad=$((bad + 1))
      continue
    fi
    if [ "${metric_fields[scope]:-}" != "$scope" ]; then
      failed "$label METRIC scope=${metric_fields[scope]:-} != $scope"
      bad=$((bad + 1))
    fi
    if [ "${metric_fields[mountToolVersion]:-}" != "$ready_version" ]; then
      failed "$label METRIC mountToolVersion=${metric_fields[mountToolVersion]:-} != READY $ready_version"
      bad=$((bad + 1))
    fi
    if [ "${metric_fields[protocol]:-}" != "$ready_protocol" ]; then
      failed "$label METRIC protocol=${metric_fields[protocol]:-} != READY $ready_protocol"
      bad=$((bad + 1))
    fi
  done < <(grep -E "^ok ${label}: METRIC .* scope=${scope} " "$out" 2>/dev/null || true)
  if [ "$bound" -eq 0 ]; then
    failed "$label scope=$scope has no METRIC lines to bind to report READY"
  elif [ "$bad" -eq 0 ]; then
    ok "$label scope=$scope METRIC lines bound to report READY version/protocol ($bound lines)"
  fi
}
bind_kernel_metric_label "extended-vm-projection" "kernel-backing-read" \
  "${proj_ready[mountToolVersion]:-}" "${proj_ready[protocol]:-}"

# --- 3. privileged kernel write passthrough (passthrough) --------------------------------
pt_write_open="ok extended-vm-passthrough: backing-write-open path=backing.txt mode=privileged patch=12 host-exact=1 mounted-exact=1"
pt_write_final="ok extended-vm-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1"
check_line_once "passthrough privileged backing-write-open evidence" "$pt_write_open"
check_line_once "passthrough privileged backing-write-final evidence" "$pt_write_final"
pt_blocker_hits="$(grep -Ec '^ok extended-vm-passthrough: blocker ' "$out" 2>/dev/null || true)"
check_eq "passthrough blocker evidence line count" "0" "$pt_blocker_hits"

check_eq "report.passthrough READY line count" "1" \
  "$(grep -Ec 'report\.passthrough:READY ' "$out" 2>/dev/null || true)"
check_eq "report.passthrough STATS line count" "1" \
  "$(grep -Ec 'report\.passthrough:STATS ' "$out" 2>/dev/null || true)"
check_eq "report.passthrough DONE line count" "1" \
  "$(grep -Ec 'report\.passthrough:DONE ' "$out" 2>/dev/null || true)"

declare -A pt_ready=()
if load_report_line passthrough READY pt_ready; then
  ok "report.passthrough READY line parses as key=value fields"
else
  failed "report.passthrough READY line missing or unparseable"
fi
declare -A pt_stats=()
if load_report_line passthrough STATS pt_stats; then
  ok "report.passthrough STATS line parses as key=value fields"
else
  failed "report.passthrough STATS line missing or unparseable"
fi
declare -A pt_done=()
if load_report_line passthrough DONE pt_done; then
  ok "report.passthrough DONE line parses as key=value fields"
else
  failed "report.passthrough DONE line missing or unparseable"
fi
check_eq "report.passthrough DONE status" "ok" "${pt_done[status]:-}"
check_eq "report.passthrough DONE cleanUnmount" "ok" "${pt_done[cleanUnmount]:-}"
check_uint_ge "report.passthrough STATS opensBacking" "${pt_stats[opensBacking]:-}" 1
check_uint_ge "report.passthrough STATS opensBackingWritable" \
  "${pt_stats[opensBackingWritable]:-}" 1
check_uint_ge "report.passthrough STATS kernelOpens" "${pt_stats[kernelOpens]:-}" 1
check_uint_eq "report.passthrough STATS kernelCloses==kernelOpens" \
  "${pt_stats[kernelCloses]:-}" "${pt_stats[kernelOpens]:-}"
check_uint_eq "report.passthrough STATS registerFailures" "${pt_stats[registerFailures]:-}" 0
check_uint_eq "report.passthrough STATS readsBacking" "${pt_stats[readsBacking]:-}" 0
check_uint_eq "report.passthrough STATS backingWriteRefusals" \
  "${pt_stats[backingWriteRefusals]:-}" 0
check_uint_eq "report.passthrough STATS activeEntries" "${pt_stats[activeEntries]:-}" 0
check_uint_eq "report.passthrough STATS activeHandles" "${pt_stats[activeHandles]:-}" 0

check_regex_once "passthrough kernel-backing-write latency METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=kernel-backing-write op=write phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "passthrough kernel-backing-write throughput METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=kernel-backing-write op=write phase=throughput count=64 bytes=262144 ${throughput_tail}\$"
bind_kernel_metric_label "extended-vm-passthrough" "kernel-backing-write" \
  "${pt_ready[mountToolVersion]:-}" "${pt_ready[protocol]:-}"

# --- 4. extended operations continued in VM ----------------------------------------------
check_vm_session_op_lines() {
  local label="$1"
  local -a lines=(
    "ok ${label}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk"
    "ok ${label}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1"
    "ok ${label}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1"
    "ok ${label}: fsyncdir paths=root,ext ok=1"
    "ok ${label}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1"
    "ok ${label}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1"
    "ok ${label}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1"
    "ok ${label}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact"
    "ok ${label}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1"
    "ok ${label}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact"
    "ok ${label}: statx path=cred/owned.txt attrs=exact"
    "ok ${label}: statx path=ext/xe-missing errno=2"
    "ok ${label}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged"
    "ok ${label}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged"
    "ok ${label}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged"
    "ok ${label}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged"
    "ok ${label}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged"
  )
  local line
  for line in "${lines[@]}"; do
    check_line_once "$label extended-operation evidence" "$line"
  done
}
check_vm_session_op_lines "extended-vm-projection"
check_vm_session_op_lines "extended-vm-passthrough"

# VM session READY/DONE raw report lines printed by the gate for all three guest sessions.
for report in projection passthrough credentials; do
  ready_count="$(grep -Ec "report\\.${report}:READY " "$out" 2>/dev/null || true)"
  done_count="$(grep -Ec "report\\.${report}:DONE " "$out" 2>/dev/null || true)"
  check_eq "report.${report} READY line count for VM session" "1" "$ready_count"
  check_eq "report.${report} DONE line count for VM session" "1" "$done_count"
  declare -A session_ready=()
  if load_report_line "$report" READY session_ready; then
    ok "report.${report} VM session READY parses"
  else
    failed "report.${report} VM session READY missing or unparseable"
  fi
  case "${session_ready[mountpoint]:-}" in
    /tmp/wm/*) ok "report.${report} VM session READY mountpoint=${session_ready[mountpoint]}" ;;
    *) failed "report.${report} VM session READY mountpoint=$(printf '%q' "${session_ready[mountpoint]:-}") is not under /tmp/wm/" ;;
  esac
  declare -A session_done=()
  if load_report_line "$report" DONE session_done; then
    ok "report.${report} VM session DONE parses"
  else
    failed "report.${report} VM session DONE missing or unparseable"
  fi
  check_eq "report.${report} VM session DONE status" "ok" "${session_done[status]:-}"
  check_eq "report.${report} VM session DONE cleanUnmount" "ok" "${session_done[cleanUnmount]:-}"
  case "${session_done[mountpoint]:-}" in
    /tmp/wm/*) ok "report.${report} VM session DONE mountpoint=${session_done[mountpoint]}" ;;
    *) failed "report.${report} VM session DONE mountpoint=$(printf '%q' "${session_done[mountpoint]:-}") is not under /tmp/wm/" ;;
  esac
done

# --- 5. summary and no failure lines -----------------------------------------------------
check_line_once "vm projection summary" \
  "ok vm: privileged projection kernel read passthrough opensBacking/kernelOpens asserted"
check_line_once "vm passthrough summary" \
  "ok vm: privileged passthrough kernel write bytes exact and STATS asserted"
check_no_line_prefix "no FAIL line in stdout or stderr" '^FAIL ' "$out" "$err"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in stdout or stderr" "" "$skip_hits"
check_no_line_prefix "no raw BLOCKED or ERROR line in captured output" '^(BLOCKED|ERROR) ' "$out" "$err"

# --- 6. no repository writes and cleanup -------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1)"
check_eq "git status unchanged by full gate" "$status_before" "$status_after"
pycache_hits="$(find "$package_dir" \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | sort)"
check_eq "no __pycache__ or .pyc under tests/extended-mounted" "" "$pycache_hits"
gate_trees_after="$(ls -d "${tmpbase}"/leanin-fuse-extended-mounted-gate.* 2>/dev/null | sort || true)"
xmvm_trees_after="$(ls -d "${tmpbase}"/xmvm.* 2>/dev/null | sort || true)"
check_eq "no new gate temp tree remains" "$gate_trees_before" "$gate_trees_after"
check_eq "no new xmvm temp tree remains" "$xmvm_trees_before" "$xmvm_trees_after"
mount_hits="$(grep -E 'leanin-fuse-extended-mounted-gate\.|xmvm\.' /proc/self/mountinfo 2>/dev/null || true)"
check_eq "no mounts under gate or xmvm temp prefixes" "" "$mount_hits"

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  case "$cmd" in
    *"$server"*|*"leanin-fuse-extended-mounted-gate."*|*"xmvm."*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -z "$leftover" ]; then
  ok "no leftover server or VM process naming the server or temp prefixes"
else
  failed "leftover server or VM process: $leftover"
fi

total=$((pass + fail))
echo "xm9 privileged VM kernel passthrough: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
