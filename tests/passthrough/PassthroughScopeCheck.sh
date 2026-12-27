#!/usr/bin/env bash
# PASS7 scope and absence audit for the passthrough changes. Deterministic host-only: it compares
# worktree changes, preserved file bytes, and prior commit contents with git, and runs grep search
# detectors over files under packages/leanin-fuse/, packages/leanin-fuse-device/, tests/device/,
# and tests/passthrough/ plus temporary affirmative-control and negative-control fixtures. It
# mounts nothing, reaches no external service, and does not modify the worktree.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"

BASE=6f29202a51a36c50854e838c79f494f60e66fe84

tmp="$(mktemp -d "${TMPDIR:-/tmp}/passthrough-scope-check.XXXXXX")" || {
  echo "FAIL scope: mktemp failed" >&2
  exit 1
}
trap 'rm -rf "$tmp"' EXIT

failed=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; failed=1; }

cd "$root" || { fail "scope: cannot enter repository root $root"; exit 1; }

if ! git cat-file -e "$BASE^{commit}" 2>/dev/null; then
  fail "scope: base commit $BASE is unavailable"
  exit 1
fi

# Group 1: changed-path scope and out-of-scope preservation -------------------------------

changed_list="$tmp/changed.txt"
: > "$changed_list"
git diff --name-only "$BASE" >> "$changed_list"
git status --porcelain=v1 -uall | while IFS= read -r line; do
  path="${line:3}"
  case "$path" in
    *' -> '*) path="${path#* -> }" ;;
  esac
  printf '%s\n' "$path"
done >> "$changed_list"

owned_path() {
  case "$1" in
    README.md|AGENTS.md|ROADMAP.md) return 0 ;;
    Fuse.lean|Fuse/*) return 0 ;;
    packages/*) return 0 ;;
    examples/*) return 0 ;;
    tests/*) return 0 ;;
    *) return 1 ;;
  esac
}
owned_excludes=(
  ':(exclude)README.md'
  ':(exclude)AGENTS.md'
  ':(exclude)ROADMAP.md'
  ':(exclude)Fuse.lean'
  ':(exclude)Fuse'
  ':(exclude)packages'
  ':(exclude)examples'
  ':(exclude)tests'
)

scope_clean=1
changed_count=0
while IFS= read -r path; do
  [ -n "$path" ] || continue
  changed_count=$((changed_count + 1))
  if ! owned_path "$path"; then
    fail "scope: out-of-scope changed or untracked path $path"
    scope_clean=0
  fi
done < "$changed_list"
if [ "$changed_count" -eq 0 ]; then
  fail "scope: git diff/status detector found no changed paths"
elif [ "$scope_clean" -eq 1 ]; then
  ok "scope: all $changed_count changed/untracked paths stay inside the permitted change prefixes"
fi

out_diff="$(git diff --name-only "$BASE" -- . "${owned_excludes[@]}")"
if [ -n "$out_diff" ]; then
  fail "scope: paths outside the permitted change prefixes differ from base: $out_diff"
else
  ok "scope: no path outside the permitted change prefixes differs from base"
fi
out_status="$(git status --porcelain=v1 -uall -- . "${owned_excludes[@]}")"
if [ -n "$out_status" ]; then
  fail "scope: paths outside the permitted change prefixes appear in status: $out_status"
else
  ok "scope: no path outside the permitted change prefixes appears in status"
fi

control_path=packages/leanin-fuse-device/LeanInFuseDevice/Passthrough.lean
control_diff="$(git diff --name-only "$BASE" -- "$control_path")"
if printf '%s\n' "$control_diff" | grep -qxF "$control_path"; then
  ok "scope: git-diff detector affirmative control matched $control_path"
else
  fail "scope: git-diff detector affirmative control did not match $control_path"
fi

# Group 2: preserved bytes and appended contract headings --------------------------------

if [ -f tests/passthrough/passthrough_abi.c ] &&
  cmp -s <(git show "$BASE:tests/passthrough/passthrough_abi.c") \
    tests/passthrough/passthrough_abi.c; then
  ok "preserved: passthrough_abi.c byte-identical to $BASE"
else
  fail "preserved: passthrough_abi.c differs from $BASE"
fi

if [ -f tests/passthrough/PassthroughContractCheck.lean ]; then
  pass_headings_ok=1
  for group in PASS1 PASS2 PASS3 PASS4 PASS8 PASS9; do
    if ! grep -q -- "-- ${group}:" tests/passthrough/PassthroughContractCheck.lean; then
      pass_headings_ok=0
      fail "preserved: PassthroughContractCheck.lean lacks ${group} group"
    fi
  done
  if [ "$pass_headings_ok" -eq 1 ]; then
    ok "preserved: PassthroughContractCheck.lean retains PASS1-PASS4, PASS8, and PASS9 groups"
  fi
else
  fail "preserved: tests/passthrough/PassthroughContractCheck.lean is missing"
fi

# Changed README paths must be confined to the permitted package README; other README paths are out of scope.
readme_classify() {
  local list_path="$1" path rc=0
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
      README.md|*/README.md)
        if ! owned_path "$path"; then
          printf '%s\n' "$path"
          rc=1
        fi
        ;;
    esac
  done < "$list_path"
  return "$rc"
}
readme_changed_count="$(grep -E '(^|/)README\.md$' "$changed_list" | LC_ALL=C sort -u | wc -l | tr -d ' ')"
readme_offenders="$(readme_classify "$changed_list")"
readme_rc=$?
if [ "$readme_rc" -eq 0 ] && [ -z "$readme_offenders" ]; then
  ok "scope: all $readme_changed_count changed README paths are confined to permitted change prefixes"
else
  fail "scope: changed README path outside permitted change prefixes: $readme_offenders"
fi

readme_affirm="$tmp/readme.affirm"
printf '%s\n' 'packages/leanin-fuse/README.md' \
  'packages/leanin-fuse/tests/adapter.contract.md' \
  'packages/leanin-fuse-device/LeanInFuseDevice/Backing.lean' > "$readme_affirm"
readme_neg="$tmp/readme.neg"
printf '%s\n' 'unowned/README.md' > "$readme_neg"
readme_none="$tmp/readme.none"
printf '%s\n' 'tests/passthrough/PassthroughScopeCheck.sh' > "$readme_none"
if readme_classify "$readme_affirm" >/dev/null; then
  ok "scope: README confinement affirmative control accepted allowed README paths"
else
  fail "scope: README confinement affirmative control rejected allowed README paths"
fi
readme_neg_offenders="$(readme_classify "$readme_neg")"
readme_neg_rc=$?
if [ "$readme_neg_rc" -ne 0 ] && [ "$readme_neg_offenders" = 'unowned/README.md' ]; then
  ok "scope: README confinement negative control rejected an out-of-scope README"
else
  fail "scope: README confinement negative control did not reject an out-of-scope README"
fi
if readme_classify "$readme_none" >/dev/null; then
  ok "scope: README confinement zero-change control accepted a path list with no README change"
else
  fail "scope: README confinement zero-change control rejected a path list with no README change"
fi

contract=tests/passthrough/passthrough.contract.md
if [ ! -f "$contract" ]; then
  fail "preserved: $contract is missing"
else
  for heading in '### PASS5 ' '### PASS6 ' '### PASS7 '; do
    heading_count="$(grep -c "^${heading}" "$contract")"
    if [ "$heading_count" -eq 1 ]; then
      ok "preserved: contract has exactly one heading '${heading% }'"
    else
      fail "preserved: contract heading '${heading% }' count is $heading_count (expected 1)"
    fi
  done
  line5="$(grep -n '^### PASS5 ' "$contract" | cut -d: -f1 | head -n1)"
  line6="$(grep -n '^### PASS6 ' "$contract" | cut -d: -f1 | head -n1)"
  line7="$(grep -n '^### PASS7 ' "$contract" | cut -d: -f1 | head -n1)"
  if [ -n "$line5" ] && [ -n "$line6" ] && [ -n "$line7" ] &&
    [ "$line5" -lt "$line6" ] && [ "$line6" -lt "$line7" ]; then
    ok "preserved: PASS5, PASS6, and PASS7 headings appear in order"
  else
    fail "preserved: PASS5, PASS6, and PASS7 headings are not present in order"
  fi
fi

# Group 3: forbidden mechanisms in scanned repository files ------------------------------

mech_patterns=(
  'Thread[.]create'
  'pthread_[c]reate'
  'IO[.]asTask'
  'std::[t]hread'
  '\b[s]orry\b'
  'native_[d]ecide'
  '\b[a]xiom\b'
)
mech_labels=(
  thread-primitive
  pthread-primitive
  task-spawn
  std-thread
  proof-hole
  native-decision
  declared-assumption
)

mech_fixture="$tmp/mechanisms.fixture"
{
  printf '%s%s%s\n' 'Thread' '.' 'create'
  printf '%s%s\n' 'pthread_' 'create'
  printf '%s%s\n' 'IO.' 'asTask'
  printf '%s%s\n' 'std::' 'thread'
  printf '%s%s\n' 'sor' 'ry'
  printf '%s%s\n' 'native_' 'decide'
  printf '%s%s\n' 'axi' 'om'
} > "$mech_fixture"
mech_clean="$tmp/mechanisms.clean"
printf '%s\n' 'clean fixture with ordinary identifiers alpha beta gamma' > "$mech_clean"

for i in "${!mech_patterns[@]}"; do
  pat="${mech_patterns[$i]}"
  label="${mech_labels[$i]}"
  matches="$(grep -rnE --exclude-dir=.lake --exclude-dir=.git -e "$pat" \
    packages/leanin-fuse-device tests/passthrough)"
  rc=$?
  if [ "$rc" -eq 0 ] || [ -n "$matches" ]; then
    fail "mechanisms: $label present in scanned files: $matches"
  elif [ "$rc" -eq 1 ]; then
    ok "mechanisms: $label absent from scanned files"
  else
    fail "mechanisms: $label detector error (grep exit $rc)"
  fi

  if grep -qE -e "$pat" "$mech_fixture"; then
    ok "mechanisms: $label affirmative control matched fixture"
  else
    fail "mechanisms: $label affirmative control did not match fixture"
  fi
  grep -qE -e "$pat" "$mech_clean"
  clean_rc=$?
  if [ "$clean_rc" -eq 1 ]; then
    ok "mechanisms: $label negative control matched nothing"
  else
    fail "mechanisms: $label negative control returned $clean_rc (expected no match)"
  fi
done

# Group 4: process vocabulary in changed repository files and contract files -----------

vocab_patterns=(
  '\b[p]lanner\b'
  '\b[c]oder\b'
  '\b[r]eviewer\b'
  '\b[w]orkflow\b'
  '\bfeature[[:space:]]lead\b'
  '\b[D]AG\b'
  '\bwork[-][D]AG\b'
  '\bcontract[-]runner\b'
  '\bdrift[-]check\b'
  '\brun[[:space:]]report\b'
  '\b[p]inned[[:space:]]S[0-9]'
  '\b[p]inned[[:space:]]revisions?\b'
  '\b[i]tem[[:space:]]base\b'
  '\b[o]wned[-[:space:]](paths?|files|sources)\b'
  '\b[s]lice[[:space:]]S[0-9]'
)

vocab_fixture="$tmp/vocabulary.fixture"
{
  printf '%s%s\n' 'plan' 'ner'
  printf '%s%s\n' 'co' 'der'
  printf '%s%s\n' 'review' 'er'
  printf '%s%s\n' 'work' 'flow'
  printf '%s %s\n' 'feature' 'lead'
  printf '%s%s\n' 'DA' 'G'
  printf '%s%s%s%s\n' 'work' '-' 'DA' 'G'
  printf '%s%s\n' 'contract' '-runner'
  printf '%s%s\n' 'drift' '-check'
  printf '%s %s\n' 'run' 'report'
  printf '%s%s %s\n' 'pin' 'ned' 'S2'
  printf '%s%s %s\n' 'pin' 'ned' 'revisions'
  printf '%s%s %s\n' 'it' 'em' 'base'
  printf '%s%s %s\n' 'own' 'ed' 'path'
  printf '%s%s %s\n' 'own' 'ed' 'files'
  printf '%s%s %s\n' 'own' 'ed' 'sources'
  printf '%s%s %s\n' 'sli' 'ce' 'S1'
} > "$vocab_fixture"
vocab_clean="$tmp/vocabulary.clean"
printf '%s\n' 'clean fixture with ordinary prose and identifiers' > "$vocab_clean"

vocab_files=()
while IFS= read -r path; do
  [ -n "$path" ] || continue
  if [ -f "$path" ]; then
    vocab_files+=("$path")
  fi
done < <(
  {
    find tests/passthrough -type f -not -path '*/.lake/*' -not -path '*/.git/*'
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      case "$path" in
        packages/leanin-fuse/*|packages/leanin-fuse-device/*|tests/device/*|tests/passthrough/*)
          printf '%s\n' "$path" ;;
      esac
    done < "$changed_list"
  } | LC_ALL=C sort -u
)

for i in "${!vocab_patterns[@]}"; do
  pat="${vocab_patterns[$i]}"
  label="pattern-$((i + 1))"
  matches="$(grep -nEi -e "$pat" "${vocab_files[@]}")"
  rc=$?
  if [ "$rc" -eq 0 ] || [ -n "$matches" ]; then
    fail "vocabulary: $label present in contract files: $matches"
  elif [ "$rc" -eq 1 ]; then
    ok "vocabulary: $label absent from contract files"
  else
    fail "vocabulary: $label detector error (grep exit $rc)"
  fi

  if grep -qEi -e "$pat" "$vocab_fixture"; then
    ok "vocabulary: $label affirmative control matched fixture"
  else
    fail "vocabulary: $label affirmative control did not match fixture"
  fi
  grep -qEi -e "$pat" "$vocab_clean"
  clean_rc=$?
  if [ "$clean_rc" -eq 1 ]; then
    ok "vocabulary: $label negative control matched nothing"
  else
    fail "vocabulary: $label negative control returned $clean_rc (expected no match)"
  fi
done

# Group 5: container-tool dependency absence in repository scripts ----------------------

container_pattern='[d]ocker'
container_files=(
  tests/passthrough/*.sh
  tests/passthrough/vm/guest_test.sh
  tests/passthrough/vm/flake.nix
  packages/leanin-fuse-device/lakefile.lean
  tests/passthrough/MountedPassthrough.lean
)
container_matches="$(grep -niE -e "$container_pattern" "${container_files[@]}")"
rc=$?
if [ "$rc" -eq 0 ] || [ -n "$container_matches" ]; then
  fail "container-tool: dependency reference present: $container_matches"
elif [ "$rc" -eq 1 ]; then
  ok "container-tool: no dependency reference in repository scripts"
else
  fail "container-tool: detector error (grep exit $rc)"
fi

container_fixture="$tmp/container.fixture"
{
  printf '%s%s\n' 'doc' 'ker'
  printf '%s%s\n' 'Doc' 'ker'
} > "$container_fixture"
container_clean="$tmp/container.clean"
printf '%s\n' 'clean fixture with ordinary shell commands' > "$container_clean"

if grep -qEi -e "$container_pattern" "$container_fixture"; then
  ok "container-tool: affirmative control matched fixture"
else
  fail "container-tool: affirmative control did not match fixture"
fi
grep -qEi -e "$container_pattern" "$container_clean"
clean_rc=$?
if [ "$clean_rc" -eq 1 ]; then
  ok "container-tool: negative control matched nothing"
else
  fail "container-tool: negative control returned $clean_rc (expected no match)"
fi

mounted_passthrough=tests/passthrough/MountedPassthrough.lean
absent_server_fixture="$tmp/absent-server.fixture"
printf '%s\n' 'CachedProjection.Bridge' 'Control.Executor' 'Runtime.Handle.submit' \
  'startCarriers' > "$absent_server_fixture"
absent_server_clean="$tmp/absent-server.clean"
printf '%s\n' 'clean fixture with ordinary server identifiers' > "$absent_server_clean"
for triple in \
  'CachedProjection\.Bridge|cached-projection-bridge' \
  'Control\.Executor|control-executor' \
  'Runtime\.Handle\.submit|runtime-handle-submit' \
  'startCarriers|start-carriers'; do
  pat="${triple%%|*}"
  label="${triple##*|}"
  if grep -qE -e "$pat" "$absent_server_fixture"; then
    ok "absence: $label affirmative control matched fixture"
  else
    fail "absence: $label affirmative control did not match fixture"
  fi
  matches="$(grep -nE -e "$pat" "$mounted_passthrough" || true)"
  if [ -z "$matches" ]; then
    ok "absence: $label absent from MountedPassthrough.lean"
  else
    fail "absence: $label present in MountedPassthrough.lean: $matches"
  fi
  grep -qE -e "$pat" "$absent_server_clean"
  clean_rc=$?
  if [ "$clean_rc" -eq 1 ]; then
    ok "absence: $label negative control matched nothing"
  else
    fail "absence: $label negative control returned $clean_rc (expected no match)"
  fi
done

# The mounted server uses the caller's explicit runtime and the shared-runtime entry points.
mounted_runtime_fixture="$tmp/mounted-runtime.fixture"
printf '%s\n' 'LeanIn.Sched.Executor.new' 'Device.runMountedAsync' 'MountOptions' \
  > "$mounted_runtime_fixture"
mounted_runtime_clean="$tmp/mounted-runtime.clean"
printf '%s\n' 'clean fixture with ordinary server identifiers' > "$mounted_runtime_clean"
for triple in \
  'LeanIn\.Sched\.Executor\.new|explicit-executor' \
  'Device\.runMountedAsync|shared-runtime-entry' \
  'MountOptions|mount-options'; do
  pat="${triple%%|*}"
  label="${triple##*|}"
  if grep -qE -e "$pat" "$mounted_runtime_fixture"; then
    ok "runtime: $label affirmative control matched fixture"
  else
    fail "runtime: $label affirmative control did not match fixture"
  fi
  matches="$(grep -nE -e "$pat" "$mounted_passthrough" || true)"
  if [ -n "$matches" ]; then
    ok "runtime: $label present in MountedPassthrough.lean"
  else
    fail "runtime: $label absent from MountedPassthrough.lean"
  fi
  grep -qE -e "$pat" "$mounted_runtime_clean"
  clean_rc=$?
  if [ "$clean_rc" -eq 1 ]; then
    ok "runtime: $label negative control matched nothing"
  else
    fail "runtime: $label negative control returned $clean_rc (expected no match)"
  fi
done

old_mounted_pat='Device\.runMounted([^A-Za-z0-9_]|$)'
old_mounted_fixture="$tmp/old-mounted.fixture"
printf '%s\n' 'Device.runMounted mounted stop config handler hooks' \
  > "$old_mounted_fixture"
old_mounted_clean="$tmp/old-mounted.clean"
printf '%s\n' 'Device.runMountedAsync options stop config handler hooks' \
  > "$old_mounted_clean"
if grep -qE -e "$old_mounted_pat" "$old_mounted_fixture"; then
  ok "runtime: removed Device.runMounted detector affirmative control matched fixture"
else
  fail "runtime: removed Device.runMounted detector affirmative control did not match fixture"
fi
old_matches="$(grep -nE -e "$old_mounted_pat" "$mounted_passthrough" || true)"
if [ -z "$old_matches" ]; then
  ok "runtime: removed Device.runMounted call absent from MountedPassthrough.lean"
else
  fail "runtime: removed Device.runMounted call present in MountedPassthrough.lean: $old_matches"
fi
grep -qE -e "$old_mounted_pat" "$old_mounted_clean"
old_clean_rc=$?
if [ "$old_clean_rc" -eq 1 ]; then
  ok "runtime: removed Device.runMounted detector negative control matched nothing"
else
  fail "runtime: removed Device.runMounted detector negative control returned $old_clean_rc (expected no match)"
fi

if [ "$failed" -ne 0 ]; then
  echo "FAIL PASS7 scope/absence audit" >&2
  exit 1
fi
echo "ok   PASS7 scope/absence audit"
exit 0
