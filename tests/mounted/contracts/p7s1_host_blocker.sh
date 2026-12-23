#!/usr/bin/env bash
# P7S1A contract: the unprivileged host reports the exact backing-open EPERM blocker and
# unmounts cleanly.
#
# Run from the worktree root inside the flake dev shell after building the nested package:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s1_host_blocker.sh
#
# The script invokes `bash tests/mounted/host_blocker.sh` under a watchdog timeout, parses the
# emitted `host-blocker:` summary and `ok host-blocker:` lines as structured key=value fields,
# binds the BLOCKED/DONE/STATS relations to the summary and to each other, and checks mountinfo
# and process leftovers after the script returns. It exits nonzero on any failed assertion.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../../.." && pwd)}"
tmpbase="${TMPDIR:-/tmp}"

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
  echo "ok p7s1a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s1a: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s1a-host-blocker-contract.XXXXXX")" || {
  echo "FAIL p7s1a: cannot create temporary directory"
  echo "p7s1a host blocker: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/host_blocker.out"
err="$tmp/host_blocker.err"

if [ ! -f "$root/tests/mounted/host_blocker.sh" ]; then
  failed "host_blocker script exists at tests/mounted/host_blocker.sh"
else
  ok "host_blocker script present at tests/mounted/host_blocker.sh"
fi

hb_dispatched=0
hb_rc=0
if [ ! -f "$root/tests/mounted/host_blocker.sh" ]; then
  failed "host_blocker dispatch skipped because script is absent"
elif ! command -v timeout >/dev/null 2>&1; then
  failed "watchdog timeout command is required for host_blocker dispatch"
else
  ( cd "$root" && timeout 120 bash tests/mounted/host_blocker.sh ) > "$out" 2> "$err"
  hb_rc=$?
  hb_dispatched=1
fi

if [ "$hb_dispatched" -eq 1 ]; then
  if [ "$hb_rc" -eq 0 ]; then
    ok "host_blocker exits 0"
  else
    first_err="$(grep -m1 . "$err" 2>/dev/null || true)"
    if [ "$hb_rc" -eq 124 ]; then
      failed "host_blocker watchdog timeout after 120s (exit 124)"
    else
      failed "host_blocker exits 0: observed exit $hb_rc${first_err:+ first_stderr=$(printf '%q' "$first_err")}"
    fi
  fi
fi

summary_count="$(grep -c '^host-blocker: ' "$out" 2>/dev/null || true)"
summary_line="$(grep -m1 '^host-blocker: ' "$out" 2>/dev/null || true)"
summary_re='^host-blocker: mountTool=([^ ]+) mountToolVersion=([^ ]+) protocol=([^ ]+) flags=([^ ]+) flags2=([^ ]+) maxStackDepth=([^ ]+) passthrough=([^ ]+) mountpoint=([^ ]+)$'
summary_parsed=0
summary_mount_tool=""
summary_mount_tool_version=""
summary_protocol=""
summary_flags=""
summary_flags2=""
summary_max_stack_depth=""
summary_passthrough=""
summary_mountpoint=""

if [ "$summary_count" = "1" ] && [[ "$summary_line" =~ $summary_re ]]; then
  summary_parsed=1
  summary_mount_tool="${BASH_REMATCH[1]}"
  summary_mount_tool_version="${BASH_REMATCH[2]}"
  summary_protocol="${BASH_REMATCH[3]}"
  summary_flags="${BASH_REMATCH[4]}"
  summary_flags2="${BASH_REMATCH[5]}"
  summary_max_stack_depth="${BASH_REMATCH[6]}"
  summary_passthrough="${BASH_REMATCH[7]}"
  summary_mountpoint="${BASH_REMATCH[8]}"
  ok "host-blocker summary line parsed structurally (count=1)"
else
  failed "host-blocker summary line parsed structurally: count=$summary_count line=$(printf '%q' "$summary_line")"
fi

if [ "$summary_parsed" -eq 1 ]; then
  check_eq "summary.mountTool" "fusermount3" "$summary_mount_tool"
  if [[ "$summary_mount_tool_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)*$ ]]; then
    ok "summary.mountToolVersion=$summary_mount_tool_version is dotted-numeric"
  else
    failed "summary.mountToolVersion: expected dotted-numeric, observed $(printf '%q' "$summary_mount_tool_version")"
  fi
  if [[ "$summary_protocol" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
    if [ "${BASH_REMATCH[1]}" = "7" ]; then
      ok "summary.protocol=$summary_protocol is 7.<minor>"
    else
      failed "summary.protocol: expected major 7, observed $(printf '%q' "$summary_protocol")"
    fi
  else
    failed "summary.protocol: expected 7.<minor>, observed $(printf '%q' "$summary_protocol")"
  fi
  if [[ "$summary_flags" =~ ^[0-9]+$ ]]; then
    ok "summary.flags=$summary_flags is decimal"
  else
    failed "summary.flags: expected decimal, observed $(printf '%q' "$summary_flags")"
  fi
  if [[ "$summary_flags2" =~ ^[0-9]+$ ]]; then
    if (( (summary_flags2 & 32) != 0 )); then
      ok "summary.flags2=$summary_flags2 is decimal and carries FUSE_PASSTHROUGH bit 32"
    else
      failed "summary.flags2=$summary_flags2 does not carry FUSE_PASSTHROUGH bit 32"
    fi
  else
    failed "summary.flags2: expected decimal, observed $(printf '%q' "$summary_flags2")"
  fi
  check_eq "summary.maxStackDepth" "1" "$summary_max_stack_depth"
  check_eq "summary.passthrough" "negotiated" "$summary_passthrough"
  case "$summary_mountpoint" in
    "$tmpbase"/leanin-fuse-mounted-blocker.*/mnt)
      case "$summary_mountpoint" in
        "$root"/*)
          failed "summary.mountpoint: temporary path is inside repository: $summary_mountpoint"
          ;;
        *)
          ok "summary.mountpoint=$summary_mountpoint is a temporary path outside the repository"
          ;;
      esac
      ;;
    *)
      failed "summary.mountpoint: expected temporary path under $tmpbase/leanin-fuse-mounted-blocker.*/mnt, observed $(printf '%q' "$summary_mountpoint")"
      ;;
  esac
else
  failed "summary field assertions: summary did not parse"
fi

# --- echoed BLOCKED line ---------------------------------------------------------------
blocked_count="$(grep -c '^ok host-blocker: BLOCKED ' "$out" 2>/dev/null || true)"
blocked_echo="$(grep -m1 '^ok host-blocker: BLOCKED ' "$out" 2>/dev/null || true)"
blocked_payload="${blocked_echo#ok host-blocker: }"
blocked_re='^BLOCKED phase=([^ ]+) errno=([^ ]+) detail=(.+) mountTool=([^ ]+) protocol=([0-9]+\.[0-9]+) mountpoint=(.+)$'
blocked_parsed=0
blocked_phase=""
blocked_errno=""
blocked_detail=""
blocked_mount_tool=""
blocked_protocol=""
blocked_mountpoint=""
if [ "$blocked_count" = "1" ] && [[ "$blocked_payload" =~ $blocked_re ]]; then
  blocked_parsed=1
  blocked_phase="${BASH_REMATCH[1]}"
  blocked_errno="${BASH_REMATCH[2]}"
  blocked_detail="${BASH_REMATCH[3]}"
  blocked_mount_tool="${BASH_REMATCH[4]}"
  blocked_protocol="${BASH_REMATCH[5]}"
  blocked_mountpoint="${BASH_REMATCH[6]}"
  ok "ok host-blocker BLOCKED line parsed structurally (count=1)"
else
  failed "ok host-blocker BLOCKED line parsed structurally: count=$blocked_count line=$(printf '%q' "$blocked_echo")"
fi
if [ "$blocked_parsed" -eq 1 ]; then
  check_eq "BLOCKED.phase" "backing-open" "$blocked_phase"
  check_eq "BLOCKED.errno" "1" "$blocked_errno"
  check_eq "BLOCKED.detail" "registering backing file for logical id 1 failed: errno 1" "$blocked_detail"
  check_eq "BLOCKED.mountTool" "fusermount3" "$blocked_mount_tool"
  check_eq "BLOCKED.protocol equals summary.protocol" "$summary_protocol" "$blocked_protocol"
  check_eq "BLOCKED.mountpoint equals summary.mountpoint" "$summary_mountpoint" "$blocked_mountpoint"
else
  failed "BLOCKED field assertions: BLOCKED line did not parse"
fi

# --- echoed DONE line ------------------------------------------------------------------
done_count="$(grep -c '^ok host-blocker: DONE ' "$out" 2>/dev/null || true)"
done_echo="$(grep -m1 '^ok host-blocker: DONE ' "$out" 2>/dev/null || true)"
declare -A done_kv=()
done_parsed=0
if [ "$done_count" = "1" ] && parse_kv_payload "$done_echo" "ok host-blocker: DONE " done_kv; then
  done_parsed=1
  ok "ok host-blocker DONE line parsed as structured key=value fields (count=1)"
else
  failed "ok host-blocker DONE line parsed as structured key=value fields: count=$done_count line=$(printf '%q' "$done_echo")"
fi
if [ "$done_parsed" -eq 1 ]; then
  check_eq "DONE.status" "error" "${done_kv[status]:-<missing>}"
  check_eq "DONE.cleanUnmount" "ok" "${done_kv[cleanUnmount]:-<missing>}"
  check_eq "DONE.mountTool equals summary.mountTool" "$summary_mount_tool" "${done_kv[mountTool]:-<missing>}"
  check_eq "DONE.mountToolVersion equals summary.mountToolVersion" "$summary_mount_tool_version" "${done_kv[mountToolVersion]:-<missing>}"
  check_eq "DONE.protocol equals summary.protocol" "$summary_protocol" "${done_kv[protocol]:-<missing>}"
  check_eq "DONE.mountpoint equals summary.mountpoint" "$summary_mountpoint" "${done_kv[mountpoint]:-<missing>}"
else
  failed "DONE field assertions: DONE line did not parse"
fi

# --- echoed STATS line -----------------------------------------------------------------
stats_count="$(grep -c '^ok host-blocker: STATS ' "$out" 2>/dev/null || true)"
stats_echo="$(grep -m1 '^ok host-blocker: STATS ' "$out" 2>/dev/null || true)"
declare -A stats_kv=()
stats_parsed=0
if [ "$stats_count" = "1" ] && parse_kv_payload "$stats_echo" "ok host-blocker: STATS " stats_kv; then
  stats_parsed=1
  ok "ok host-blocker STATS line parsed as structured key=value fields (count=1)"
else
  failed "ok host-blocker STATS line parsed as structured key=value fields: count=$stats_count line=$(printf '%q' "$stats_echo")"
fi
if [ "$stats_parsed" -eq 1 ]; then
  check_eq "STATS.opensBacking" "0" "${stats_kv[opensBacking]:-<missing>}"
  check_eq "STATS.registerFailures" "1" "${stats_kv[registerFailures]:-<missing>}"
  check_eq "STATS.kernelOpens" "0" "${stats_kv[kernelOpens]:-<missing>}"
else
  failed "STATS field assertions: STATS line did not parse"
fi

# --- no mounted-success claim ----------------------------------------------------------
if grep -q 'DONE status=ok' "$out" 2>/dev/null; then
  failed "no DONE status=ok success claim: observed $(grep -m1 'DONE status=ok' "$out")"
else
  ok "no DONE status=ok mounted-success claim present"
fi

# --- mountinfo and process leftovers ----------------------------------------------------
if grep -Fq '/leanin-fuse-mounted-blocker.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo has no temporary mountpoint prefix entry: observed $(grep -Fm1 '/leanin-fuse-mounted-blocker.' /proc/self/mountinfo)"
else
  ok "mountinfo contains no /leanin-fuse-mounted-blocker. entry"
fi

leftover=""
for p in /proc/[0-9]*; do
  pid="${p#/proc/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  if [ -r "$p/cmdline" ]; then
    cmd=""
    while IFS= read -r -d '' arg; do
      cmd+="$arg "
    done < "$p/cmdline" 2>/dev/null || true
    case "$cmd" in
      *'/leanin-fuse-mounted-blocker.'*)
        leftover+=" pid=$pid cmd=$(printf '%q' "$cmd")"
        ;;
    esac
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover server process references the temporary mountpoint prefix"
else
  failed "leftover process references temporary mountpoint prefix:$leftover"
fi

total=$((pass + fail))
echo "p7s1a host blocker: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
