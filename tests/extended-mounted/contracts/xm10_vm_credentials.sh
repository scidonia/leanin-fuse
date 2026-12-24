#!/usr/bin/env bash
# XM10 contract: the privileged NixOS QEMU guest multi-credential session verifies
# owner/group/other extended-operation permissions and policy denial, leaving denied state
# unchanged and unmounting cleanly.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm10_vm_credentials.sh
#
# The script runs the full gate under a bounded watchdog, captures stdout/stderr/status, checks
# the exact credential evidence lines, binds the raw credentials report READY/DONE/STATS fields,
# checks the VM summary and guest pass markers, and verifies repository/temp/process cleanup.
# Any failure exits nonzero; nothing is skipped.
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
  echo "ok xm10: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm10: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm10.XXXXXX")" || {
  echo "FAIL xm10: cannot create temporary directory"
  echo "xm10 privileged VM credentials: 0 passed, 1 failed, 1 total"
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
check_no_line_prefix "no FAIL line in stdout or stderr" '^FAIL ' "$out" "$err"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in stdout or stderr" "" "$skip_hits"
check_no_line_prefix "no raw BLOCKED or ERROR line in captured output" \
  '^(BLOCKED|ERROR|ERROR-DETAIL) ' "$out" "$err"

# --- 2. credential evidence lines --------------------------------------------------------
check_line_once "cred-owner evidence" \
  "ok extended-vm-credentials: cred-owner user=uid1000/gid100 role=owner read=ok write=ok bytes=23 remote=exact cache=exact xattr-set=1 xattr-get=1 xattr-list=1"
check_line_once "cred-policy evidence" \
  "ok extended-vm-credentials: cred-policy user=uid1000/gid100 path=cred/policy.txt open-errno=1 setxattr-errno=1 getxattr-errno=1 listxattr-errno=1 removexattr-errno=1 unchanged=1"
check_line_once "cred-owner-namespace evidence" \
  "ok extended-vm-credentials: cred-owner-namespace user=uid1000/gid100 symlink=ok mknod=ok hardlink=ok fallocate=ok copy-destination=ok cleanup=1"
check_line_once "cred-group evidence" \
  "ok extended-vm-credentials: cred-group user=uid2000/gid100 role=group read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1"
check_line_once "cred-other evidence" \
  "ok extended-vm-credentials: cred-other user=uid3001/gid3001 role=other read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1"
check_line_once "cred-denied evidence" \
  "ok extended-vm-credentials: cred-denied state=unchanged bytes=unchanged xattrs=unchanged remote=unchanged cache=unchanged"
check_line_once "cred-owner-xattr-remove evidence" \
  "ok extended-vm-credentials: cred-owner-xattr-remove user=uid1000/gid100 remove=1 get-missing-errno=61"

# --- 3. credentials report bindings ------------------------------------------------------
check_eq "report.credentials READY line count" "1" \
  "$(grep -Ec 'report\.credentials:READY ' "$out" 2>/dev/null || true)"
check_eq "report.credentials DONE line count" "1" \
  "$(grep -Ec 'report\.credentials:DONE ' "$out" 2>/dev/null || true)"
check_eq "report.credentials STATS line count" "1" \
  "$(grep -Ec 'report\.credentials:STATS ' "$out" 2>/dev/null || true)"

declare -A cred_ready=()
if load_report_line credentials READY cred_ready; then
  ok "report.credentials READY line parses as key=value fields"
else
  failed "report.credentials READY line missing or unparseable"
fi
declare -A cred_done=()
if load_report_line credentials DONE cred_done; then
  ok "report.credentials DONE line parses as key=value fields"
else
  failed "report.credentials DONE line missing or unparseable"
fi
declare -A cred_stats=()
if load_report_line credentials STATS cred_stats; then
  ok "report.credentials STATS line parses as key=value fields"
else
  failed "report.credentials STATS line missing or unparseable"
fi

check_eq "report.credentials READY mountTool" "fusermount3" "${cred_ready[mountTool]:-}"
check_regex_once "report.credentials READY mountToolVersion dotted" \
  'report\.credentials:READY .* mountToolVersion=[0-9]+(\.[0-9]+)+ '
check_regex_once "report.credentials READY protocol 7.x" \
  'report\.credentials:READY .* protocol=7\.[0-9]+ '
if [[ "${cred_ready[mountToolVersion]:-}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  ok "report.credentials READY mountToolVersion=${cred_ready[mountToolVersion]}"
else
  failed "report.credentials READY mountToolVersion=$(printf '%q' "${cred_ready[mountToolVersion]:-}") is not dotted numeric"
fi
if [[ "${cred_ready[protocol]:-}" =~ ^7\.[0-9]+$ ]]; then
  ok "report.credentials READY protocol=${cred_ready[protocol]}"
else
  failed "report.credentials READY protocol=$(printf '%q' "${cred_ready[protocol]:-}") is not 7.x"
fi
check_eq "report.credentials READY passthrough" "negotiated" "${cred_ready[passthrough]:-}"
check_eq "report.credentials READY mode" "writable" "${cred_ready[mode]:-}"
check_eq "report.credentials READY pump" "leanin-iosource" "${cred_ready[pump]:-}"
check_eq "report.credentials READY mountpoint" "/tmp/wm/run/credentials/mnt" "${cred_ready[mountpoint]:-}"

check_eq "report.credentials DONE status" "ok" "${cred_done[status]:-}"
check_eq "report.credentials DONE cleanUnmount" "ok" "${cred_done[cleanUnmount]:-}"
check_eq "report.credentials DONE mountTool == READY" "${cred_ready[mountTool]:-}" "${cred_done[mountTool]:-}"
check_eq "report.credentials DONE mountToolVersion == READY" \
  "${cred_ready[mountToolVersion]:-}" "${cred_done[mountToolVersion]:-}"
check_eq "report.credentials DONE protocol == READY" \
  "${cred_ready[protocol]:-}" "${cred_done[protocol]:-}"
check_eq "report.credentials DONE mountpoint == READY" \
  "${cred_ready[mountpoint]:-}" "${cred_done[mountpoint]:-}"

check_uint_eq "report.credentials STATS activeEntries" "${cred_stats[activeEntries]:-}" 0
check_uint_eq "report.credentials STATS activeHandles" "${cred_stats[activeHandles]:-}" 0
check_uint_ge "report.credentials STATS permissionRefusals" \
  "${cred_stats[permissionRefusals]:-}" 1
check_uint_eq "report.credentials STATS registerFailures" "${cred_stats[registerFailures]:-}" 0
check_uint_eq "report.credentials STATS readsBacking" "${cred_stats[readsBacking]:-}" 0

# --- 4. vm summary and guest pass --------------------------------------------------------
check_line_once "vm multi-credential summary" \
  "ok vm: multi-credential permissions owner/group/other transitions asserted"
check_regex_once "guest pass marker" '^GUEST-PASS extended-vm$'
check_no_line_prefix "no BLOCKED or ERROR-DETAIL or ERROR line in captured output" \
  '^(BLOCKED|ERROR-DETAIL|ERROR) ' "$out" "$err"

# --- 5. no repository writes and cleanup -------------------------------------------------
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
echo "xm10 privileged VM credentials: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
