#!/usr/bin/env bash
# P7S4B contract: concurrency, same-scope reuse, kernel different-backing EIO rule, final balance.
#
# Run from the worktree root inside the flake dev shell:
#   nix develop "path:$PWD" -c bash tests/mounted/contracts/p7s4_concurrency.sh
#
# The script invokes `timeout 900 bash tests/mounted/run.sh` from the worktree root, captures
# stdout and stderr, and parses the S4 concurrency evidence lines, the raw STATS/DONE report
# lines, the final-relations line, and clean host state. The timeout is only a watchdog; no
# elapsed time is asserted.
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
  echo "ok p7s4b: $*"
  pass=$((pass + 1))
}
failed() {
  echo "FAIL p7s4b: $*"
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

# Parse a `key=value ...` line that carries the two `exact` operands emitted by
# s4-same-scope-reuse: `exact=<opens>` binds the exact byte count and `exact=1` binds the
# final flag. The first value stays in `out[exact]`; the second is returned in `dup`.
parse_kv_payload_allow_dup_exact() {
  local line="$1" prefix="$2" out_name="$3" dup_name="$4"
  local -n out="$out_name"
  local -n dup="$dup_name"
  out=()
  dup=()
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
        if [ "$key" = "exact" ]; then
          dup+=("$value")
        else
          return 1
        fi
      else
        out[$key]="$value"
      fi
    else
      return 1
    fi
  done
  return 0
}

# Assert the final relational/lower-bound invariants on a parsed key=value line.
check_final_relations() {
  local label="$1" prefix="$2" line="$3"
  local -A f=()
  if ! parse_kv_payload "$line" "$prefix" f; then
    failed "$label line unparseable: $line"
    return 1
  fi
  ok "$label parsed"
  check_numeric_field "$label fetches" "${f[fetches]:-}"
  check_numeric_field "$label fetchFailures" "${f[fetchFailures]:-}"
  check_numeric_field "$label opensBacking" "${f[opensBacking]:-}"
  check_numeric_field "$label opensVirtual" "${f[opensVirtual]:-}"
  check_numeric_field "$label releases" "${f[releases]:-}"
  check_numeric_field "$label kernelOpens" "${f[kernelOpens]:-}"
  check_numeric_field "$label kernelCloses" "${f[kernelCloses]:-}"
  check_numeric_field "$label readsBacking" "${f[readsBacking]:-}"
  check_numeric_field "$label scopes" "${f[scopes]:-}"
  check_numeric_field "$label scopesNegotiated" "${f[scopesNegotiated]:-}"
  check_numeric_field "$label metadataPersists" "${f[metadataPersists]:-}"
  check_numeric_field "$label deniedOpens" "${f[deniedOpens]:-}"
  check_numeric_field "$label cacheHits" "${f[cacheHits]:-}"
  check_numeric_field "$label registerFailures" "${f[registerFailures]:-}"
  check_numeric_field "$label releaseFailures" "${f[releaseFailures]:-}"
  check_numeric_field "$label closeFailures" "${f[closeFailures]:-}"
  check_numeric_field "$label activeEntries" "${f[activeEntries]:-}"
  check_numeric_field "$label activeHandles" "${f[activeHandles]:-}"
  check_num_ge "$label fetches" "${f[fetches]:-}" 10
  check_num_eq "$label fetchFailures" "${f[fetchFailures]:-}" 3
  check_num_ge "$label opensBacking" "${f[opensBacking]:-}" 23
  check_num_eq "$label readsBacking" "${f[readsBacking]:-}" 0
  check_num_eq "$label scopes" "${f[scopes]:-}" 6
  check_num_eq "$label scopesNegotiated" "${f[scopesNegotiated]:-}" 6
  check_num_eq "$label metadataPersists" "${f[metadataPersists]:-}" 4
  check_num_ge "$label deniedOpens" "${f[deniedOpens]:-}" 12
  check_num_ge "$label cacheHits" "${f[cacheHits]:-}" 16
  check_num_eq "$label registerFailures" "${f[registerFailures]:-}" 0
  check_num_eq "$label releaseFailures" "${f[releaseFailures]:-}" 0
  check_num_eq "$label closeFailures" "${f[closeFailures]:-}" 0
  check_num_eq "$label activeEntries" "${f[activeEntries]:-}" 0
  check_num_eq "$label activeHandles" "${f[activeHandles]:-}" 0
  local releases="${f[releases]:-}" opens_backing="${f[opensBacking]:-}"
  local opens_virtual="${f[opensVirtual]:-}"
  if [[ "$releases" =~ ^[0-9]+$ ]] && [[ "$opens_backing" =~ ^[0-9]+$ ]] \
      && [[ "$opens_virtual" =~ ^[0-9]+$ ]] \
      && (( 10#$releases == 10#$opens_backing + 10#$opens_virtual )); then
    ok "$label releases=$releases equals opensBacking=$opens_backing + opensVirtual=$opens_virtual"
  else
    failed "$label releases: observed $(printf '%q' "$releases"), opensBacking $(printf '%q' "$opens_backing"), opensVirtual $(printf '%q' "$opens_virtual")"
  fi
  local ko="${f[kernelOpens]:-}" kc="${f[kernelCloses]:-}"
  if [[ "$ko" =~ ^[0-9]+$ ]] && [[ "$kc" =~ ^[0-9]+$ ]] \
      && (( 10#$kc == 10#$ko )); then
    ok "$label kernelCloses=$kc equals kernelOpens=$ko"
  else
    failed "$label kernelCloses: observed $(printf '%q' "$kc"), kernelOpens $(printf '%q' "$ko")"
  fi
  return 0
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/p7s4b-concurrency-contract.XXXXXX")" || {
  echo "FAIL p7s4b: cannot create temporary directory"
  echo "p7s4b concurrency: 0 passed, 1 failed, 1 total"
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

# --- s4-concurrency-same ----------------------------------------------------------------
cs_total="$(grep -c '^ok mounted-vm: s4-concurrency-same ' "$out" 2>/dev/null || true)"
check_num_eq "s4-concurrency-same line count" "$cs_total" 1
if [ "$cs_total" = "1" ]; then
  cs_line="$(grep -m1 '^ok mounted-vm: s4-concurrency-same ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$cs_line" "ok mounted-vm: s4-concurrency-same " kv; then
    ok "s4-concurrency-same parsed"
    check_eq "s4-concurrency-same user" "f" "${kv[user]:-}"
    check_num_eq "s4-concurrency-same uid" "${kv[uid]:-}" 6001
    check_num_eq "s4-concurrency-same gid" "${kv[gid]:-}" 6001
    check_eq "s4-concurrency-same path" "backing.bin" "${kv[path]:-}"
    check_num_eq "s4-concurrency-same threads" "${kv[threads]:-}" 8
    check_eq "s4-concurrency-same creds-per-thread" \
      "verified" "${kv[creds-per-thread]:-}"
    check_eq "s4-concurrency-same restored" "1" "${kv[restored]:-}"
    check_eq "s4-concurrency-same exact" "1" "${kv[exact]:-}"
    check_num_eq "s4-concurrency-same fetches-delta" "${kv[fetches-delta]:-}" 1
    check_num_eq "s4-concurrency-same cacheHits-delta" "${kv[cacheHits-delta]:-}" 7
    check_num_eq "s4-concurrency-same opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 8
    check_num_eq "s4-concurrency-same readsBacking-delta" \
      "${kv[readsBacking-delta]:-}" 0
    check_num_eq "s4-concurrency-same kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 1
    check_num_eq "s4-concurrency-same reuses-delta" "${kv[reuses-delta]:-}" 7
    check_eq "s4-concurrency-same kernelCloses-equals-opens" \
      "1" "${kv[kernelCloses-equals-opens]:-}"
    check_num_eq "s4-concurrency-same activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-concurrency-same activeHandles" \
      "${kv[activeHandles]:-}" 0
    check_eq "s4-concurrency-same cache-exact" "1" "${kv[cache-exact]:-}"
  else
    failed "s4-concurrency-same line unparseable: $cs_line"
  fi
else
  failed "s4-concurrency-same: expected exactly one parseable line, observed count $cs_total"
fi

# --- s4-same-scope-reuse ----------------------------------------------------------------
ssr_total="$(grep -c '^ok mounted-vm: s4-same-scope-reuse ' "$out" 2>/dev/null || true)"
check_num_eq "s4-same-scope-reuse line count" "$ssr_total" 1
if [ "$ssr_total" = "1" ]; then
  ssr_line="$(grep -m1 '^ok mounted-vm: s4-same-scope-reuse ' "$out" 2>/dev/null || true)"
  declare -a dup_exact=()
  if parse_kv_payload_allow_dup_exact "$ssr_line" \
      "ok mounted-vm: s4-same-scope-reuse " kv dup_exact; then
    ok "s4-same-scope-reuse parsed"
    check_eq "s4-same-scope-reuse user" "a" "${kv[user]:-}"
    check_num_eq "s4-same-scope-reuse uid" "${kv[uid]:-}" 1000
    check_num_eq "s4-same-scope-reuse gid" "${kv[gid]:-}" 100
    check_eq "s4-same-scope-reuse path" "backing.bin" "${kv[path]:-}"
    check_num_eq "s4-same-scope-reuse opens" "${kv[opens]:-}" 2
    check_num_eq "s4-same-scope-reuse bytes" "${kv[bytes]:-}" 262144
    check_num_eq "s4-same-scope-reuse exact" "${kv[exact]:-}" 2
    check_num_eq "s4-same-scope-reuse duplicate exact count" "${#dup_exact[@]}" 1
    if [ "${#dup_exact[@]}" -eq 1 ]; then
      check_eq "s4-same-scope-reuse exact flag" "1" "${dup_exact[0]}"
    else
      failed "s4-same-scope-reuse exact flag: expected one trailing exact=1 operand, observed ${#dup_exact[@]}"
    fi
    check_num_eq "s4-same-scope-reuse opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 2
    check_num_eq "s4-same-scope-reuse kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 1
    check_num_eq "s4-same-scope-reuse kernelCloses-delta" \
      "${kv[kernelCloses-delta]:-}" 1
    check_num_eq "s4-same-scope-reuse reuses-delta" "${kv[reuses-delta]:-}" 1
    check_num_eq "s4-same-scope-reuse releases-delta" "${kv[releases-delta]:-}" 2
    check_num_eq "s4-same-scope-reuse cacheHits-delta" \
      "${kv[cacheHits-delta]:-}" 2
    check_eq "s4-same-scope-reuse kernel-balanced" \
      "1" "${kv[kernel-balanced]:-}"
    check_num_eq "s4-same-scope-reuse activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-same-scope-reuse activeHandles" \
      "${kv[activeHandles]:-}" 0
  else
    failed "s4-same-scope-reuse line unparseable: $ssr_line"
  fi
else
  failed "s4-same-scope-reuse: expected exactly one parseable line, observed count $ssr_total"
fi

# --- s4-kernel-different-backing-eio ----------------------------------------------------
ke_total="$(grep -c '^ok mounted-vm: s4-kernel-different-backing-eio ' "$out" 2>/dev/null || true)"
check_num_eq "s4-kernel-different-backing-eio line count" "$ke_total" 1
if [ "$ke_total" = "1" ]; then
  ke_line="$(grep -m1 '^ok mounted-vm: s4-kernel-different-backing-eio ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$ke_line" "ok mounted-vm: s4-kernel-different-backing-eio " kv; then
    ok "s4-kernel-different-backing-eio parsed"
    check_num_eq "s4-kernel-different-backing-eio directions" \
      "${kv[directions]:-}" 2
    check_num_eq "s4-kernel-different-backing-eio errno" "${kv[errno]:-}" 5
    check_eq "s4-kernel-different-backing-eio a-holds-b" \
      "errno5" "${kv[a-holds-b]:-}"
    check_eq "s4-kernel-different-backing-eio b-holds-a" \
      "errno5" "${kv[b-holds-a]:-}"
    check_num_eq "s4-kernel-different-backing-eio held-fd-exact" \
      "${kv[held-fd-exact]:-}" 2
    check_num_eq "s4-kernel-different-backing-eio retry-exact" \
      "${kv[retry-exact]:-}" 2
    check_num_eq "s4-kernel-different-backing-eio cross-scope-bytes" \
      "${kv[cross-scope-bytes]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 6
    check_num_eq "s4-kernel-different-backing-eio kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 6
    check_num_eq "s4-kernel-different-backing-eio kernelCloses-delta" \
      "${kv[kernelCloses-delta]:-}" 6
    check_num_eq "s4-kernel-different-backing-eio releases-delta" \
      "${kv[releases-delta]:-}" 6
    check_num_eq "s4-kernel-different-backing-eio cacheHits-delta" \
      "${kv[cacheHits-delta]:-}" 6
    check_num_eq "s4-kernel-different-backing-eio reuses-delta" \
      "${kv[reuses-delta]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio fetches-delta" \
      "${kv[fetches-delta]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio registerFailures-delta" \
      "${kv[registerFailures-delta]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio releaseFailures-delta" \
      "${kv[releaseFailures-delta]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio fetchFailures-delta" \
      "${kv[fetchFailures-delta]:-}" 0
    check_eq "s4-kernel-different-backing-eio kernel-balanced" \
      "1" "${kv[kernel-balanced]:-}"
    check_num_eq "s4-kernel-different-backing-eio activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-kernel-different-backing-eio activeHandles" \
      "${kv[activeHandles]:-}" 0
    check_eq "s4-kernel-different-backing-eio exact" "1" "${kv[exact]:-}"
  else
    failed "s4-kernel-different-backing-eio line unparseable: $ke_line"
  fi
else
  failed "s4-kernel-different-backing-eio: expected exactly one parseable line, observed count $ke_total"
fi

# --- s4-concurrency-virtual -------------------------------------------------------------
cv_total="$(grep -c '^ok mounted-vm: s4-concurrency-virtual ' "$out" 2>/dev/null || true)"
check_num_eq "s4-concurrency-virtual line count" "$cv_total" 1
if [ "$cv_total" = "1" ]; then
  cv_line="$(grep -m1 '^ok mounted-vm: s4-concurrency-virtual ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$cv_line" "ok mounted-vm: s4-concurrency-virtual " kv; then
    ok "s4-concurrency-virtual parsed"
    check_eq "s4-concurrency-virtual users" "a,b,c" "${kv[users]:-}"
    check_eq "s4-concurrency-virtual path" "virtual.txt" "${kv[path]:-}"
    check_num_eq "s4-concurrency-virtual threads" "${kv[threads]:-}" 3
    check_eq "s4-concurrency-virtual exact" "1" "${kv[exact]:-}"
    check_num_eq "s4-concurrency-virtual opensVirtual-delta" \
      "${kv[opensVirtual-delta]:-}" 3
    check_num_ge "s4-concurrency-virtual readsVirtual-delta" \
      "${kv[readsVirtual-delta]:-}" 3
    check_num_eq "s4-concurrency-virtual opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 0
    check_num_eq "s4-concurrency-virtual fetches-delta" "${kv[fetches-delta]:-}" 0
    check_num_eq "s4-concurrency-virtual fetchFailures-delta" \
      "${kv[fetchFailures-delta]:-}" 0
    check_num_eq "s4-concurrency-virtual kernelOpens-delta" \
      "${kv[kernelOpens-delta]:-}" 0
    check_num_eq "s4-concurrency-virtual deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 0
    check_num_eq "s4-concurrency-virtual activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-concurrency-virtual activeHandles" \
      "${kv[activeHandles]:-}" 0
    check_num_eq "s4-concurrency-virtual exact-bytes" "${kv[exact-bytes]:-}" 3
  else
    failed "s4-concurrency-virtual line unparseable: $cv_line"
  fi
else
  failed "s4-concurrency-virtual: expected exactly one parseable line, observed count $cv_total"
fi

# --- s4-concurrency-metadata ------------------------------------------------------------
cm2_total="$(grep -c '^ok mounted-vm: s4-concurrency-metadata ' "$out" 2>/dev/null || true)"
check_num_eq "s4-concurrency-metadata line count" "$cm2_total" 1
if [ "$cm2_total" = "1" ]; then
  cm2_line="$(grep -m1 '^ok mounted-vm: s4-concurrency-metadata ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$cm2_line" "ok mounted-vm: s4-concurrency-metadata " kv; then
    ok "s4-concurrency-metadata parsed"
    check_eq "s4-concurrency-metadata users" "a,b" "${kv[users]:-}"
    check_eq "s4-concurrency-metadata path" "docs/.metadata.json" "${kv[path]:-}"
    check_num_eq "s4-concurrency-metadata threads" "${kv[threads]:-}" 2
    check_eq "s4-concurrency-metadata exact" "1" "${kv[exact]:-}"
    check_num_eq "s4-concurrency-metadata opensVirtual-delta" \
      "${kv[opensVirtual-delta]:-}" 2
    check_num_ge "s4-concurrency-metadata readsVirtual-delta" \
      "${kv[readsVirtual-delta]:-}" 2
    check_num_eq "s4-concurrency-metadata opensBacking-delta" \
      "${kv[opensBacking-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata fetches-delta" "${kv[fetches-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata fetchFailures-delta" \
      "${kv[fetchFailures-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata metadataPersists-delta" \
      "${kv[metadataPersists-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata deniedOpens-delta" \
      "${kv[deniedOpens-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata readsBacking-delta" \
      "${kv[readsBacking-delta]:-}" 0
    check_num_eq "s4-concurrency-metadata activeEntries" \
      "${kv[activeEntries]:-}" 0
    check_num_eq "s4-concurrency-metadata activeHandles" \
      "${kv[activeHandles]:-}" 0
    check_num_eq "s4-concurrency-metadata exact-bytes" "${kv[exact-bytes]:-}" 2
  else
    failed "s4-concurrency-metadata line unparseable: $cm2_line"
  fi
else
  failed "s4-concurrency-metadata: expected exactly one parseable line, observed count $cm2_total"
fi

# --- raw STATS and DONE -----------------------------------------------------------------
stats_total="$(grep -c '^STATS ' "$out" 2>/dev/null || true)"
check_num_eq "raw STATS line count (relations)" "$stats_total" 1
if [ "$stats_total" = "1" ]; then
  stats_line="$(grep -m1 '^STATS ' "$out" 2>/dev/null || true)"
  check_final_relations "raw STATS" "STATS " "$stats_line"
else
  failed "raw STATS: expected exactly one parseable line, observed count $stats_total"
fi

done_total="$(grep -c '^DONE ' "$out" 2>/dev/null || true)"
check_num_eq "raw DONE line count (status)" "$done_total" 1
if [ "$done_total" = "1" ]; then
  done_line="$(grep -m1 '^DONE ' "$out" 2>/dev/null || true)"
  if parse_kv_payload "$done_line" "DONE " kv; then
    ok "raw DONE parsed"
    check_eq "raw DONE status" "ok" "${kv[status]:-}"
    check_eq "raw DONE cleanUnmount" "ok" "${kv[cleanUnmount]:-}"
  else
    failed "raw DONE line unparseable: $done_line"
  fi
else
  failed "raw DONE: expected exactly one parseable line, observed count $done_total"
fi

# --- s4-final-relations -----------------------------------------------------------------
fr_total="$(grep -c '^ok mounted-vm: s4-final-relations ' "$out" 2>/dev/null || true)"
check_num_eq "s4-final-relations line count" "$fr_total" 1
if [ "$fr_total" = "1" ]; then
  fr_line="$(grep -m1 '^ok mounted-vm: s4-final-relations ' "$out" 2>/dev/null || true)"
  check_final_relations "s4-final-relations" \
    "ok mounted-vm: s4-final-relations " "$fr_line"
else
  failed "s4-final-relations: expected exactly one parseable line, observed count $fr_total"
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
echo "p7s4b concurrency: $pass passed, $fail failed, $total total"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
