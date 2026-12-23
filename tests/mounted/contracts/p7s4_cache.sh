#!/usr/bin/env bash
# P7S4A contract: backing cache miss/hit, per-scope cache isolation, and final cache tree.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s4_cache.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the S4 cache evidence lines, the gate summary lines, and the
# clean host state. The timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok p7s4a: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s4a: $*"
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
check_numeric_field() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    ok "$name=$value"
  else
    failed "$name: expected numeric, observed $(printf '%q' "$value")"
  fi
}

# Parse a `key=value ...` token sequence after a fixed prefix into an associative array.
# Values must not contain spaces; duplicate keys or non key=value tokens are rejected.
# Keys may contain hyphens (`fetches-delta`, `cache-file-unchanged`, ...).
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s4a-cache-contract.XXXXXX")" || {
  echo "FAIL p7s4a: cannot create temporary directory"
  echo "p7s4a cache: 0 passed, 1 failed, 1 total"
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

# --- s4-cache-miss ----------------------------------------------------------------------
cm_total="$(grep -c '^ok mounted-vm: s4-cache-miss ' "$out" 2>/dev/null || true)"
check_num_eq "s4-cache-miss line count" "$cm_total" 1
if [ "$cm_total" = "1" ]; then
  cm_line="$(grep -m1 '^ok mounted-vm: s4-cache-miss ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$cm_line" "ok mounted-vm: s4-cache-miss " kv; then
    ok "s4-cache-miss parsed"
    check_eq "s4-cache-miss user" "d" "${kv[user]:-}"
    check_num_eq "s4-cache-miss uid" "${kv[uid]:-}" 4001
    check_num_eq "s4-cache-miss gid" "${kv[gid]:-}" 4001
    check_eq "s4-cache-miss path" "backing.bin" "${kv[path]:-}"
    check_num_eq "s4-cache-miss bytes" "${kv[bytes]:-}" 262144
    check_num_eq "s4-cache-miss fetches-delta" "${kv[fetches-delta]:-}" 1
    check_num_eq "s4-cache-miss cacheHits-delta" "${kv[cacheHits-delta]:-}" 0
    check_num_eq "s4-cache-miss opensBacking-delta" "${kv[opensBacking-delta]:-}" 1
    check_num_eq "s4-cache-miss kernelOpens-delta" "${kv[kernelOpens-delta]:-}" 1
    check_eq "s4-cache-miss exact" "1" "${kv[exact]:-}"
    check_eq "s4-cache-miss cache-exact" "1" "${kv[cache-exact]:-}"
  else
    failed "s4-cache-miss line unparseable: $cm_line"
  fi
else
  failed "s4-cache-miss: expected exactly one parseable line, observed count $cm_total"
fi

# --- s4-cache-hit -----------------------------------------------------------------------
ch_total="$(grep -c '^ok mounted-vm: s4-cache-hit ' "$out" 2>/dev/null || true)"
check_num_eq "s4-cache-hit line count" "$ch_total" 1
if [ "$ch_total" = "1" ]; then
  ch_line="$(grep -m1 '^ok mounted-vm: s4-cache-hit ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ch_line" "ok mounted-vm: s4-cache-hit " kv; then
    ok "s4-cache-hit parsed"
    check_eq "s4-cache-hit user" "d" "${kv[user]:-}"
    check_num_eq "s4-cache-hit uid" "${kv[uid]:-}" 4001
    check_num_eq "s4-cache-hit gid" "${kv[gid]:-}" 4001
    check_eq "s4-cache-hit path" "backing.bin" "${kv[path]:-}"
    check_num_eq "s4-cache-hit bytes" "${kv[bytes]:-}" 262144
    check_num_eq "s4-cache-hit fetches-delta" "${kv[fetches-delta]:-}" 0
    check_num_ge "s4-cache-hit cacheHits-delta" "${kv[cacheHits-delta]:-}" 1
    check_num_eq "s4-cache-hit opensBacking-delta" "${kv[opensBacking-delta]:-}" 1
    check_eq "s4-cache-hit cache-file-unchanged" "1" "${kv[cache-file-unchanged]:-}"
    check_eq "s4-cache-hit exact" "1" "${kv[exact]:-}"
  else
    failed "s4-cache-hit line unparseable: $ch_line"
  fi
else
  failed "s4-cache-hit: expected exactly one parseable line, observed count $ch_total"
fi

# --- s4-scope-isolation (cold scope E) --------------------------------------------------
si_total="$(grep -c '^ok mounted-vm: s4-scope-isolation ' "$out" 2>/dev/null || true)"
check_num_eq "s4-scope-isolation line count" "$si_total" 1
if [ "$si_total" = "1" ]; then
  si_line="$(grep -m1 '^ok mounted-vm: s4-scope-isolation ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$si_line" "ok mounted-vm: s4-scope-isolation " kv; then
    ok "s4-scope-isolation parsed"
    check_eq "s4-scope-isolation user" "e" "${kv[user]:-}"
    check_num_eq "s4-scope-isolation uid" "${kv[uid]:-}" 5001
    check_num_eq "s4-scope-isolation gid" "${kv[gid]:-}" 5001
    check_eq "s4-scope-isolation path" "backing.bin" "${kv[path]:-}"
    check_num_eq "s4-scope-isolation bytes" "${kv[bytes]:-}" 262144
    check_num_eq "s4-scope-isolation fetches-delta" "${kv[fetches-delta]:-}" 1
    check_num_eq "s4-scope-isolation cacheHits-delta" "${kv[cacheHits-delta]:-}" 0
    check_num_eq "s4-scope-isolation opensBacking-delta" "${kv[opensBacking-delta]:-}" 1
    check_num_eq "s4-scope-isolation kernelOpens-delta" "${kv[kernelOpens-delta]:-}" 1
    check_eq "s4-scope-isolation distinct-from" "d" "${kv[distinct-from]:-}"
    check_eq "s4-scope-isolation exact" "1" "${kv[exact]:-}"
    check_eq "s4-scope-isolation cache-exact" "1" "${kv[cache-exact]:-}"
  else
    failed "s4-scope-isolation line unparseable: $si_line"
  fi
else
  failed "s4-scope-isolation: expected exactly one parseable line, observed count $si_total"
fi

# --- s4-scope-isolation-serialized ------------------------------------------------------
sis_total="$(grep -c '^ok mounted-vm: s4-scope-isolation-serialized ' "$out" 2>/dev/null || true)"
check_num_eq "s4-scope-isolation-serialized line count" "$sis_total" 1
if [ "$sis_total" = "1" ]; then
  sis_line="$(grep -m1 '^ok mounted-vm: s4-scope-isolation-serialized ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$sis_line" "ok mounted-vm: s4-scope-isolation-serialized " kv; then
    ok "s4-scope-isolation-serialized parsed"
    check_eq "s4-scope-isolation-serialized users" "a,b" "${kv[users]:-}"
    check_eq "s4-scope-isolation-serialized path" "backing.bin" "${kv[path]:-}"
    check_eq "s4-scope-isolation-serialized a-cache" \
      "users/1000/100/backing.bin" "${kv[a-cache]:-}"
    check_eq "s4-scope-isolation-serialized b-cache" \
      "users/2000/200/backing.bin" "${kv[b-cache]:-}"
    check_eq "s4-scope-isolation-serialized exact" "1" "${kv[exact]:-}"
    check_eq "s4-scope-isolation-serialized distinct-content" \
      "1" "${kv[distinct-content]:-}"
    check_eq "s4-scope-isolation-serialized cache-exact" "1" "${kv[cache-exact]:-}"
    check_num_eq "s4-scope-isolation-serialized fetches-delta" \
      "${kv[fetches-delta]:-}" 2
    check_num_eq "s4-scope-isolation-serialized opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 2
    check_num_eq "s4-scope-isolation-serialized kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 2
    check_num_eq "s4-scope-isolation-serialized kernelCloses-delta" \
      "${kv[kernelCloses-delta]:-}" 2
    check_num_eq "s4-scope-isolation-serialized releases-delta" \
      "${kv[releases-delta]:-}" 2
    check_num_eq "s4-scope-isolation-serialized reuses-delta" \
      "${kv[reuses-delta]:-}" 0
    check_eq "s4-scope-isolation-serialized kernel-balanced" \
      "1" "${kv[kernel-balanced]:-}"
    check_num_eq "s4-scope-isolation-serialized activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-scope-isolation-serialized activeHandles" \
      "${kv[activeHandles]:-}" 0
  else
    failed "s4-scope-isolation-serialized line unparseable: $sis_line"
  fi
else
  failed "s4-scope-isolation-serialized: expected exactly one parseable line, observed count $sis_total"
fi

# --- s4-cache-tree ----------------------------------------------------------------------
ct_total="$(grep -c '^ok mounted-vm: s4-cache-tree ' "$out" 2>/dev/null || true)"
check_num_eq "s4-cache-tree line count" "$ct_total" 1
if [ "$ct_total" = "1" ]; then
  ct_line="$(grep -m1 '^ok mounted-vm: s4-cache-tree ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ct_line" "ok mounted-vm: s4-cache-tree " kv; then
    ok "s4-cache-tree parsed"
    check_numeric_field "s4-cache-tree files" "${kv[files]:-}"
    check_numeric_field "s4-cache-tree scopes" "${kv[scopes]:-}"
    check_num_eq "s4-cache-tree files" "${kv[files]:-}" 10
    check_num_eq "s4-cache-tree scopes" "${kv[scopes]:-}" 6
    check_num_eq "s4-cache-tree shadow-files" "${kv[shadow-files]:-}" 0
    check_num_eq "s4-cache-tree alias-files" "${kv[alias-files]:-}" 0
    check_num_eq "s4-cache-tree fail-fetch-files" "${kv[fail-fetch-files]:-}" 0
    check_num_eq "s4-cache-tree broken-metadata-files" \
      "${kv[broken-metadata-files]:-}" 0
    check_eq "s4-cache-tree c-scope-absent" "1" "${kv[c-scope-absent]:-}"
    check_eq "s4-cache-tree distinct-scope-content" \
      "1" "${kv[distinct-scope-content]:-}"
    check_eq "s4-cache-tree exact" "1" "${kv[exact]:-}"
  else
    failed "s4-cache-tree line unparseable: $ct_line"
  fi
else
  failed "s4-cache-tree: expected exactly one parseable line, observed count $ct_total"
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
echo "p7s4a cache: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
