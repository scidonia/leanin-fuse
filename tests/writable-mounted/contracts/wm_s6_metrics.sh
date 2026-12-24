#!/usr/bin/env bash
# WM18 contract: host and VM METRIC schema, arithmetic, required scopes, and blocked-kernel absence.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/writable-mounted/contracts/wm_s6_metrics.sh
#
# The script invokes `timeout 1200 bash tests/writable-mounted/run.sh` from the worktree root,
# captures stdout and stderr, and asserts gate completion and seven steps, required host and
# relayed VM METRIC lines, schema and READY binding, arithmetic and fixture sizes, blocked
# host kernel-passthrough absence, and post-exit cleanup. Any mismatch exits nonzero; nothing
# is skipped.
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
  echo "ok wm18: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL wm18: $*"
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
field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}
check_exact_line() {
  local name="$1" line="$2"
  local count
  count="$(grep -Fxc -- "$line" "$out" 2>/dev/null || true)"
  if [ "$count" = "1" ]; then
    ok "$name line count=1"
  else
    failed "$name: expected exactly one line $(printf '%q' "$line"), observed count $count"
  fi
}
check_regex_count() {
  local name="$1" regex="$2" expected="$3"
  local count
  count="$(grep -Ec -- "$regex" "$out" 2>/dev/null || true)"
  if [ "$count" = "$expected" ]; then
    ok "$name count=$count"
  else
    failed "$name: expected $expected line(s) matching /$regex/, observed $count"
  fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/wm18-metrics-contract.XXXXXX")" || {
  echo "FAIL wm18: cannot create temporary directory"
  echo "wm18 metrics: 0 passed, 1 failed, 1 total"
  exit 1
}
out="$tmp/run.out"
err="$tmp/run.err"
preexist="$tmp/wmvm.preexist"
: > "$out"
: > "$err"
: > "$preexist"
for d in /tmp/wmvm.*; do
  [ -e "$d" ] && printf '%s\n' "$d" >> "$preexist"
done

gate_exists=0
if [ -f "$root/tests/writable-mounted/run.sh" ]; then
  ok "tests/writable-mounted/run.sh present at $root/tests/writable-mounted/run.sh"
  gate_exists=1
else
  failed "tests/writable-mounted/run.sh is absent at $root/tests/writable-mounted/run.sh"
fi

gate_dispatched=0
gate_rc=1
if [ "$gate_exists" -eq 1 ]; then
  if ! command -v timeout >/dev/null 2>&1; then
    failed "watchdog timeout command is required to dispatch tests/writable-mounted/run.sh"
  elif ! cd "$root"; then
    failed "cannot enter worktree root $root"
  else
    timeout 1200 bash tests/writable-mounted/run.sh > "$out" 2> "$err"
    gate_rc=$?
    gate_dispatched=1
  fi
else
  failed "gate dispatch skipped because tests/writable-mounted/run.sh is absent"
fi

if [ "$gate_dispatched" -eq 1 ]; then
  if [ "$gate_rc" -eq 0 ]; then
    ok "gate exit status=0"
  else
    failed "gate exit status: expected 0, observed $gate_rc"
    echo "--- tests/writable-mounted/run.sh stdout (tail) ---" >&2
    tail -n 120 "$out" >&2 || true
    echo "--- tests/writable-mounted/run.sh stderr (tail) ---" >&2
    tail -n 160 "$err" >&2 || true
  fi
else
  failed "gate invocation was not dispatched"
fi

metric_lines() {
  grep -E '^(ok writable-mounted-host[^:]*: METRIC |vm-session writable-vm[^ ]* METRIC )' "$out" 2>/dev/null || true
}

# --- 1. gate completion and seven steps --------------------------------------------------
if [ -s "$out" ]; then
  last_line="$(tail -n 1 "$out")"
else
  last_line=""
fi
check_eq "stdout final line" "ok tests/writable-mounted/run.sh" "$last_line"
for step in "ok build writable-projection example" "ok build leanin-fuse-device package" \
            "ok build writable-mounted package" "ok host projection evidence" \
            "ok host passthrough evidence" "ok privileged VM passthrough" \
            "ok scope audit"; do
  check_exact_line "gate step $step" "$step"
done
fail_out_count="$(grep -c '^FAIL ' "$out" 2>/dev/null || true)"
fail_err_count="$(grep -c '^FAIL ' "$err" 2>/dev/null || true)"
check_eq "stdout FAIL line count" "0" "$fail_out_count"
check_eq "stderr FAIL line count" "0" "$fail_err_count"
if grep -Eq '^ERROR ' "$out" "$err" 2>/dev/null; then
  failed "ERROR line present in captured gate output"
else
  ok "no ERROR line in captured gate output"
fi
if grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$out" "$err" 2>/dev/null; then
  failed "skip marker present in captured gate output"
else
  ok "no skip marker in captured gate output"
fi
if grep -Eq '^BLOCKED ' "$out" 2>/dev/null; then
  failed "raw BLOCKED line leaked into gate stdout"
else
  ok "no raw BLOCKED line in gate stdout"
fi

# --- 2. required METRIC scopes and counts ------------------------------------------------
latency_re='count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+$'
throughput_re='count=[0-9]+ bytes=[0-9]+ elapsedNs=[0-9]+ rateMiBps=[0-9]+\.[0-9]{3}$'
common_re='mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ pump=leanin-iosource'
check_regex_count "host projection latency METRIC" \
  "^ok writable-mounted-host: METRIC ${common_re} scope=projection-userspace op=write phase=latency ${latency_re}" 1
check_regex_count "host projection throughput METRIC" \
  "^ok writable-mounted-host: METRIC ${common_re} scope=projection-userspace op=write phase=throughput ${throughput_re}" 1
check_regex_count "host passthrough latency METRIC" \
  "^ok writable-mounted-host-passthrough: METRIC ${common_re} scope=passthrough-virtual op=write phase=latency ${latency_re}" 1
check_regex_count "host passthrough throughput METRIC" \
  "^ok writable-mounted-host-passthrough: METRIC ${common_re} scope=passthrough-virtual op=write phase=throughput ${throughput_re}" 1
check_regex_count "VM projection latency METRIC" \
  "^vm-session writable-vm METRIC ${common_re} scope=projection-userspace op=write phase=latency ${latency_re}" 1
check_regex_count "VM projection throughput METRIC" \
  "^vm-session writable-vm METRIC ${common_re} scope=projection-userspace op=write phase=throughput ${throughput_re}" 1
check_regex_count "VM passthrough virtual latency METRIC" \
  "^vm-session writable-vm-passthrough METRIC ${common_re} scope=passthrough-virtual op=write phase=latency ${latency_re}" 1
check_regex_count "VM passthrough virtual throughput METRIC" \
  "^vm-session writable-vm-passthrough METRIC ${common_re} scope=passthrough-virtual op=write phase=throughput ${throughput_re}" 1
check_regex_count "VM kernel-passthrough latency METRIC" \
  "^vm-session writable-vm-passthrough METRIC ${common_re} scope=kernel-passthrough op=write phase=latency ${latency_re}" 1
check_regex_count "VM kernel-passthrough throughput METRIC" \
  "^vm-session writable-vm-passthrough METRIC ${common_re} scope=kernel-passthrough op=write phase=throughput ${throughput_re}" 1
check_regex_count "host kernel-passthrough METRIC absence" \
  '^ok [^:]+: METRIC .* scope=kernel-passthrough ' 0
check_exact_line "host passthrough blocked write-open evidence" \
  "ok writable-mounted-host-passthrough: backing-write-open path=backing.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged"
metric_total="$(metric_lines | wc -l | tr -d ' ')"
check_eq "total METRIC line count" "10" "$metric_total"

# --- 3. schema and READY binding ---------------------------------------------------------
metric_index=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  metric_index=$((metric_index + 1))
  problems=""
  mount_tool="$(field_value mountTool "$line")"
  version="$(field_value mountToolVersion "$line")"
  protocol="$(field_value protocol "$line")"
  pump="$(field_value pump "$line")"
  scope="$(field_value scope "$line")"
  op="$(field_value op "$line")"
  phase="$(field_value phase "$line")"
  count="$(field_value count "$line")"
  bytes="$(field_value bytes "$line")"
  elapsed="$(field_value elapsedNs "$line")"
  rate="$(field_value rateMiBps "$line")"
  [ "$mount_tool" = "fusermount3" ] || problems="${problems}mountTool=${mount_tool};"
  [[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || problems="${problems}mountToolVersion=${version};"
  [[ "$protocol" =~ ^7\.[0-9]+$ ]] || problems="${problems}protocol=${protocol};"
  [ "$pump" = "leanin-iosource" ] || problems="${problems}pump=${pump};"
  [ "$op" = "write" ] || problems="${problems}op=${op};"
  case "$scope" in
    projection-userspace|passthrough-virtual|kernel-passthrough) ;;
    *) problems="${problems}scope=${scope};" ;;
  esac
  if [[ "$count" =~ ^[0-9]+$ ]] && (( 10#$count > 0 )); then :; else problems="${problems}count=${count};"; fi
  if [[ "$bytes" =~ ^[0-9]+$ ]] && (( 10#$bytes > 0 )); then :; else problems="${problems}bytes=${bytes};"; fi
  if [[ "$elapsed" =~ ^[0-9]+$ ]] && (( 10#$elapsed > 0 )); then :; else problems="${problems}elapsedNs=${elapsed};"; fi
  if [ "$phase" = "latency" ]; then
    qmin="$(field_value minNs "$line")"
    q50="$(field_value p50Ns "$line")"
    q95="$(field_value p95Ns "$line")"
    q99="$(field_value p99Ns "$line")"
    qmax="$(field_value maxNs "$line")"
    if [[ "$qmin" =~ ^[0-9]+$ ]] && [[ "$q50" =~ ^[0-9]+$ ]] && [[ "$q95" =~ ^[0-9]+$ ]] \
       && [[ "$q99" =~ ^[0-9]+$ ]] && [[ "$qmax" =~ ^[0-9]+$ ]]; then
      if (( 10#$qmin > 10#$q50 || 10#$q50 > 10#$q95 || 10#$q95 > 10#$q99 || 10#$q99 > 10#$qmax )); then
        problems="${problems}latency-quantiles-unordered;"
      fi
      if [[ "$elapsed" =~ ^[0-9]+$ ]] && (( 10#$qmax > 10#$elapsed )); then
        problems="${problems}maxNs=${qmax}>elapsedNs=${elapsed};"
      fi
    else
      problems="${problems}latency-quantiles-missing;"
    fi
  elif [ "$phase" = "throughput" ]; then
    [[ "$rate" =~ ^[0-9]+\.[0-9]{3}$ ]] || problems="${problems}rateMiBps=${rate};"
  else
    problems="${problems}phase=${phase};"
  fi
  line_kind="vm"
  line_label="$(printf '%s\n' "$line" | awk '{print $2}')"
  case "$line" in
    "ok writable-mounted-host"*": METRIC "*)
      line_kind="host"
      line_label="${line#ok }"
      line_label="${line_label%%:*}"
      ready_line="$(grep -m1 "^ok ${line_label}: READY " "$out" 2>/dev/null || true)"
      if [ -z "$ready_line" ]; then
        problems="${problems}READY-missing-for-${line_label};"
      else
        ready_version="$(field_value mountToolVersion "$ready_line")"
        ready_protocol="$(field_value protocol "$ready_line")"
        [ "$version" = "$ready_version" ] || problems="${problems}mountToolVersion=${version}!=READY-${ready_version};"
        [ "$protocol" = "$ready_protocol" ] || problems="${problems}protocol=${protocol}!=READY-${ready_protocol};"
      fi
      ;;
  esac
  if [ -z "$problems" ]; then
    ok "METRIC[$metric_index] ${line_kind} ${line_label} scope=${scope} phase=${phase} schema"
  else
    failed "METRIC[$metric_index] ${line_kind} ${line_label} scope=${scope} phase=${phase} schema: ${problems}"
  fi
done < <(metric_lines)

# --- 4. arithmetic and fixture sizes -----------------------------------------------------
while IFS= read -r line; do
  [ -n "$line" ] || continue
  phase="$(field_value phase "$line")"
  [ "$phase" = "throughput" ] || continue
  scope="$(field_value scope "$line")"
  bytes="$(field_value bytes "$line")"
  elapsed="$(field_value elapsedNs "$line")"
  rate="$(field_value rateMiBps "$line")"
  target="$(printf '%s\n' "$line" | awk '{print $1, $2}')"
  if [[ "$bytes" =~ ^[0-9]+$ ]] && [[ "$elapsed" =~ ^[0-9]+$ ]] && (( 10#$elapsed > 0 )) \
     && [[ "$rate" =~ ^[0-9]+\.[0-9]{3}$ ]]; then
    if awk -v r="$rate" -v b="$bytes" -v e="$elapsed" 'BEGIN { comp = b * 1000000000.0 / (e * 1048576.0); d = r - comp; if (d < 0) d = -d; exit !(d <= 0.002) }'; then
      ok "throughput rate arithmetic ${target} scope=${scope} rateMiBps=${rate}"
    else
      failed "throughput rate arithmetic ${target} scope=${scope}: rateMiBps=${rate} differs from bytes=${bytes}*1e9/(elapsedNs=${elapsed}*1048576) by more than 0.002"
    fi
  else
    failed "throughput rate arithmetic ${target} scope=${scope}: non-numeric or non-positive operands bytes=${bytes} elapsedNs=${elapsed} rateMiBps=${rate}"
  fi
done < <(metric_lines)

patch_line="$(grep -m1 -E '^vm-session writable-vm-passthrough backing-write-open path=backing\.txt mode=privileged patch=[0-9]+ host-exact=1 mounted-exact=1$' "$out" 2>/dev/null || true)"
patchlen=""
if [ -n "$patch_line" ]; then
  patchlen="$(field_value patch "$patch_line")"
fi
if [ -n "$patchlen" ] && [[ "$patchlen" =~ ^[0-9]+$ ]] && (( 10#$patchlen > 0 )); then
  ok "privileged kernel patch header length derived from relayed evidence patch=${patchlen}"
else
  failed "privileged kernel patch header length unavailable from relayed backing-write-open evidence"
fi
# The kernel metrics repeatedly write the full backing fixture bytes, so each write payload is
# the length of the backing fixture (the initial bytes with the patch prefix applied).
kernel_payload_len="$(python3 - "$root/tests/writable-mounted/client_driver.py" <<'PY'
import ast
import re
import sys
text = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r"^PASSTHROUGH_BACKING_INITIAL\s*=\s*(b\".*\"|b'.*')$", text, re.M)
if match:
    print(len(ast.literal_eval(match.group(1))))
PY
)"
if [ -n "$kernel_payload_len" ] && [[ "$kernel_payload_len" =~ ^[0-9]+$ ]] && (( 10#$kernel_payload_len > 0 )); then
  ok "privileged kernel metric payload length derived from backing fixture payloadlen=${kernel_payload_len}"
else
  failed "privileged kernel metric payload length unavailable from backing fixture definition"
fi

while IFS= read -r line; do
  [ -n "$line" ] || continue
  scope="$(field_value scope "$line")"
  phase="$(field_value phase "$line")"
  count="$(field_value count "$line")"
  bytes="$(field_value bytes "$line")"
  target="$(printf '%s\n' "$line" | awk '{print $1, $2}')"
  relation_ok=1
  detail=""
  case "$scope" in
    projection-userspace|passthrough-virtual)
      if [ "$phase" = "latency" ]; then
        [ "$count" = "64" ] && [ "$bytes" = "262144" ] || { relation_ok=0; detail="expected count=64 bytes=262144"; }
      elif [ "$phase" = "throughput" ]; then
        [ "$count" = "512" ] && [ "$bytes" = "2097152" ] || { relation_ok=0; detail="expected count=512 bytes=2097152"; }
      else
        relation_ok=0; detail="unexpected phase=${phase}"
      fi
      ;;
    kernel-passthrough)
      if [[ "$count" =~ ^[0-9]+$ ]] && (( 10#$count > 0 )) \
         && [[ "$bytes" =~ ^[0-9]+$ ]] && [ -n "$kernel_payload_len" ] \
         && [[ "$kernel_payload_len" =~ ^[0-9]+$ ]] \
         && (( 10#$bytes == 10#$count * 10#$kernel_payload_len )); then
        :
      else
        relation_ok=0; detail="expected bytes=count*payloadlen with positive count (count=${count} bytes=${bytes} payloadlen=${kernel_payload_len})"
      fi
      ;;
    *)
      relation_ok=0; detail="unexpected scope=${scope}"
      ;;
  esac
  if [ "$relation_ok" -eq 1 ]; then
    ok "fixture relation ${target} scope=${scope} phase=${phase} count=${count} bytes=${bytes}"
  else
    failed "fixture relation ${target} scope=${scope} phase=${phase}: ${detail} (observed count=${count} bytes=${bytes})"
  fi
done < <(metric_lines)

# --- 5. cleanup --------------------------------------------------------------------------
if grep -Eq '(/tmp/wmvm\.|leanin-fuse-writable-mounted-host\.)' /proc/self/mountinfo 2>/dev/null; then
  failed "mountinfo still references a /tmp/wmvm. or leanin-fuse-writable-mounted-host. tree"
else
  ok "no /tmp/wmvm. or leanin-fuse-writable-mounted-host. entry in mountinfo"
fi

leftover=""
for proc in /proc/[0-9]*; do
  pid="${proc##*/}"
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "$PPID" ] && continue
  [ -r "$proc/cmdline" ] || continue
  cmd="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
  [ -n "$cmd" ] || continue
  if [[ "$cmd" == *"/tmp/wmvm."* ]] || \
     [[ "$cmd" == *"leanin-fuse-writable-mounted projection"* ]] || \
     [[ "$cmd" == *"leanin-fuse-writable-mounted passthrough"* ]]; then
    leftover="${leftover}${leftover:+; }pid=$pid cmd=$cmd"
  fi
done
if [ -z "$leftover" ]; then
  ok "no leftover qemu/VM/server process naming staging or server invocation"
else
  failed "leftover qemu/VM/server process: $leftover"
fi

new_vm_trees=""
for d in /tmp/wmvm.*; do
  [ -e "$d" ] || continue
  if ! grep -Fxq -- "$d" "$preexist"; then
    new_vm_trees="${new_vm_trees}${new_vm_trees:+ }$d"
  fi
done
if [ -z "$new_vm_trees" ]; then
  ok "no new /tmp/wmvm.* temporary staging tree remains"
else
  failed "temporary staging tree remains: $new_vm_trees"
fi

for session_spec in "writable-mounted-host:main" "writable-mounted-host-faults:fault" \
                     "writable-mounted-host-backing:backing" \
                     "writable-mounted-host-passthrough:passthrough"; do
  s_label="${session_spec%%:*}"
  s_name="${session_spec##*:}"
  s_count="$(grep -c "^ok ${s_label}: clean-unmount " "$out" 2>/dev/null || true)"
  if [ "$s_count" = "1" ] && grep -Eq "^ok ${s_label}: clean-unmount mountpoint=.+ gone=1$" "$out" 2>/dev/null; then
    ok "$s_name session clean-unmount line count=1"
  else
    failed "$s_name session clean-unmount: expected exactly one gone=1 line, observed count $s_count"
  fi
done

check_regex_count "guest marker FUSE_FS" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' 1
check_regex_count "guest marker FUSE_PASSTHROUGH" '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' 1
check_regex_count "guest marker /dev/fuse" '^GUEST-DEVICE /dev/fuse char=1$' 1
check_regex_count "guest marker fuse module" '^GUEST-MODULE fuse loaded=1$' 1
check_regex_count "guest marker preflight" '^GUEST-PREFLIGHT server-usage-rc=2$' 1
check_regex_count "guest marker libs" '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*/ld-linux-x86-64\.so\.2$' 1
check_regex_count "guest marker pass" '^GUEST-PASS writable-vm$' 1

total=$((pass + fail))
echo "wm18 metrics: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
