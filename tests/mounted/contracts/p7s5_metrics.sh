#!/usr/bin/env bash
# P7S5A contract: measurement phase isolation and METRIC record structure/arithmetic.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s5_metrics.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the S5 measurement-phase markers, METRIC records, gate summary
# lines, and clean host state. The timeout is only a watchdog; no elapsed time or absolute
# performance threshold is asserted, only structure, nonnegativity, quantile ordering,
# fixture-size relations, and arithmetic consistency with the printed 3-decimal rounding budget.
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
  echo "ok p7s5a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s5a: $*"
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
check_decimal3() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+\.[0-9]{3}$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected nonnegative 3-decimal number, observed $(printf '%q' "$value")"
  fi
}
check_decimal_rel_ge() {
  local name="$1" lhs="$2" rhs="$3"
  if [[ "$lhs" =~ ^[0-9]+\.[0-9]{3}$ ]] && [[ "$rhs" =~ ^[0-9]+\.[0-9]{3}$ ]] \
      && awk -v a="$lhs" -v b="$rhs" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
    ok "$name: $lhs >= $rhs"
  else
    failed "$name: expected 3-decimal $lhs >= $rhs"
  fi
}
check_num_lt() {
  local name="$1" lhs="$2" rhs="$3"
  if [[ "$lhs" =~ ^[0-9]+$ ]] && [[ "$rhs" =~ ^[0-9]+$ ]] \
      && (( 10#$lhs < 10#$rhs )); then
    ok "$name: $lhs < $rhs"
  else
    failed "$name: expected numeric $lhs < $rhs"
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
check_product() {
  local name="$1" value="$2" left="$3" right="$4"
  if [[ "$value" =~ ^[0-9]+$ ]] && [[ "$left" =~ ^[0-9]+$ ]] \
      && [[ "$right" =~ ^[0-9]+$ ]] && (( 10#$value == 10#$left * 10#$right )); then
    ok "$name: $value == $left * $right"
  else
    failed "$name: expected numeric $value == $left * $right"
  fi
}
check_rate_mib() {
  local name="$1" printed="$2" bytes="$3" elapsed_ns="$4"
  if [[ "$printed" =~ ^[0-9]+\.[0-9]{3}$ ]] \
      && [[ "$bytes" =~ ^[0-9]+$ ]] && [[ "$elapsed_ns" =~ ^[0-9]+$ ]] \
      && awk -v p="$printed" -v b="$bytes" -v ns="$elapsed_ns" 'BEGIN {
           if (b <= 0 || ns <= 0) exit 1;
           e = (b / 1048576.0) / (ns / 1000000000.0);
           d = p - e; if (d < 0) d = -d;
           exit !(d <= 0.002);
         }'; then
    ok "$name: printed=$printed bytes=$bytes elapsed_ns=$elapsed_ns within 0.002"
  else
    failed "$name: printed=$(printf '%q' "$printed") bytes=$(printf '%q' "$bytes") elapsed_ns=$(printf '%q' "$elapsed_ns") outside 0.002"
  fi
}
check_rate_ops() {
  local name="$1" printed="$2" ops="$3" elapsed_ns="$4"
  if [[ "$printed" =~ ^[0-9]+\.[0-9]{3}$ ]] \
      && [[ "$ops" =~ ^[0-9]+$ ]] && [[ "$elapsed_ns" =~ ^[0-9]+$ ]] \
      && awk -v p="$printed" -v o="$ops" -v ns="$elapsed_ns" 'BEGIN {
           if (o <= 0 || ns <= 0) exit 1;
           e = o / (ns / 1000000000.0);
           d = p - e; if (d < 0) d = -d;
           exit !(d <= 0.002);
         }'; then
    ok "$name: printed=$printed ops=$ops elapsed_ns=$elapsed_ns within 0.002"
  else
    failed "$name: printed=$(printf '%q' "$printed") ops=$(printf '%q' "$ops") elapsed_ns=$(printf '%q' "$elapsed_ns") outside 0.002"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s5a-metrics-contract.XXXXXX")" || {
  echo "FAIL p7s5a: cannot create temporary directory"
  echo "p7s5a metrics: 0 passed, 1 failed, 1 total"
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
if [ -f "$out" ] && [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/mounted/run.sh" "$last_line"
check_num_eq "stdout ok host evidence line count" \
  "$(grep -c '^ok host evidence$' "$out" 2>/dev/null || true)" 1
check_num_eq "stdout ok privileged VM passthrough line count" \
  "$(grep -c '^ok privileged VM passthrough$' "$out" 2>/dev/null || true)" 1
check_num_eq "stdout FAIL line count" \
  "$(grep -c '^FAIL ' "$out" 2>/dev/null || true)" 0
check_num_eq "stderr FAIL line count" \
  "$(grep -c '^FAIL ' "$err" 2>/dev/null || true)" 0
check_num_eq "GUEST-PASS mounted-vm line count" \
  "$(grep -c '^GUEST-PASS mounted-vm$' "$out" 2>/dev/null || true)" 1
check_num_eq "raw READY line count" \
  "$(grep -c '^READY ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw STATS line count" \
  "$(grep -c '^STATS ' "$out" 2>/dev/null || true)" 1
check_num_eq "raw DONE line count" \
  "$(grep -c '^DONE ' "$out" 2>/dev/null || true)" 1
check_num_eq "stdout FAIL vm:/ERROR guest line count" \
  "$(grep -cE '^(FAIL vm:|ERROR guest)' "$out" 2>/dev/null || true)" 0
check_num_eq "stderr FAIL vm:/ERROR guest line count" \
  "$(grep -cE '^(FAIL vm:|ERROR guest)' "$err" 2>/dev/null || true)" 0

declare -A kv=()

# --- measurement phase markers and ordering ---------------------------------------------
started_total="$(grep -c '^ok mounted-vm: measurement phase=started ' "$out" 2>/dev/null || true)"
finished_total="$(grep -c '^ok mounted-vm: measurement phase=finished ' "$out" 2>/dev/null || true)"
check_num_eq "measurement phase=started line count" "$started_total" 1
check_num_eq "measurement phase=finished line count" "$finished_total" 1

declare -A phase_started=() phase_finished=()
started_parsed=0
finished_parsed=0
if [ "$started_total" = "1" ]; then
  started_line="$(grep -m1 '^ok mounted-vm: measurement phase=started ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$started_line" "ok mounted-vm: measurement phase=started " phase_started; then
    ok "measurement phase=started parsed"
    started_parsed=1
    check_positive_num "measurement started control-seq" "${phase_started[control-seq]:-}"
    check_eq "measurement started method" "perf_counter_ns" "${phase_started[method]:-}"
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
if [ "$started_parsed" -eq 1 ] && [ "$finished_parsed" -eq 1 ]; then
  check_num_equal_fields "measurement started control-seq == finished control-seq" \
    "${phase_started[control-seq]:-}" "${phase_finished[control-seq]:-}"
fi

# --- METRIC lines: parse all, require phase=measurement and expected categories --------
metric_total="$(grep -c '^ok mounted-vm: METRIC ' "$out" 2>/dev/null || true)"
check_num_eq "METRIC line total count" "$metric_total" 8
declare -A m_count=() m_line=()
while IFS= read -r metric_line; do
  if parse_kv_payload "$metric_line" "ok mounted-vm: METRIC " kv; then
    check_eq "METRIC phase" "measurement" "${kv[phase]:-}"
    metric_key="${kv[kind]:-}:${kv[target]:-}"
    m_count[$metric_key]=$(( ${m_count[$metric_key]:-0} + 1 ))
    m_line[$metric_key]="$metric_line"
  else
    failed "METRIC line unparseable: $metric_line"
  fi
done < <(grep '^ok mounted-vm: METRIC ' "$out" 2>/dev/null || true)

# --- measurement phase isolation and ordering -------------------------------------------
positions="$(awk '
  /^ok mounted-vm: measurement phase=started / { s = NR }
  /^ok mounted-vm: measurement phase=finished / { f = NR }
  /^ok mounted-vm: METRIC / {
    if (mn == 0 || NR < mn) mn = NR
    if (NR > mx) mx = NR
    m++
  }
  END { printf "%d %d %d %d\n", s + 0, f + 0, mn + 0, mx + 0 }
' "$out")"
read -r started_ln finished_ln metric_min_ln metric_max_ln <<< "$positions"
check_lt() {
  local name="$1" lhs="$2" rhs="$3"
  if [[ "$lhs" =~ ^[0-9]+$ ]] && [[ "$rhs" =~ ^[0-9]+$ ]] \
      && (( 10#$lhs > 0 && 10#$rhs > 0 && 10#$lhs < 10#$rhs )); then
    ok "$name: line $lhs < line $rhs"
  else
    failed "$name: expected positive line numbers $lhs < $rhs"
  fi
}
check_lt "measurement started precedes every METRIC line" "$started_ln" "$metric_min_ln"
check_lt "every METRIC line precedes measurement finished" "$metric_max_ln" "$finished_ln"
between_controls="$(awk -v s="$started_ln" -v f="$finished_ln" '
  NR > s && NR < f && /^ok mounted-vm: control / { c++ }
  END { print c + 0 }
' "$out")"
check_num_eq "control lookup line count between measurement markers" "$between_controls" 0

# --- latency METRIC records -------------------------------------------------------------
check_latency_fields() {
  local key="$1" method="$2" path="$3" extra_bytes="$4"
  local label="latency $key"
  check_num_eq "$label line count" "${m_count[$key]:-0}" 1
  if [ "${m_count[$key]:-0}" != "1" ]; then
    return
  fi
  local line="${m_line[$key]}"
  if ! parse_kv_payload "$line" "ok mounted-vm: METRIC " kv; then
    failed "$label line unparseable: $line"
    return
  fi
  check_eq "$label kind" "latency" "${kv[kind]:-}"
  check_eq "$label phase" "measurement" "${kv[phase]:-}"
  check_eq "$label target" "${key#latency:}" "${kv[target]:-}"
  check_eq "$label method" "$method" "${kv[method]:-}"
  check_eq "$label path" "$path" "${kv[path]:-}"
  check_num_eq "$label samples" "${kv[samples]:-}" 100
  check_decimal3 "$label p50_us" "${kv[p50_us]:-}"
  check_decimal3 "$label p95_us" "${kv[p95_us]:-}"
  check_decimal3 "$label mean_us" "${kv[mean_us]:-}"
  check_decimal3 "$label max_us" "${kv[max_us]:-}"
  check_decimal_rel_ge "$label p95_us >= p50_us" "${kv[p95_us]:-}" "${kv[p50_us]:-}"
  check_decimal_rel_ge "$label p50_us >= 0" "${kv[p50_us]:-}" "0.000"
  check_decimal_rel_ge "$label max_us >= p50_us" "${kv[max_us]:-}" "${kv[p50_us]:-}"
  if [ -n "$extra_bytes" ]; then
    check_num_eq "$label bytes" "${kv[bytes]:-}" "$extra_bytes"
    check_eq "$label exact" "1" "${kv[exact]:-}"
  fi
  check_num_eq "$label control-delta" "${kv[control-delta]:-}" 0
}
check_latency_fields "latency:virtual-operation" "stat" "virtual.txt" ""
check_latency_fields "latency:virtual-userspace" "open-read-close" "virtual.txt" 32
check_latency_fields "latency:metadata" "open-read-close" "docs/.metadata.json" 110
check_latency_fields "latency:backing-passthrough" "open-close" "backing.bin" ""

# --- throughput METRIC records ----------------------------------------------------------
check_throughput_fields() {
  local key="$1" path="$2" iterations="$3" bytes="$4" fixture_size="$5"
  local label="throughput $key"
  check_num_eq "$label line count" "${m_count[$key]:-0}" 1
  if [ "${m_count[$key]:-0}" != "1" ]; then
    return
  fi
  local line="${m_line[$key]}"
  if ! parse_kv_payload "$line" "ok mounted-vm: METRIC " kv; then
    failed "$label line unparseable: $line"
    return
  fi
  check_eq "$label kind" "throughput" "${kv[kind]:-}"
  check_eq "$label phase" "measurement" "${kv[phase]:-}"
  check_eq "$label target" "${key#throughput:}" "${kv[target]:-}"
  check_eq "$label path" "$path" "${kv[path]:-}"
  check_eq "$label method" "os.read" "${kv[method]:-}"
  check_num_eq "$label iterations" "${kv[iterations]:-}" "$iterations"
  check_num_eq "$label bytes" "${kv[bytes]:-}" "$bytes"
  check_positive_num "$label elapsed_ns" "${kv[elapsed_ns]:-}"
  check_product "$label bytes == iterations * fixture_size" \
    "${kv[bytes]:-}" "${kv[iterations]:-}" "$fixture_size"
  check_decimal3 "$label mib_per_sec" "${kv[mib_per_sec]:-}"
  check_rate_mib "$label mib_per_sec arithmetic" \
    "${kv[mib_per_sec]:-}" "${kv[bytes]:-}" "${kv[elapsed_ns]:-}"
  check_num_eq "$label control-delta" "${kv[control-delta]:-}" 0
  check_eq "$label exact" "1" "${kv[exact]:-}"
}
check_throughput_fields "throughput:backing-passthrough" "backing.bin" 64 16777216 262144
check_throughput_fields "throughput:virtual-userspace" "virtual.txt" 2000 64000 32

# --- control-throughput METRIC records --------------------------------------------------
check_control_throughput_fields() {
  local key="$1" path="$2"
  local label="control-throughput $key"
  check_num_eq "$label line count" "${m_count[$key]:-0}" 1
  if [ "${m_count[$key]:-0}" != "1" ]; then
    return
  fi
  local line="${m_line[$key]}"
  if ! parse_kv_payload "$line" "ok mounted-vm: METRIC " kv; then
    failed "$label line unparseable: $line"
    return
  fi
  check_eq "$label kind" "control-throughput" "${kv[kind]:-}"
  check_eq "$label phase" "measurement" "${kv[phase]:-}"
  check_eq "$label target" "${key#control-throughput:}" "${kv[target]:-}"
  check_eq "$label path" "$path" "${kv[path]:-}"
  check_eq "$label method" "open-close" "${kv[method]:-}"
  check_num_eq "$label ops" "${kv[ops]:-}" 200
  check_positive_num "$label elapsed_ns" "${kv[elapsed_ns]:-}"
  check_decimal3 "$label ops_per_sec" "${kv[ops_per_sec]:-}"
  check_rate_ops "$label ops_per_sec arithmetic" \
    "${kv[ops_per_sec]:-}" "${kv[ops]:-}" "${kv[elapsed_ns]:-}"
  check_num_eq "$label control-delta" "${kv[control-delta]:-}" 0
}
check_control_throughput_fields "control-throughput:virtual" "virtual.txt"
check_control_throughput_fields "control-throughput:backing" "backing.bin"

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
echo "p7s5a metrics: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
