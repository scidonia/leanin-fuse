#!/usr/bin/env bash
# P7S2A contract: the top-level gate runs host evidence and the privileged NixOS QEMU VM pass
# end to end.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s2_run_gate.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, parses the host-evidence block, guest kernel/device markers, raw
# READY/STATS/DONE report lines, guest `ok mounted-vm:` client lines, and asserts the relational
# field bindings, clean exit, and clean host state after the gate returns. The timeout is only a
# watchdog; no elapsed time is asserted.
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
  echo "ok p7s2a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s2a: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s2a-run-gate-contract.XXXXXX")" || {
  echo "FAIL p7s2a: cannot create temporary directory"
  echo "p7s2a vm gate: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run_gate.out"
err="$tmp/run_gate.err"
: > "$out"
: > "$err"

gate_exists=0
if [ -f "$root/tests/mounted/run.sh" ]; then
  ok "tests/mounted/run.sh present at $root/tests/mounted/run.sh"
  gate_exists=1
else
  failed "tests/mounted/run.sh is absent at $root/tests/mounted/run.sh"
fi

gate_dispatched=0
gate_rc=1
if [ "$gate_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/mounted/run.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 900 bash tests/mounted/run.sh > "$out" 2> "$err"
    gate_rc=$?
    gate_dispatched=1
  fi
else
  failed "gate dispatch skipped because tests/mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  if [ "$gate_rc" -eq 0 ]; then
    ok "gate exit status=0"
  else
    failed "gate exit status: expected 0, observed $gate_rc"
    echo "--- tests/mounted/run.sh stdout (tail) ---" >&2
    tail -n 80 "$out" >&2 || true
    echo "--- tests/mounted/run.sh stderr (tail) ---" >&2
    tail -n 120 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

# --- gate exit and summary lines --------------------------------------------------------
if [ -f "$out" ] && [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/mounted/run.sh" "$last_line"

host_ok_count="$(grep -c '^ok host evidence$' "$out" 2>/dev/null || true)"
vm_ok_count="$(grep -c '^ok privileged VM passthrough$' "$out" 2>/dev/null || true)"
check_eq "stdout ok host evidence line count" "1" "$host_ok_count"
check_eq "stdout ok privileged VM passthrough line count" "1" "$vm_ok_count"

fail_out_count="$(grep -c '^FAIL ' "$out" 2>/dev/null || true)"
fail_err_count="$(grep -c '^FAIL ' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL line count" "0" "$fail_out_count"
check_eq "stderr FAIL line count" "0" "$fail_err_count"
if grep -Fq 'FAIL tests/mounted/run.sh' "$out" "$err" 2>/dev/null; then
  failed "FAIL tests/mounted/run.sh marker present in output"
else
  ok "no FAIL tests/mounted/run.sh marker in output"
fi
if grep -Eq '^FAIL vm:|ERROR guest' "$out" "$err" 2>/dev/null; then
  failed "FAIL vm: or ERROR guest line present in output"
else
  ok "no FAIL vm: or ERROR guest line in output"
fi

# --- host evidence (unprivileged blocker branch on target host, privileged branch otherwise) ---
capeff="$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status 2>/dev/null | head -n1 || true)"
is_priv=0
if [ "$EUID" -eq 0 ] && [[ "$capeff" =~ ^[0-9a-fA-F]+$ ]] && (( (16#$capeff & 0x200000) != 0 )); then
  is_priv=1
fi

if [ "$is_priv" -eq 0 ]; then
  ok "host branch=unprivileged (uid=$EUID)"
  summary_count="$(grep -c '^host-blocker: ' "$out" 2>/dev/null || true)"
  summary_line="$(grep -m1 '^host-blocker: ' "$out" 2>/dev/null || true)"
  declare -A summary_kv=()
  summary_parsed=0
  if [ "$summary_count" = "1" ] && parse_kv_payload "$summary_line" "host-blocker: " summary_kv; then
    ok "host-blocker summary parsed"
    summary_parsed=1
  else
    failed "host-blocker summary: expected exactly one parseable summary line, observed count $summary_count"
  fi
  if [ "$summary_parsed" -eq 1 ]; then
    check_eq "host-blocker summary.mountTool" "fusermount3" "${summary_kv[mountTool]:-}"
    check_regex "host-blocker summary.mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${summary_kv[mountToolVersion]:-}"
    check_regex "host-blocker summary.protocol" '^7\.[0-9]+$' "${summary_kv[protocol]:-}"
    check_regex "host-blocker summary.flags" '^[0-9]+$' "${summary_kv[flags]:-}"
    check_bit32 "host-blocker summary.flags2" "${summary_kv[flags2]:-}"
    check_eq "host-blocker summary.maxStackDepth" "1" "${summary_kv[maxStackDepth]:-}"
    check_eq "host-blocker summary.passthrough" "negotiated" "${summary_kv[passthrough]:-}"
    smnt="${summary_kv[mountpoint]:-}"
    case "$smnt" in
      "$root"/*)
        failed "host-blocker summary.mountpoint lies inside repository: $smnt"
        ;;
      "$tmpbase"/leanin-fuse-mounted-blocker.*/mnt)
        ok "host-blocker summary.mountpoint=$smnt"
        ;;
      *)
        failed "host-blocker summary.mountpoint: expected $tmpbase/leanin-fuse-mounted-blocker.*/mnt, observed $(printf '%q' "$smnt")"
        ;;
    esac
  fi

  blocked_count="$(grep -c '^ok host-blocker: BLOCKED ' "$out" 2>/dev/null || true)"
  blocked_line="$(grep -m1 '^ok host-blocker: BLOCKED ' "$out" 2>/dev/null || true)"
  blocked_re='^ok host-blocker: BLOCKED phase=([^ ]+) errno=([^ ]+) detail=(.+) mountTool=([^ ]+) protocol=([^ ]+) mountpoint=(.+)$'
  if [ "$blocked_count" = "1" ] && [[ "$blocked_line" =~ $blocked_re ]]; then
    b_phase="${BASH_REMATCH[1]}"
    b_errno="${BASH_REMATCH[2]}"
    b_detail="${BASH_REMATCH[3]}"
    b_tool="${BASH_REMATCH[4]}"
    b_protocol="${BASH_REMATCH[5]}"
    b_mountpoint="${BASH_REMATCH[6]}"
    check_eq "host-blocker BLOCKED phase" "backing-open" "$b_phase"
    check_eq "host-blocker BLOCKED errno" "1" "$b_errno"
    check_eq "host-blocker BLOCKED detail" \
      "registering backing file for logical id 1 failed: errno 1" "$b_detail"
    check_eq "host-blocker BLOCKED mountTool" "fusermount3" "$b_tool"
    check_eq "host-blocker BLOCKED protocol binds summary" "${summary_kv[protocol]:-}" "$b_protocol"
    check_eq "host-blocker BLOCKED mountpoint binds summary" "${summary_kv[mountpoint]:-}" "$b_mountpoint"
  else
    failed "host-blocker BLOCKED: expected exactly one parseable line, observed count $blocked_count"
  fi

  hb_done_count="$(grep -c '^ok host-blocker: DONE ' "$out" 2>/dev/null || true)"
  hb_done_line="$(grep -m1 '^ok host-blocker: DONE ' "$out" 2>/dev/null || true)"
  declare -A hb_done_kv=()
  hb_done_parsed=0
  if [ "$hb_done_count" = "1" ] && parse_kv_payload "$hb_done_line" "ok host-blocker: DONE " hb_done_kv; then
    ok "host-blocker DONE parsed"
    hb_done_parsed=1
  else
    failed "host-blocker DONE: expected exactly one parseable line, observed count $hb_done_count"
  fi
  if [ "$hb_done_parsed" -eq 1 ]; then
    check_eq "host-blocker DONE status" "error" "${hb_done_kv[status]:-}"
    check_eq "host-blocker DONE cleanUnmount" "ok" "${hb_done_kv[cleanUnmount]:-}"
    check_eq "host-blocker DONE mountTool" "fusermount3" "${hb_done_kv[mountTool]:-}"
    check_eq "host-blocker DONE mountToolVersion binds summary" \
      "${summary_kv[mountToolVersion]:-}" "${hb_done_kv[mountToolVersion]:-}"
    check_eq "host-blocker DONE protocol binds summary" \
      "${summary_kv[protocol]:-}" "${hb_done_kv[protocol]:-}"
    check_eq "host-blocker DONE mountpoint binds summary" \
      "${summary_kv[mountpoint]:-}" "${hb_done_kv[mountpoint]:-}"
  fi

  hb_stats_count="$(grep -c '^ok host-blocker: STATS ' "$out" 2>/dev/null || true)"
  hb_stats_line="$(grep -m1 '^ok host-blocker: STATS ' "$out" 2>/dev/null || true)"
  declare -A hb_stats_kv=()
  hb_stats_parsed=0
  if [ "$hb_stats_count" = "1" ] && parse_kv_payload "$hb_stats_line" "ok host-blocker: STATS " hb_stats_kv; then
    ok "host-blocker STATS parsed"
    hb_stats_parsed=1
  else
    failed "host-blocker STATS: expected exactly one parseable line, observed count $hb_stats_count"
  fi
  if [ "$hb_stats_parsed" -eq 1 ]; then
    check_eq "host-blocker STATS line" \
      "ok host-blocker: STATS opensBacking=0 registerFailures=1 kernelOpens=0" "$hb_stats_line"
    check_eq "host-blocker STATS opensBacking" "0" "${hb_stats_kv[opensBacking]:-}"
    check_eq "host-blocker STATS registerFailures" "1" "${hb_stats_kv[registerFailures]:-}"
    check_eq "host-blocker STATS kernelOpens" "0" "${hb_stats_kv[kernelOpens]:-}"
  fi
else
  ok "host branch=privileged (uid=$EUID)"
  mh_ready_count="$(grep -c '^ok mounted-host: READY ' "$out" 2>/dev/null || true)"
  mh_ready_line="$(grep -m1 '^ok mounted-host: READY ' "$out" 2>/dev/null || true)"
  declare -A mh_ready_kv=()
  mh_ready_parsed=0
  if [ "$mh_ready_count" = "1" ] && parse_kv_payload "$mh_ready_line" "ok mounted-host: READY " mh_ready_kv; then
    ok "mounted-host READY parsed"
    mh_ready_parsed=1
  else
    failed "mounted-host READY: expected exactly one parseable line, observed count $mh_ready_count"
  fi
  if [ "$mh_ready_parsed" -eq 1 ]; then
    check_eq "mounted-host READY mountTool" "fusermount3" "${mh_ready_kv[mountTool]:-}"
    check_regex "mounted-host READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${mh_ready_kv[mountToolVersion]:-}"
    check_regex "mounted-host READY protocol" '^7\.[0-9]+$' "${mh_ready_kv[protocol]:-}"
    check_regex "mounted-host READY flags" '^[0-9]+$' "${mh_ready_kv[flags]:-}"
    check_bit32 "mounted-host READY flags2" "${mh_ready_kv[flags2]:-}"
    check_eq "mounted-host READY maxStackDepth" "1" "${mh_ready_kv[maxStackDepth]:-}"
    check_eq "mounted-host READY passthrough" "negotiated" "${mh_ready_kv[passthrough]:-}"
    check_eq "mounted-host READY pump" "leanin-iosource" "${mh_ready_kv[pump]:-}"
    mh_mnt="${mh_ready_kv[mountpoint]:-}"
    if [[ "$mh_mnt" == /tmp/?* ]]; then
      ok "mounted-host READY mountpoint=$mh_mnt"
    else
      failed "mounted-host READY mountpoint: expected /tmp/... path, observed $(printf '%q' "$mh_mnt")"
    fi
  fi

  mh_stats_count="$(grep -c '^ok mounted-host: STATS ' "$out" 2>/dev/null || true)"
  mh_stats_line="$(grep -m1 '^ok mounted-host: STATS ' "$out" 2>/dev/null || true)"
  declare -A mh_stats_kv=()
  mh_stats_parsed=0
  if [ "$mh_stats_count" = "1" ] && parse_kv_payload "$mh_stats_line" "ok mounted-host: STATS " mh_stats_kv; then
    ok "mounted-host STATS parsed"
    mh_stats_parsed=1
  else
    failed "mounted-host STATS: expected exactly one parseable line, observed count $mh_stats_count"
  fi
  if [ "$mh_stats_parsed" -eq 1 ]; then
    check_eq "mounted-host STATS readsBacking" "0" "${mh_stats_kv[readsBacking]:-}"
    check_eq "mounted-host STATS activeEntries" "0" "${mh_stats_kv[activeEntries]:-}"
    check_eq "mounted-host STATS activeHandles" "0" "${mh_stats_kv[activeHandles]:-}"
  fi

  mh_done_count="$(grep -c '^ok mounted-host: DONE ' "$out" 2>/dev/null || true)"
  mh_done_line="$(grep -m1 '^ok mounted-host: DONE ' "$out" 2>/dev/null || true)"
  declare -A mh_done_kv=()
  mh_done_parsed=0
  if [ "$mh_done_count" = "1" ] && parse_kv_payload "$mh_done_line" "ok mounted-host: DONE " mh_done_kv; then
    ok "mounted-host DONE parsed"
    mh_done_parsed=1
  else
    failed "mounted-host DONE: expected exactly one parseable line, observed count $mh_done_count"
  fi
  if [ "$mh_done_parsed" -eq 1 ]; then
    check_eq "mounted-host DONE status" "ok" "${mh_done_kv[status]:-}"
    check_eq "mounted-host DONE cleanUnmount" "ok" "${mh_done_kv[cleanUnmount]:-}"
    check_eq "mounted-host DONE mountTool" "fusermount3" "${mh_done_kv[mountTool]:-}"
    check_eq "mounted-host DONE mountToolVersion binds READY" \
      "${mh_ready_kv[mountToolVersion]:-}" "${mh_done_kv[mountToolVersion]:-}"
    check_eq "mounted-host DONE protocol binds READY" \
      "${mh_ready_kv[protocol]:-}" "${mh_done_kv[protocol]:-}"
    check_eq "mounted-host DONE mountpoint binds READY" \
      "${mh_ready_kv[mountpoint]:-}" "${mh_done_kv[mountpoint]:-}"
  fi

  mh_clean_count="$(grep -c '^ok mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
  mh_clean_line="$(grep -m1 '^ok mounted-host: clean-unmount ' "$out" 2>/dev/null || true)"
  mh_clean_re='^ok mounted-host: clean-unmount mountpoint=([^ ]+) gone=([^ ]+)$'
  if [ "$mh_clean_count" = "1" ] && [[ "$mh_clean_line" =~ $mh_clean_re ]]; then
    mh_cm="${BASH_REMATCH[1]}"
    mh_cg="${BASH_REMATCH[2]}"
    check_eq "mounted-host clean-unmount mountpoint binds READY" "${mh_ready_kv[mountpoint]:-}" "$mh_cm"
    check_eq "mounted-host clean-unmount gone" "1" "$mh_cg"
  else
    failed "mounted-host clean-unmount: expected exactly one parseable line, observed count $mh_clean_count"
  fi
fi

# --- guest kernel/device proof ----------------------------------------------------------
guest_kernel_fs_count="$(grep -Ec '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' "$out" 2>/dev/null || true)"
guest_kernel_pt_count="$(grep -Ec '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' "$out" 2>/dev/null || true)"
guest_device_count="$(grep -Ec '^GUEST-DEVICE /dev/fuse char=1$' "$out" 2>/dev/null || true)"
guest_module_count="$(grep -Ec '^GUEST-MODULE fuse loaded=1$' "$out" 2>/dev/null || true)"
guest_pass_count="$(grep -Ec '^GUEST-PASS mounted-vm$' "$out" 2>/dev/null || true)"
check_eq "GUEST-KERNEL-CONFIG CONFIG_FUSE_FS line count" "1" "$guest_kernel_fs_count"
check_eq "GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH line count" "1" "$guest_kernel_pt_count"
check_eq "GUEST-DEVICE /dev/fuse char=1 line count" "1" "$guest_device_count"
check_eq "GUEST-MODULE fuse loaded=1 line count" "1" "$guest_module_count"
check_eq "GUEST-PASS mounted-vm line count" "1" "$guest_pass_count"

# --- raw server report READY/STATS/DONE -------------------------------------------------
r_ready_count="$(grep -c '^READY ' "$out" 2>/dev/null || true)"
r_stats_count="$(grep -c '^STATS ' "$out" 2>/dev/null || true)"
r_done_count="$(grep -c '^DONE ' "$out" 2>/dev/null || true)"
check_eq "raw READY line count" "1" "$r_ready_count"
check_eq "raw STATS line count" "1" "$r_stats_count"
check_eq "raw DONE line count" "1" "$r_done_count"

r_ready_line="$(grep -m1 '^READY ' "$out" 2>/dev/null || true)"
declare -A ready_kv=()
r_ready_parsed=0
if [ "$r_ready_count" = "1" ] && parse_kv_payload "$r_ready_line" "READY " ready_kv; then
  ok "raw READY parsed"
  r_ready_parsed=1
else
  failed "raw READY: expected exactly one parseable line, observed count $r_ready_count"
fi
if [ "$r_ready_parsed" -eq 1 ]; then
  check_eq "raw READY mountTool" "fusermount3" "${ready_kv[mountTool]:-}"
  check_regex "raw READY mountToolVersion" '^[0-9]+(\.[0-9]+)+$' "${ready_kv[mountToolVersion]:-}"
  check_regex "raw READY protocol" '^7\.[0-9]+$' "${ready_kv[protocol]:-}"
  check_regex "raw READY flags" '^[0-9]+$' "${ready_kv[flags]:-}"
  check_bit32 "raw READY flags2" "${ready_kv[flags2]:-}"
  check_eq "raw READY maxStackDepth" "1" "${ready_kv[maxStackDepth]:-}"
  check_eq "raw READY passthrough" "negotiated" "${ready_kv[passthrough]:-}"
  check_eq "raw READY pump" "leanin-iosource" "${ready_kv[pump]:-}"
  check_regex "raw READY pid" '^[0-9]+$' "${ready_kv[pid]:-}"
  rp_mnt="${ready_kv[mountpoint]:-}"
  if [[ "$rp_mnt" == /tmp/?* ]]; then
    ok "raw READY mountpoint=$rp_mnt"
  else
    failed "raw READY mountpoint: expected /tmp/... path, observed $(printf '%q' "$rp_mnt")"
  fi
fi

r_stats_line="$(grep -m1 '^STATS ' "$out" 2>/dev/null || true)"
declare -A stats_kv=()
r_stats_parsed=0
if [ "$r_stats_count" = "1" ] && parse_kv_payload "$r_stats_line" "STATS " stats_kv; then
  ok "raw STATS parsed"
  r_stats_parsed=1
else
  failed "raw STATS: expected exactly one parseable line, observed count $r_stats_count"
fi
if [ "$r_stats_parsed" -eq 1 ]; then
  check_num_eq "raw STATS readsBacking" "${stats_kv[readsBacking]:-}" 0
  check_num_ge "raw STATS opensBacking" "${stats_kv[opensBacking]:-}" 1
  check_num_ge "raw STATS opensVirtual" "${stats_kv[opensVirtual]:-}" 1
  check_num_ge "raw STATS readsVirtual" "${stats_kv[readsVirtual]:-}" 1
  check_num_ge "raw STATS kernelOpens" "${stats_kv[kernelOpens]:-}" 1
  stat_ko="${stats_kv[kernelOpens]:-}"
  stat_kc="${stats_kv[kernelCloses]:-}"
  if [[ "$stat_ko" =~ ^[0-9]+$ ]] && [[ "$stat_kc" =~ ^[0-9]+$ ]] && (( 10#$stat_kc == 10#$stat_ko )); then
    ok "raw STATS kernelCloses=$stat_kc equals kernelOpens=$stat_ko"
  else
    failed "raw STATS kernelCloses: observed $(printf '%q' "$stat_kc"), kernelOpens $(printf '%q' "$stat_ko")"
  fi
  check_num_eq "raw STATS activeEntries" "${stats_kv[activeEntries]:-}" 0
  check_num_eq "raw STATS activeHandles" "${stats_kv[activeHandles]:-}" 0
  check_num_eq "raw STATS registerFailures" "${stats_kv[registerFailures]:-}" 0
  check_num_eq "raw STATS releaseFailures" "${stats_kv[releaseFailures]:-}" 0
  check_num_eq "raw STATS closeFailures" "${stats_kv[closeFailures]:-}" 0
  check_num_ge "raw STATS scopes" "${stats_kv[scopes]:-}" 1
  check_num_ge "raw STATS scopesNegotiated" "${stats_kv[scopesNegotiated]:-}" 1
  check_num_ge "raw STATS fetches" "${stats_kv[fetches]:-}" 1
  check_num_ge "raw STATS metadataLoads" "${stats_kv[metadataLoads]:-}" 1
  check_num_ge "raw STATS metadataPersists" "${stats_kv[metadataPersists]:-}" 1
fi

r_done_line="$(grep -m1 '^DONE ' "$out" 2>/dev/null || true)"
declare -A done_kv=()
r_done_parsed=0
if [ "$r_done_count" = "1" ] && parse_kv_payload "$r_done_line" "DONE " done_kv; then
  ok "raw DONE parsed"
  r_done_parsed=1
else
  failed "raw DONE: expected exactly one parseable line, observed count $r_done_count"
fi
if [ "$r_done_parsed" -eq 1 ]; then
  check_eq "raw DONE status" "ok" "${done_kv[status]:-}"
  check_eq "raw DONE cleanUnmount" "ok" "${done_kv[cleanUnmount]:-}"
  check_eq "raw DONE pid binds READY" "${ready_kv[pid]:-}" "${done_kv[pid]:-}"
  check_eq "raw DONE mountTool binds READY" "${ready_kv[mountTool]:-}" "${done_kv[mountTool]:-}"
  check_eq "raw DONE mountToolVersion binds READY" \
    "${ready_kv[mountToolVersion]:-}" "${done_kv[mountToolVersion]:-}"
  check_eq "raw DONE protocol binds READY" "${ready_kv[protocol]:-}" "${done_kv[protocol]:-}"
  check_eq "raw DONE mountpoint binds READY" "${ready_kv[mountpoint]:-}" "${done_kv[mountpoint]:-}"
fi

# --- guest mounted content evidence -----------------------------------------------------
g_listing_count="$(grep -c '^ok mounted-vm: listing ' "$out" 2>/dev/null || true)"
g_listing_line="$(grep -m1 '^ok mounted-vm: listing ' "$out" 2>/dev/null || true)"
g_listing_re='^ok mounted-vm: listing root=([0-9]+) docs=([0-9]+) alias=([0-9]+)$'
if [ "$g_listing_count" = "1" ] && [[ "$g_listing_line" =~ $g_listing_re ]]; then
  gl_root="${BASH_REMATCH[1]}"
  gl_docs="${BASH_REMATCH[2]}"
  gl_alias="${BASH_REMATCH[3]}"
  check_num_eq "guest listing root entries" "$gl_root" 10
  check_num_eq "guest listing docs entries" "$gl_docs" 2
  check_num_eq "guest listing alias entries" "$gl_alias" 2
else
  failed "guest listing: expected exactly one parseable line, observed count $g_listing_count"
fi

check_guest_file_line() {
  local kind="$1" expected_path="$2" expected_bytes="$3"
  local count line re path bytes exact
  count="$(grep -c "^ok mounted-vm: $kind " "$out" 2>/dev/null || true)"
  line="$(grep -m1 "^ok mounted-vm: $kind " "$out" 2>/dev/null || true)"
  re="^ok mounted-vm: $kind path=([^ ]+) bytes=([0-9]+) exact=([0-9]+)\$"
  if [ "$count" = "1" ] && [[ "$line" =~ $re ]]; then
    path="${BASH_REMATCH[1]}"
    bytes="${BASH_REMATCH[2]}"
    exact="${BASH_REMATCH[3]}"
    check_eq "guest $kind path" "$expected_path" "$path"
    check_num_eq "guest $kind bytes" "$bytes" "$expected_bytes"
    check_eq "guest $kind exact" "1" "$exact"
  else
    failed "guest $kind line: expected exactly one parseable line, observed count $count"
  fi
}
check_guest_file_line "backing" "backing.bin" 262144
check_guest_file_line "virtual" "virtual.txt" 32
check_guest_file_line "shadow" "shadowed.txt" 25
check_guest_file_line "readme" "docs/readme.txt" 31
check_guest_file_line "remap" "alias/readme.txt" 31

g_meta_count="$(grep -c '^ok mounted-vm: metadata ' "$out" 2>/dev/null || true)"
g_meta_line="$(grep -m1 '^ok mounted-vm: metadata ' "$out" 2>/dev/null || true)"
g_meta_re='^ok mounted-vm: metadata path=([^ ]+) version=([^ ]+) generated-for=([^ ]+) exact=([^ ]+)$'
if [ "$g_meta_count" = "1" ] && [[ "$g_meta_line" =~ $g_meta_re ]]; then
  gm_path="${BASH_REMATCH[1]}"
  gm_version="${BASH_REMATCH[2]}"
  gm_genfor="${BASH_REMATCH[3]}"
  gm_exact="${BASH_REMATCH[4]}"
  check_eq "guest metadata path" "docs/.metadata.json" "$gm_path"
  check_eq "guest metadata version" "1" "$gm_version"
  check_eq "guest metadata generated-for" "uid=0,gid=0" "$gm_genfor"
  check_eq "guest metadata exact" "1" "$gm_exact"
else
  failed "guest metadata: expected exactly one parseable line, observed count $g_meta_count"
fi

g_metaremap_count="$(grep -c '^ok mounted-vm: metadata-remap ' "$out" 2>/dev/null || true)"
g_metaremap_line="$(grep -m1 '^ok mounted-vm: metadata-remap ' "$out" 2>/dev/null || true)"
g_metaremap_re='^ok mounted-vm: metadata-remap path=([^ ]+) version=([^ ]+) exact=([^ ]+)$'
if [ "$g_metaremap_count" = "1" ] && [[ "$g_metaremap_line" =~ $g_metaremap_re ]]; then
  gmr_path="${BASH_REMATCH[1]}"
  gmr_version="${BASH_REMATCH[2]}"
  gmr_exact="${BASH_REMATCH[3]}"
  check_eq "guest metadata-remap path" "alias/.metadata.json" "$gmr_path"
  check_eq "guest metadata-remap version" "1" "$gmr_version"
  check_eq "guest metadata-remap exact" "1" "$gmr_exact"
else
  failed "guest metadata-remap: expected exactly one parseable line, observed count $g_metaremap_count"
fi

g_ready_count="$(grep -c '^ok mounted-vm: READY ' "$out" 2>/dev/null || true)"
g_ready_line="$(grep -m1 '^ok mounted-vm: READY ' "$out" 2>/dev/null || true)"
declare -A guest_ready_kv=()
g_ready_parsed=0
if [ "$g_ready_count" = "1" ] && parse_kv_payload "$g_ready_line" "ok mounted-vm: READY " guest_ready_kv; then
  ok "guest mounted READY parsed"
  g_ready_parsed=1
else
  failed "guest mounted READY: expected exactly one parseable line, observed count $g_ready_count"
fi
if [ "$g_ready_parsed" -eq 1 ]; then
  for key in mountTool mountToolVersion protocol flags flags2 maxStackDepth passthrough pump mountpoint; do
    check_eq "guest READY $key binds raw READY" "${ready_kv[$key]:-}" "${guest_ready_kv[$key]:-}"
  done
fi

g_done_count="$(grep -c '^ok mounted-vm: DONE ' "$out" 2>/dev/null || true)"
g_done_line="$(grep -m1 '^ok mounted-vm: DONE ' "$out" 2>/dev/null || true)"
declare -A guest_done_kv=()
g_done_parsed=0
if [ "$g_done_count" = "1" ] && parse_kv_payload "$g_done_line" "ok mounted-vm: DONE " guest_done_kv; then
  ok "guest mounted DONE parsed"
  g_done_parsed=1
else
  failed "guest mounted DONE: expected exactly one parseable line, observed count $g_done_count"
fi
if [ "$g_done_parsed" -eq 1 ]; then
  check_eq "guest DONE status" "ok" "${guest_done_kv[status]:-}"
  check_eq "guest DONE cleanUnmount" "ok" "${guest_done_kv[cleanUnmount]:-}"
  for key in mountTool mountToolVersion protocol mountpoint; do
    check_eq "guest DONE $key binds raw DONE" "${done_kv[$key]:-}" "${guest_done_kv[$key]:-}"
  done
fi

g_clean_count="$(grep -c '^ok mounted-vm: clean-unmount ' "$out" 2>/dev/null || true)"
g_clean_line="$(grep -m1 '^ok mounted-vm: clean-unmount ' "$out" 2>/dev/null || true)"
g_clean_re='^ok mounted-vm: clean-unmount mountpoint=([^ ]+) gone=([^ ]+)$'
if [ "$g_clean_count" = "1" ] && [[ "$g_clean_line" =~ $g_clean_re ]]; then
  gc_mnt="${BASH_REMATCH[1]}"
  gc_gone="${BASH_REMATCH[2]}"
  check_eq "guest clean-unmount mountpoint binds raw READY" "${ready_kv[mountpoint]:-}" "$gc_mnt"
  check_eq "guest clean-unmount gone" "1" "$gc_gone"
else
  failed "guest clean-unmount: expected exactly one parseable line, observed count $g_clean_count"
fi

g_complete_count="$(grep -c '^ok mounted-vm: suite complete$' "$out" 2>/dev/null || true)"
check_eq "guest suite complete line count" "1" "$g_complete_count"

# --- clean host state after the gate returns --------------------------------------------
if grep -Fq '/leanin-fuse-mounted-gate.' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references /leanin-fuse-mounted-gate."
else
  ok "no mountinfo entry references /leanin-fuse-mounted-gate."
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  case "$cmd" in
    *"/leanin-fuse-mounted-gate."*|*"/bin/run-"*"-vm"*)
      leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
      ;;
  esac
done
if [ -z "$leftover" ]; then
  ok "no leftover gate or VM process"
else
  failed "leftover gate or VM process: $leftover"
fi

total=$((pass + fail))
echo "p7s2a vm gate: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
