#!/usr/bin/env bash
# P7S5B contract: measurement summary bounds, fixture sizes, mount/protocol/pump report, and
# final balance.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s5_report.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the S5 measurement summary, raw READY/STATS/DONE report lines,
# gate summary lines, and clean host state. The timeout is only a watchdog; no elapsed time or
# absolute performance threshold is asserted.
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
  echo "ok p7s5b: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s5b: $*"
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
check_positive_num() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value > 0 )); then
    ok "$name=$value (>0)"
  else
    failed "$name: expected positive numeric, observed $(printf '%q' "$value")"
  fi
}
check_numeric_field() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected numeric, observed $(printf '%q' "$value")"
  fi
}
check_num_equal_fields() {
  local name="$1" lhs="$2" rhs="$3"
  if [[ "$lhs" =~ ^[0-9]+$ ]] && [[ "$rhs" =~ ^[0-9]+$ ]] \
      && (( 10#$lhs == 10#$rhs )); then
    ok "$name: $lhs == $rhs"
  else
    failed "$name: expected numeric equality between $(printf '%q' "$lhs") and $(printf '%q' "$rhs")"
  fi
}
check_num_sum() {
  local name="$1" total="$2" left="$3" right="$4"
  if [[ "$total" =~ ^[0-9]+$ ]] && [[ "$left" =~ ^[0-9]+$ ]] \
      && [[ "$right" =~ ^[0-9]+$ ]] && (( 10#$total == 10#$left + 10#$right )); then
    ok "$name: $total == $left + $right"
  else
    failed "$name: expected numeric $total == $left + $right"
  fi
}
check_dotted_version() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected dotted numeric version, observed $(printf '%q' "$value")"
  fi
}
check_protocol7() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^7\.[0-9]+$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected 7.<minor>, observed $(printf '%q' "$value")"
  fi
}
check_flags2_passthrough() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]] && (( (10#$value & 32) != 0 )); then
    ok "$name=$value (bit 32 set)"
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
    if [[ "$token" =~ ^([A-Za-z0-9_-]+)=(.*)$ ]]; then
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s5b-report-contract.XXXXXX")" || {
  echo "FAIL p7s5b: cannot create temporary directory"
  echo "p7s5b report: 0 passed, 1 failed, 1 total"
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

# --- gate output boundary lines ---------------------------------------------------------
check_num_eq "stdout FAIL line count" \
  "$(grep -c '^FAIL ' "$out" 2>/dev/null || true)" 0
check_num_eq "stderr FAIL line count" \
  "$(grep -c '^FAIL ' "$err" 2>/dev/null || true)" 0
check_num_eq "GUEST-PASS mounted-vm line count" \
  "$(grep -c '^GUEST-PASS mounted-vm$' "$out" 2>/dev/null || true)" 1
check_num_eq "raw READY line count (boundary)" \
  "$(grep -c '^READY ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw STATS line count (boundary)" \
  "$(grep -c '^STATS ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw DONE line count (boundary)" \
  "$(grep -c '^DONE ' "$out" 2>/dev/null || true)" 1

declare -A kv=() sum=() ready=() stats=() done=() phase_started=() phase_finished=()

# --- measurement phase markers (to bind summary control-seq) ---------------------------
started_total="$(grep -c '^ok mounted-vm: measurement phase=started ' "$out" 2>/dev/null || true)"
finished_total="$(grep -c '^ok mounted-vm: measurement phase=finished ' "$out" 2>/dev/null || true)"
check_num_eq "measurement phase=started line count" "$started_total" 1
check_num_eq "measurement phase=finished line count" "$finished_total" 1
started_parsed=0
finished_parsed=0
if [ "$started_total" = "1" ]; then
  started_line="$(grep -m1 '^ok mounted-vm: measurement phase=started ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$started_line" "ok mounted-vm: measurement phase=started " phase_started; then
    ok "measurement phase=started parsed"
    started_parsed=1
    check_positive_num "measurement started control-seq" "${phase_started[control-seq]:-}"
  else
    failed "measurement phase=started line unparseable: $started_line"
  fi
fi
if [ "$finished_total" = "1" ]; then
  finished_line="$(grep -m1 '^ok mounted-vm: measurement phase=finished ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$finished_line" "ok mounted-vm: measurement phase=finished " phase_finished; then
    ok "measurement phase=finished parsed"
    finished_parsed=1
    check_positive_num "measurement finished control-seq" "${phase_finished[control-seq]:-}"
  else
    failed "measurement phase=finished line unparseable: $finished_line"
  fi
fi

# --- raw READY --------------------------------------------------------------------------
ready_total="$(grep -c '^READY ' "$out" 2>/dev/null || true)"
ready_parsed=0
if [ "$ready_total" = "1" ]; then
  ready_line="$(grep -m1 '^READY ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ready_line" "READY " ready; then
    ok "raw READY parsed"
    ready_parsed=1
  else
    failed "raw READY line unparseable: $ready_line"
  fi
fi

# --- measurement-summary ----------------------------------------------------------------
sum_total="$(grep -c '^ok mounted-vm: measurement-summary ' "$out" 2>/dev/null || true)"
check_num_eq "measurement-summary line count" "$sum_total" 1
sum_parsed=0
if [ "$sum_total" = "1" ]; then
  sum_line="$(grep -m1 '^ok mounted-vm: measurement-summary ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$sum_line" "ok mounted-vm: measurement-summary " sum; then
    ok "measurement-summary parsed"
    sum_parsed=1
  else
    failed "measurement-summary line unparseable: $sum_line"
  fi
else
  failed "measurement-summary: expected exactly one parseable line, observed count $sum_total"
fi

if [ "$sum_parsed" -eq 1 ]; then
  check_eq "measurement-summary phase" "measurement" "${sum[phase]:-}"
  check_positive_num "measurement-summary control-seq-start" "${sum[control-seq-start]:-}"
  check_positive_num "measurement-summary control-seq-end" "${sum[control-seq-end]:-}"
  check_num_equal_fields "measurement-summary control-seq-start == control-seq-end" \
    "${sum[control-seq-start]:-}" "${sum[control-seq-end]:-}"
  if [ "$started_parsed" -eq 1 ]; then
    check_num_equal_fields "measurement-summary control-seq-start matches measurement started" \
      "${sum[control-seq-start]:-}" "${phase_started[control-seq]:-}"
  else
    failed "measurement-summary control-seq-start cannot bind measurement phase=started control-seq"
  fi
  if [ "$finished_parsed" -eq 1 ]; then
    check_num_equal_fields "measurement-summary control-seq-end matches measurement finished" \
      "${sum[control-seq-end]:-}" "${phase_finished[control-seq]:-}"
  else
    failed "measurement-summary control-seq-end cannot bind measurement phase=finished control-seq"
  fi
  check_num_eq "measurement-summary control-delta" "${sum[control-delta]:-}" 0

  check_num_eq "measurement-summary fetches-delta" "${sum[fetches-delta]:-}" 0
  check_num_eq "measurement-summary fetchFailures-delta" "${sum[fetchFailures-delta]:-}" 0
  check_num_eq "measurement-summary metadataPersists-delta" \
    "${sum[metadataPersists-delta]:-}" 0
  check_num_eq "measurement-summary registerFailures-delta" \
    "${sum[registerFailures-delta]:-}" 0
  check_num_eq "measurement-summary releaseFailures-delta" \
    "${sum[releaseFailures-delta]:-}" 0
  check_num_eq "measurement-summary closeFailures-delta" \
    "${sum[closeFailures-delta]:-}" 0
  check_num_eq "measurement-summary deniedOpens-delta" "${sum[deniedOpens-delta]:-}" 0
  check_num_eq "measurement-summary readsBacking-delta" "${sum[readsBacking-delta]:-}" 0

  check_num_eq "measurement-summary opensBacking-delta" \
    "${sum[opensBacking-delta]:-}" 301
  check_num_eq "measurement-summary opensVirtual-delta" \
    "${sum[opensVirtual-delta]:-}" 401
  check_num_eq "measurement-summary releases-delta" "${sum[releases-delta]:-}" 702
  check_num_sum "measurement-summary releases-delta == opensBacking-delta + opensVirtual-delta" \
    "${sum[releases-delta]:-}" "${sum[opensBacking-delta]:-}" "${sum[opensVirtual-delta]:-}"
  check_num_eq "measurement-summary cacheHits-delta" "${sum[cacheHits-delta]:-}" 301
  check_num_equal_fields "measurement-summary cacheHits-delta == opensBacking-delta" \
    "${sum[cacheHits-delta]:-}" "${sum[opensBacking-delta]:-}"
  check_num_ge "measurement-summary readsVirtual-delta" "${sum[readsVirtual-delta]:-}" 2000

  check_num_eq "measurement-summary kernelOpens-delta" "${sum[kernelOpens-delta]:-}" 301
  check_num_eq "measurement-summary kernelCloses-delta" "${sum[kernelCloses-delta]:-}" 301
  check_num_equal_fields "measurement-summary kernelOpens-delta == kernelCloses-delta" \
    "${sum[kernelOpens-delta]:-}" "${sum[kernelCloses-delta]:-}"
  check_num_eq "measurement-summary kernel-balanced" "${sum[kernel-balanced]:-}" 1
  check_num_eq "measurement-summary activeEntries" "${sum[activeEntries]:-}" 0
  check_num_eq "measurement-summary activeHandles" "${sum[activeHandles]:-}" 0
  check_num_eq "measurement-summary fd-leak" "${sum[fd-leak]:-}" 0

  check_eq "measurement-summary mountTool" "fusermount3" "${sum[mountTool]:-}"
  check_dotted_version "measurement-summary mountToolVersion" "${sum[mountToolVersion]:-}"
  check_protocol7 "measurement-summary protocol" "${sum[protocol]:-}"
  check_numeric_field "measurement-summary flags" "${sum[flags]:-}"
  check_numeric_field "measurement-summary flags2" "${sum[flags2]:-}"
  check_flags2_passthrough "measurement-summary flags2 passthrough bit" "${sum[flags2]:-}"
  check_num_eq "measurement-summary maxStackDepth" "${sum[maxStackDepth]:-}" 1
  check_eq "measurement-summary passthrough" "negotiated" "${sum[passthrough]:-}"
  check_eq "measurement-summary pump" "leanin-iosource" "${sum[pump]:-}"
  check_num_eq "measurement-summary readsBacking" "${sum[readsBacking]:-}" 0
  check_num_eq "measurement-summary backing-bytes" "${sum[backing-bytes]:-}" 262144
  check_num_eq "measurement-summary virtual-bytes" "${sum[virtual-bytes]:-}" 32
  check_eq "measurement-summary exact" "1" "${sum[exact]:-}"

  if [ "$ready_parsed" -eq 1 ]; then
    for key in mountTool mountToolVersion protocol flags flags2 maxStackDepth passthrough pump; do
      check_eq "measurement-summary $key binds raw READY" \
        "${ready[$key]:-}" "${sum[$key]:-}"
    done
  else
    failed "measurement-summary mount/protocol/pump fields cannot bind raw READY"
  fi
fi

# --- raw final STATS --------------------------------------------------------------------
stats_total="$(grep -c '^STATS ' "$out" 2>/dev/null || true)"
stats_parsed=0
if [ "$stats_total" = "1" ]; then
  stats_line="$(grep -m1 '^STATS ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$stats_line" "STATS " stats; then
    ok "raw STATS parsed"
    stats_parsed=1
  else
    failed "raw STATS line unparseable: $stats_line"
  fi
fi

if [ "$stats_parsed" -eq 1 ]; then
  check_num_ge "raw STATS opensBacking" "${stats[opensBacking]:-}" 324
  check_num_ge "raw STATS opensVirtual" "${stats[opensVirtual]:-}" 435
  check_num_sum "raw STATS releases == opensBacking + opensVirtual" \
    "${stats[releases]:-}" "${stats[opensBacking]:-}" "${stats[opensVirtual]:-}"
  check_num_ge "raw STATS kernelOpens" "${stats[kernelOpens]:-}" 316
  check_num_equal_fields "raw STATS kernelCloses == kernelOpens" \
    "${stats[kernelCloses]:-}" "${stats[kernelOpens]:-}"
  check_num_eq "raw STATS readsBacking" "${stats[readsBacking]:-}" 0
  check_num_eq "raw STATS scopes" "${stats[scopes]:-}" 6
  check_num_eq "raw STATS scopesNegotiated" "${stats[scopesNegotiated]:-}" 6
  check_num_eq "raw STATS fetches" "${stats[fetches]:-}" 10
  check_num_eq "raw STATS fetchFailures" "${stats[fetchFailures]:-}" 3
  check_num_eq "raw STATS metadataPersists" "${stats[metadataPersists]:-}" 4
  check_num_ge "raw STATS deniedOpens" "${stats[deniedOpens]:-}" 12
  check_num_ge "raw STATS cacheHits" "${stats[cacheHits]:-}" 16
  check_num_eq "raw STATS registerFailures" "${stats[registerFailures]:-}" 0
  check_num_eq "raw STATS releaseFailures" "${stats[releaseFailures]:-}" 0
  check_num_eq "raw STATS closeFailures" "${stats[closeFailures]:-}" 0
  check_num_eq "raw STATS activeEntries" "${stats[activeEntries]:-}" 0
  check_num_eq "raw STATS activeHandles" "${stats[activeHandles]:-}" 0
fi

# --- raw DONE ---------------------------------------------------------------------------
done_total="$(grep -c '^DONE ' "$out" 2>/dev/null || true)"
done_parsed=0
if [ "$done_total" = "1" ]; then
  done_line="$(grep -m1 '^DONE ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$done_line" "DONE " done; then
    ok "raw DONE parsed"
    done_parsed=1
    check_eq "raw DONE status" "ok" "${done[status]:-}"
    check_eq "raw DONE cleanUnmount" "ok" "${done[cleanUnmount]:-}"
  else
    failed "raw DONE line unparseable: $done_line"
  fi
fi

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
echo "p7s5b report: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
