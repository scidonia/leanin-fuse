#!/usr/bin/env bash
# P7S4C contract: fetch/metadata failure, read-only refusal, and missing-path error paths.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s4_errors.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the S4 error evidence lines, the gate summary lines, and clean
# host state. The timeout is only a watchdog; no elapsed time is asserted.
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
  echo "ok p7s4c: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s4c: $*"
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

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s4c-errors-contract.XXXXXX")" || {
  echo "FAIL p7s4c: cannot create temporary directory"
  echo "p7s4c errors: 0 passed, 1 failed, 1 total"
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

# --- s4-fail-fetch ----------------------------------------------------------------------
ff_total="$(grep -c '^ok mounted-vm: s4-fail-fetch ' "$out" 2>/dev/null || true)"
check_num_eq "s4-fail-fetch line count" "$ff_total" 1
if [ "$ff_total" = "1" ]; then
  ff_line="$(grep -m1 '^ok mounted-vm: s4-fail-fetch ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ff_line" "ok mounted-vm: s4-fail-fetch " kv; then
    ok "s4-fail-fetch parsed"
    check_eq "s4-fail-fetch users" "a,b" "${kv[users]:-}"
    check_num_eq "s4-fail-fetch attempts" "${kv[attempts]:-}" 3
    check_num_eq "s4-fail-fetch errno" "${kv[errno]:-}" 5
    check_num_eq "s4-fail-fetch fetches-delta" "${kv[fetches-delta]:-}" 3
    check_num_eq "s4-fail-fetch fetchFailures-delta" \
      "${kv[fetchFailures-delta]:-}" 3
    check_num_eq "s4-fail-fetch opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 0
    check_num_eq "s4-fail-fetch kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 0
    check_num_eq "s4-fail-fetch metadata-load-delta" \
      "${kv[metadata-load-delta]:-}" 0
    check_num_eq "s4-fail-fetch deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 3
    check_num_eq "s4-fail-fetch activeEntries" "${kv[activeEntries]:-}" 0
    check_num_eq "s4-fail-fetch activeHandles" "${kv[activeHandles]:-}" 0
    check_num_eq "s4-fail-fetch cache-files" "${kv[cache-files]:-}" 0
    check_eq "s4-fail-fetch no-fallback-bytes" \
      "1" "${kv[no-fallback-bytes]:-}"
    check_eq "s4-fail-fetch exact" "1" "${kv[exact]:-}"
  else
    failed "s4-fail-fetch line unparseable: $ff_line"
  fi
else
  failed "s4-fail-fetch: expected exactly one parseable line, observed count $ff_total"
fi

# --- s4-broken-metadata -----------------------------------------------------------------
bm_total="$(grep -c '^ok mounted-vm: s4-broken-metadata ' "$out" 2>/dev/null || true)"
check_num_eq "s4-broken-metadata line count" "$bm_total" 1
if [ "$bm_total" = "1" ]; then
  bm_line="$(grep -m1 '^ok mounted-vm: s4-broken-metadata ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$bm_line" "ok mounted-vm: s4-broken-metadata " kv; then
    ok "s4-broken-metadata parsed"
    check_eq "s4-broken-metadata users" "c,b" "${kv[users]:-}"
    check_num_eq "s4-broken-metadata attempts" "${kv[attempts]:-}" 2
    check_num_eq "s4-broken-metadata errno" "${kv[errno]:-}" 5
    check_num_ge "s4-broken-metadata metadata-load-delta" \
      "${kv[metadata-load-delta]:-}" 2
    check_num_eq "s4-broken-metadata metadata-persist-delta" \
      "${kv[metadata-persist-delta]:-}" 0
    check_num_eq "s4-broken-metadata fetches-delta" "${kv[fetches-delta]:-}" 0
    check_num_eq "s4-broken-metadata opensVirtual-delta" \
      "${kv[opensVirtual-delta]:-}" 0
    check_num_eq "s4-broken-metadata deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 0
    check_num_eq "s4-broken-metadata cache-files" "${kv[cache-files]:-}" 0
    check_num_eq "s4-broken-metadata leak" "${kv[leak]:-}" 0
    check_eq "s4-broken-metadata exact" "1" "${kv[exact]:-}"
  else
    failed "s4-broken-metadata line unparseable: $bm_line"
  fi
else
  failed "s4-broken-metadata: expected exactly one parseable line, observed count $bm_total"
fi

# --- s4-readonly ------------------------------------------------------------------------
ro_total="$(grep -c '^ok mounted-vm: s4-readonly ' "$out" 2>/dev/null || true)"
check_num_eq "s4-readonly line count" "$ro_total" 1
if [ "$ro_total" = "1" ]; then
  ro_line="$(grep -m1 '^ok mounted-vm: s4-readonly ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ro_line" "ok mounted-vm: s4-readonly " kv; then
    ok "s4-readonly parsed"
    check_num_eq "s4-readonly attempts" "${kv[attempts]:-}" 18
    check_num_eq "s4-readonly errno" "${kv[errno]:-}" 30
    check_eq "s4-readonly paths" \
      "virtual.txt,shadowed.txt,backing.bin" "${kv[paths]:-}"
    check_eq "s4-readonly flags" \
      "WRONLY,RDWR,TRUNC,APPEND,WRONLY_TRUNC,WRONLY_APPEND" "${kv[flags]:-}"
    check_eq "s4-readonly unchanged" "1" "${kv[unchanged]:-}"
    check_num_eq "s4-readonly opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 0
    check_num_eq "s4-readonly fetches-delta" "${kv[fetches-delta]:-}" 0
    check_num_eq "s4-readonly kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 0
    check_num_eq "s4-readonly readsBacking-delta" \
      "${kv[readsBacking-delta]:-}" 0
    check_numeric_field "s4-readonly deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}"
    check_numeric_field "s4-readonly daemon-write-intent-delta" \
      "${kv[daemon-write-intent-delta]:-}"
    denied="${kv[deniedOpens-delta]:-}"
    daemon_intent="${kv[daemon-write-intent-delta]:-}"
    if [[ "$denied" =~ ^[0-9]+$ ]] && [[ "$daemon_intent" =~ ^[0-9]+$ ]] \
        && (( 10#$denied == 10#$daemon_intent )); then
      ok "s4-readonly daemon-write-intent-delta=$daemon_intent equals deniedOpens-delta=$denied"
    else
      failed "s4-readonly daemon-write-intent-delta: observed $(printf '%q' "$daemon_intent"), deniedOpens-delta $(printf '%q' "$denied")"
    fi
    check_eq "s4-readonly exact" "1" "${kv[exact]:-}"
  else
    failed "s4-readonly line unparseable: $ro_line"
  fi
else
  failed "s4-readonly: expected exactly one parseable line, observed count $ro_total"
fi

# --- s4-missing -------------------------------------------------------------------------
mi_total="$(grep -c '^ok mounted-vm: s4-missing ' "$out" 2>/dev/null || true)"
check_num_eq "s4-missing line count" "$mi_total" 1
if [ "$mi_total" = "1" ]; then
  mi_line="$(grep -m1 '^ok mounted-vm: s4-missing ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$mi_line" "ok mounted-vm: s4-missing " kv; then
    ok "s4-missing parsed"
    check_eq "s4-missing path" "/definitely-missing" "${kv[path]:-}"
    check_num_eq "s4-missing errno" "${kv[errno]:-}" 2
    check_num_eq "s4-missing metadata-load-delta" \
      "${kv[metadata-load-delta]:-}" 0
    check_num_eq "s4-missing fetch-delta" "${kv[fetch-delta]:-}" 0
    check_num_eq "s4-missing deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 0
    check_eq "s4-missing existing" "docs/readme.txt" "${kv[existing]:-}"
    check_eq "s4-missing existing-exact" "1" "${kv[existing-exact]:-}"
    check_eq "s4-missing exact" "1" "${kv[exact]:-}"
  else
    failed "s4-missing line unparseable: $mi_line"
  fi
else
  failed "s4-missing: expected exactly one parseable line, observed count $mi_total"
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
echo "p7s4c errors: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
