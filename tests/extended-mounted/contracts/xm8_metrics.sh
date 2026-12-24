#!/usr/bin/env bash
# XM8 contract: the full mounted extended-operation gate reports host and privileged-VM
# latency/throughput METRIC lines bound to READY, with no fabricated blocked-host kernel metrics.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/extended-mounted/contracts/xm8_metrics.sh
#
# The script runs the full gate under a bounded watchdog, captures stdout/stderr/status, checks
# exact step/host/VM METRIC line counts and schemas, verifies ordered quantiles, maxNs<=elapsedNs
# and throughput rate arithmetic, binds every METRIC line to its session READY fields, checks
# that the blocked host emits no kernel-backing metrics, and verifies repository/temp/process
# cleanup. Any failure exits nonzero; nothing is skipped.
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
  echo "ok xm8: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL xm8: $*"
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
  if [[ "$value" =~ ^[0-9]+$ ]] && [[ "$expected" =~ ^[0-9]+$ ]] &&
     (( 10#$value == 10#$expected )); then
    ok "$name=$value"
  else
    failed "$name: expected numeric $expected, observed $(printf '%q' "$value")"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/x5-contract-xm8.XXXXXX")" || {
  echo "FAIL xm8: cannot create temporary directory"
  echo "xm8 metrics: 0 passed, 1 failed, 1 total"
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
if ! command -v python3 >/dev/null 2>&1; then
  failed "python3 is required to validate METRIC arithmetic"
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

# --- 1. gate completion and steps ---------------------------------------------------------
for step in \
  "ok build writable-projection example" \
  "ok build leanin-fuse-device package" \
  "ok build extended-mounted package" \
  "ok host projection evidence" \
  "ok host passthrough evidence" \
  "ok privileged VM passthrough"; do
  check_line_once "step line" "$step"
done
check_no_line_prefix "no FAIL line in stdout or stderr" '^FAIL ' "$out" "$err"
skip_hits="$(grep -Eih '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null || true)"
check_eq "no skip marker in stdout or stderr" "" "$skip_hits"
check_no_line_prefix "no raw BLOCKED or ERROR line in captured output" '^(BLOCKED|ERROR) ' "$out" "$err"

# --- 2. host METRIC lines ----------------------------------------------------------------
metric_common="METRIC mountTool=fusermount3 mountToolVersion=[0-9]+([.][0-9]+)+ protocol=7[.][0-9]+ pump=leanin-iosource"
latency_tail="elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+"
throughput_tail="elapsedNs=[0-9]+ rateMiBps=[0-9]+[.][0-9]{3}"

check_regex_once "host projection copy_file_range latency METRIC" \
  "^ok extended-mounted-host-projection: ${metric_common} scope=extended-projection op=copy_file_range phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "host projection copy_file_range throughput METRIC" \
  "^ok extended-mounted-host-projection: ${metric_common} scope=extended-projection op=copy_file_range phase=throughput count=256 bytes=1048576 ${throughput_tail}\$"
check_regex_once "host projection getxattr latency METRIC" \
  "^ok extended-mounted-host-projection: ${metric_common} scope=extended-projection op=getxattr phase=latency count=64 bytes=576 ${latency_tail}\$"
check_regex_once "host passthrough copy_file_range latency METRIC" \
  "^ok extended-mounted-host-passthrough: ${metric_common} scope=extended-virtual op=copy_file_range phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "host passthrough copy_file_range throughput METRIC" \
  "^ok extended-mounted-host-passthrough: ${metric_common} scope=extended-virtual op=copy_file_range phase=throughput count=256 bytes=1048576 ${throughput_tail}\$"
check_regex_once "host passthrough getxattr latency METRIC" \
  "^ok extended-mounted-host-passthrough: ${metric_common} scope=extended-virtual op=getxattr phase=latency count=64 bytes=576 ${latency_tail}\$"

host_kernel_hits="$(grep -Ec '^ok extended-mounted-host-[^:]+: METRIC .* scope=kernel-backing-(read|write) ' "$out" 2>/dev/null || true)"
check_eq "host labels emit zero kernel-backing METRIC lines" "0" "$host_kernel_hits"

# --- 3. VM METRIC lines ------------------------------------------------------------------
check_regex_once "VM projection copy_file_range latency METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=extended-projection op=copy_file_range phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "VM projection copy_file_range throughput METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=extended-projection op=copy_file_range phase=throughput count=256 bytes=1048576 ${throughput_tail}\$"
check_regex_once "VM projection getxattr latency METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=extended-projection op=getxattr phase=latency count=64 bytes=576 ${latency_tail}\$"
check_regex_once "VM projection kernel-backing-read latency METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=kernel-backing-read op=read phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "VM projection kernel-backing-read throughput METRIC" \
  "^ok extended-vm-projection: ${metric_common} scope=kernel-backing-read op=read phase=throughput count=64 bytes=262144 ${throughput_tail}\$"
check_regex_once "VM passthrough copy_file_range latency METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=extended-virtual op=copy_file_range phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "VM passthrough copy_file_range throughput METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=extended-virtual op=copy_file_range phase=throughput count=256 bytes=1048576 ${throughput_tail}\$"
check_regex_once "VM passthrough getxattr latency METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=extended-virtual op=getxattr phase=latency count=64 bytes=576 ${latency_tail}\$"
check_regex_once "VM passthrough kernel-backing-write latency METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=kernel-backing-write op=write phase=latency count=64 bytes=262144 ${latency_tail}\$"
check_regex_once "VM passthrough kernel-backing-write throughput METRIC" \
  "^ok extended-vm-passthrough: ${metric_common} scope=kernel-backing-write op=write phase=throughput count=64 bytes=262144 ${throughput_tail}\$"

metric_total="$(grep -Ec ': METRIC ' "$out" 2>/dev/null || true)"
check_eq "total METRIC line count over gate stdout" "16" "$metric_total"

# --- 4. METRIC schema, ordered quantiles, and throughput rate arithmetic -----------------
schema_out="$tmp/metric-schema.tsv"
schema_err="$tmp/metric-schema.err"
: > "$schema_out"
: > "$schema_err"
if ! python3 -B - "$out" > "$schema_out" 2> "$schema_err" <<'PY'
import re
import sys

path = sys.argv[1]
expected_keys = {
    "latency": {
        "mountTool", "mountToolVersion", "protocol", "pump", "scope", "op", "phase",
        "count", "bytes", "elapsedNs", "minNs", "p50Ns", "p95Ns", "p99Ns", "maxNs",
    },
    "throughput": {
        "mountTool", "mountToolVersion", "protocol", "pump", "scope", "op", "phase",
        "count", "bytes", "elapsedNs", "rateMiBps",
    },
}
version_re = re.compile(r"^[0-9]+(\.[0-9]+)+$")
protocol_re = re.compile(r"^7\.[0-9]+$")
rate_re = re.compile(r"^[0-9]+\.[0-9]{3}$")
uint_re = re.compile(r"^[0-9]+$")


def emit(ok, message):
    print(("OK" if ok else "FAIL") + "\t" + message)


with open(path, "r", encoding="utf-8", errors="replace") as handle:
    lines = handle.read().splitlines()

seen = 0
for raw in lines:
    if ": METRIC " not in raw or not raw.startswith("ok "):
        continue
    seen += 1
    prefix, payload = raw.split(": METRIC ", 1)
    label = prefix[3:]
    problems = []
    tokens = payload.split()
    fields = {}
    for token in tokens:
        if "=" not in token:
            problems.append(f"malformed token {token!r}")
            continue
        key, value = token.split("=", 1)
        if key in fields:
            problems.append(f"duplicate field {key}")
        fields[key] = value
    phase = fields.get("phase")
    if phase not in expected_keys:
        problems.append(f"unknown phase {phase!r}")
        keys = set()
    else:
        keys = expected_keys[phase]
    if keys:
        missing = sorted(keys - set(fields))
        extra = sorted(set(fields) - keys)
        if missing:
            problems.append(f"missing fields {missing}")
        if extra:
            problems.append(f"unexpected fields {extra}")
    if fields.get("mountTool") != "fusermount3":
        problems.append(f"mountTool={fields.get('mountTool')!r}")
    if version_re.fullmatch(fields.get("mountToolVersion", "")) is None:
        problems.append(f"mountToolVersion={fields.get('mountToolVersion')!r}")
    if protocol_re.fullmatch(fields.get("protocol", "")) is None:
        problems.append(f"protocol={fields.get('protocol')!r}")
    if fields.get("pump") != "leanin-iosource":
        problems.append(f"pump={fields.get('pump')!r}")
    numeric = {}
    for key in ("count", "bytes", "elapsedNs"):
        value = fields.get(key, "")
        if uint_re.fullmatch(value) is None or int(value) <= 0:
            problems.append(f"{key}={value!r} is not positive numeric")
        else:
            numeric[key] = int(value)
    if phase == "latency":
        quantiles = []
        for key in ("minNs", "p50Ns", "p95Ns", "p99Ns", "maxNs"):
            value = fields.get(key, "")
            if uint_re.fullmatch(value) is None:
                problems.append(f"{key}={value!r} is not numeric")
                quantiles.append(None)
            else:
                quantiles.append(int(value))
        if all(value is not None for value in quantiles):
            if any(quantiles[i] > quantiles[i + 1] for i in range(len(quantiles) - 1)):
                problems.append(f"quantiles not ordered {quantiles}")
            if "elapsedNs" in numeric and quantiles[-1] > numeric["elapsedNs"]:
                problems.append(
                    f"maxNs={quantiles[-1]} exceeds elapsedNs={numeric['elapsedNs']}")
    elif phase == "throughput":
        rate_text = fields.get("rateMiBps", "")
        if rate_re.fullmatch(rate_text) is None:
            problems.append(f"rateMiBps={rate_text!r} is not 3-decimal numeric")
        elif "bytes" in numeric and "elapsedNs" in numeric:
            expected = (numeric["bytes"] * 1_000_000_000) / (numeric["elapsedNs"] * 1048576)
            observed = float(rate_text)
            if abs(observed - expected) > 0.002:
                problems.append(
                    f"rateMiBps={rate_text} differs from {expected:.6f} by more than 0.002")
    scope = fields.get("scope", "")
    op = fields.get("op", "")
    if problems:
        emit(False, f"METRIC {label} scope={scope} op={op} phase={phase}: " + "; ".join(problems))
    else:
        emit(True, f"METRIC {label} scope={scope} op={op} phase={phase} schema/quantiles/rate valid")

if seen != 16:
    emit(False, f"METRIC schema parser saw {seen} lines (expected 16)")
PY
then
  failed "METRIC schema validation script errored: $(cat "$schema_err" 2>/dev/null || true)"
else
  while IFS=$'\t' read -r status msg; do
    [ -n "$status" ] || continue
    if [ "$status" = "OK" ]; then
      ok "$msg"
    else
      failed "$msg"
    fi
  done < "$schema_out"
fi

# --- 5. READY bindings -------------------------------------------------------------------
# Host READY lines are relayed in the gate stdout with the session label prefix.
for label in extended-mounted-host-projection extended-mounted-host-passthrough; do
  ready_count="$(grep -Ec "^ok ${label}: READY " "$out" 2>/dev/null || true)"
  check_eq "$label READY line count" "1" "$ready_count"
  ready_line="$(grep -m1 "^ok ${label}: READY " "$out" || true)"
  declare -A ready_fields=()
  if parse_kv_payload "$ready_line" "ok ${label}: READY " ready_fields; then
    ok "$label READY line parses as key=value fields"
  else
    failed "$label READY line does not parse: $(printf '%q' "$ready_line")"
  fi
  if [ "${ready_fields[mountTool]:-}" = "fusermount3" ]; then
    ok "$label READY mountTool=fusermount3"
  else
    failed "$label READY mountTool=$(printf '%q' "${ready_fields[mountTool]:-}")"
  fi
  if [[ "${ready_fields[mountToolVersion]:-}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    ok "$label READY mountToolVersion=${ready_fields[mountToolVersion]}"
  else
    failed "$label READY mountToolVersion=$(printf '%q' "${ready_fields[mountToolVersion]:-}") is not dotted numeric"
  fi
  if [[ "${ready_fields[protocol]:-}" =~ ^7\.[0-9]+$ ]]; then
    ok "$label READY protocol=${ready_fields[protocol]}"
  else
    failed "$label READY protocol=$(printf '%q' "${ready_fields[protocol]:-}") is not 7.x"
  fi
  bound=0
  bad=0
  while IFS= read -r metric_line; do
    [ -n "$metric_line" ] || continue
    bound=$((bound + 1))
    declare -A metric_fields=()
    if ! parse_kv_payload "$metric_line" "ok ${label}: METRIC " metric_fields; then
      failed "$label METRIC line does not parse: $(printf '%q' "$metric_line")"
      bad=$((bad + 1))
      continue
    fi
    if [ "${metric_fields[mountToolVersion]:-}" != "${ready_fields[mountToolVersion]:-}" ]; then
      failed "$label METRIC mountToolVersion=${metric_fields[mountToolVersion]:-} != READY ${ready_fields[mountToolVersion]:-}"
      bad=$((bad + 1))
    fi
    if [ "${metric_fields[protocol]:-}" != "${ready_fields[protocol]:-}" ]; then
      failed "$label METRIC protocol=${metric_fields[protocol]:-} != READY ${ready_fields[protocol]:-}"
      bad=$((bad + 1))
    fi
  done < <(grep -E "^ok ${label}: METRIC " "$out" 2>/dev/null || true)
  if [ "$bound" -eq 0 ]; then
    failed "$label has no METRIC lines to bind to READY"
  elif [ "$bad" -eq 0 ]; then
    ok "$label METRIC lines bound to READY mountToolVersion/protocol ($bound lines)"
  fi
done

# Raw VM report READY lines printed by the gate: three sessions keyed by report filename and
# mountpoint (projection and passthrough under /tmp/wm/.../projection|passthrough/mnt).
for report in projection passthrough credentials; do
  ready_count="$(grep -Ec "report\\.${report}:READY " "$out" 2>/dev/null || true)"
  check_eq "report.${report} READY line count" "1" "$ready_count"
  ready_line="$(grep -m1 -E "report\\.${report}:READY " "$out" || true)"
  ready_payload="${ready_line#*report.${report}:READY }"
  declare -A vm_ready_fields=()
  if [ -n "$ready_line" ] && parse_kv_tokens "$ready_payload" vm_ready_fields; then
    ok "report.${report} READY line parses as key=value fields"
  else
    failed "report.${report} READY line does not parse: $(printf '%q' "$ready_line")"
  fi
  if [ "${vm_ready_fields[mountTool]:-}" = "fusermount3" ]; then
    ok "report.${report} READY mountTool=fusermount3"
  else
    failed "report.${report} READY mountTool=$(printf '%q' "${vm_ready_fields[mountTool]:-}")"
  fi
  if [[ "${vm_ready_fields[mountToolVersion]:-}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    ok "report.${report} READY mountToolVersion=${vm_ready_fields[mountToolVersion]}"
  else
    failed "report.${report} READY mountToolVersion=$(printf '%q' "${vm_ready_fields[mountToolVersion]:-}") is not dotted numeric"
  fi
  if [[ "${vm_ready_fields[protocol]:-}" =~ ^7\.[0-9]+$ ]]; then
    ok "report.${report} READY protocol=${vm_ready_fields[protocol]}"
  else
    failed "report.${report} READY protocol=$(printf '%q' "${vm_ready_fields[protocol]:-}") is not 7.x"
  fi
  case "$report" in
    projection)
      check_match "report.projection READY mountpoint suffix" '^.*/projection/mnt$' "${vm_ready_fields[mountpoint]:-}"
      vm_proj_version="${vm_ready_fields[mountToolVersion]:-}"
      vm_proj_protocol="${vm_ready_fields[protocol]:-}"
      ;;
    passthrough)
      check_match "report.passthrough READY mountpoint suffix" '^.*/passthrough/mnt$' "${vm_ready_fields[mountpoint]:-}"
      vm_pass_version="${vm_ready_fields[mountToolVersion]:-}"
      vm_pass_protocol="${vm_ready_fields[protocol]:-}"
      ;;
    credentials)
      check_match "report.credentials READY mountpoint prefix" '^/tmp/wm/' "${vm_ready_fields[mountpoint]:-}"
      ;;
  esac
done

bind_vm_metric_label() {
  local label="$1" expected_version="$2" expected_protocol="$3"
  local bound=0 bad=0 metric_line metric_fields
  while IFS= read -r metric_line; do
    [ -n "$metric_line" ] || continue
    bound=$((bound + 1))
    declare -A metric_fields=()
    if ! parse_kv_payload "$metric_line" "ok ${label}: METRIC " metric_fields; then
      failed "$label METRIC line does not parse: $(printf '%q' "$metric_line")"
      bad=$((bad + 1))
      continue
    fi
    if [ "${metric_fields[mountToolVersion]:-}" != "$expected_version" ]; then
      failed "$label METRIC mountToolVersion=${metric_fields[mountToolVersion]:-} != READY $expected_version"
      bad=$((bad + 1))
    fi
    if [ "${metric_fields[protocol]:-}" != "$expected_protocol" ]; then
      failed "$label METRIC protocol=${metric_fields[protocol]:-} != READY $expected_protocol"
      bad=$((bad + 1))
    fi
  done < <(grep -E "^ok ${label}: METRIC " "$out" 2>/dev/null || true)
  if [ "$bound" -eq 0 ]; then
    failed "$label has no METRIC lines to bind to report READY"
  elif [ "$bad" -eq 0 ]; then
    ok "$label METRIC lines bound to report READY mountToolVersion/protocol ($bound lines)"
  fi
}
bind_vm_metric_label "extended-vm-projection" "$vm_proj_version" "$vm_proj_protocol"
bind_vm_metric_label "extended-vm-passthrough" "$vm_pass_version" "$vm_pass_protocol"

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
echo "xm8 metrics: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
