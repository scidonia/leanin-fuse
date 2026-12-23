#!/usr/bin/env bash
# Read-only CP16 audit for the cached-projection example package and its contract/check files.
# Verifies owned-path confinement, unchanged non-owned surfaces, package requirements, imports,
# forbidden source tokens, S1 byte preservation, runner integration, and its own read-only
# behavior. Prints one `ok CP16/<label>` or `FAIL CP16/<label>: <detail>` line per check and a
# final `ok CP16 (7 checks)` line when every check passes.

BASE="1ed21d2d44b39bb5579e5238a89340243de336b8"
S1="f35f0e77a42a096c60d11a382911fd9c64723fe3"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SELF="$ROOT/tests/example/audit.sh"
RUNSH="$ROOT/tests/example/run.sh"
LAKE="$ROOT/examples/cached-projection/lakefile.lean"
MANIFEST="$ROOT/examples/cached-projection/lake-manifest.json"
BRIDGE="$ROOT/examples/cached-projection/CachedProjection/Bridge.lean"
ROOTMOD="$ROOT/examples/cached-projection/CachedProjection.lean"
CONTRACT="$ROOT/tests/example/cached-projection.contract.md"
CHECK="$ROOT/tests/example/CachedProjectionCheck.lean"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

DETAIL="$TMP_DIR/detail"
detail_reset() {
  : > "$DETAIL"
}
detail_add() {
  printf '%s; ' "$1" >> "$DETAIL"
}
detail_has() {
  [ -s "$DETAIL" ]
}
detail_text() {
  local text
  text="$(<"$DETAIL")"
  printf '%s' "${text%; }"
}

PASS_COUNT=0
FAIL_COUNT=0
TOTAL=7

report_ok() {
  printf 'ok CP16/%s\n' "$1"
  PASS_COUNT=$((PASS_COUNT + 1))
}
report_fail() {
  printf 'FAIL CP16/%s: %s\n' "$1" "$2"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

STATUS_AT_START="$(git -C "$ROOT" status --porcelain)"

# A1 — owned paths and unchanged surfaces
detail_reset
a1_unstaged="$(git -C "$ROOT" diff --name-only "$BASE" -- . \
  ':(exclude)examples/cached-projection' ':(exclude)tests/example' 2>&1 || true)"
if [ -n "$a1_unstaged" ]; then
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    detail_add "unstaged outside owned: $line"
  done <<< "$a1_unstaged"
fi
a1_cached="$(git -C "$ROOT" diff --cached --name-only "$BASE" -- . \
  ':(exclude)examples/cached-projection' ':(exclude)tests/example' 2>&1 || true)"
if [ -n "$a1_cached" ]; then
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    detail_add "staged outside owned: $line"
  done <<< "$a1_cached"
fi
a1_untracked="$(git -C "$ROOT" ls-files --others --exclude-standard -- . \
  ':(exclude)examples/cached-projection' ':(exclude)tests/example' 2>&1 || true)"
if [ -n "$a1_untracked" ]; then
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    detail_add "untracked outside owned: $line"
  done <<< "$a1_untracked"
fi
if ! git -C "$ROOT" diff --exit-code "$BASE" -- \
  Fuse packages README.md ROADMAP.md AGENTS.md flake.nix lakefile.lean \
  lean-toolchain lake-manifest.json tests ':(exclude)tests/example' \
  > "$TMP_DIR/a1_surface" 2>&1; then
  detail_add "unchanged surface diff present"
fi
a1_paths="$( {
  git -C "$ROOT" diff --name-only "$BASE" 2>/dev/null
  git -C "$ROOT" diff --cached --name-only "$BASE" 2>/dev/null
  git -C "$ROOT" ls-files --others --exclude-standard -- . 2>/dev/null
} )"
while IFS= read -r path; do
  [ -z "$path" ] && continue
  case "$path" in
    examples/cached-projection/*|tests/example/*) ;;
    *) detail_add "path outside owned prefixes: $path" ;;
  esac
done <<< "$a1_paths"
if detail_has; then report_fail A1 "$(detail_text)"; else report_ok A1; fi

# A2 — package requirements
detail_reset
require_count="$(grep -c '^require ' "$LAKE" || true)"
if [ "$require_count" != "2" ]; then
  detail_add "lakefile require count $require_count expected 2"
fi
grep -qxF 'require leanin from git "https://github.com/scidonia/leanin" @ "v0.31.0"' "$LAKE" \
  || detail_add "lakefile missing exact leanin require"
grep -qxF 'require fuse from "../.."' "$LAKE" \
  || detail_add "lakefile missing exact fuse require"
while IFS= read -r line; do
  [ -z "$line" ] && continue
  case "$line" in
    'require leanin from git "https://github.com/scidonia/leanin" @ "v0.31.0"'|\
    'require fuse from "../.."') ;;
    *) detail_add "lakefile unexpected require: $line" ;;
  esac
done <<< "$(grep '^require ' "$LAKE" || true)"

manifest_count() {
  local pattern="$1"
  local expected="$2"
  local label="$3"
  local count
  count="$(grep -c -- "$pattern" "$MANIFEST" || true)"
  if [ "$count" != "$expected" ]; then
    detail_add "manifest $label count $count expected $expected"
  fi
}
manifest_count '"type":' 3 "type"
manifest_count '"type": "path"' 2 "path type"
manifest_count '"type": "git"' 1 "git type"
manifest_count '"url":' 1 "url"
manifest_count '"rev":' 1 "rev"
manifest_count '"inputRev":' 1 "inputRev"
manifest_count '"dir":' 2 "dir"
manifest_count '"name":' 4 "name"
grep -qF '"name": "fuse"' "$MANIFEST" || detail_add "manifest missing fuse package"
grep -qF '"name": "leanin"' "$MANIFEST" || detail_add "manifest missing leanin package"
grep -qF '"name": "«leanin-core»"' "$MANIFEST" || detail_add "manifest missing leanin-core package"
grep -qF '"dir": "../.."' "$MANIFEST" || detail_add "manifest missing fuse dir"
grep -qF '"dir": ".lake/packages/leanin/leanin-core"' "$MANIFEST" \
  || detail_add "manifest missing leanin-core dir"
grep -qF '"url": "https://github.com/scidonia/leanin"' "$MANIFEST" \
  || detail_add "manifest missing leanin url"
grep -qF '"rev": "3eac1a15a77ece901ddb66cbfc07e9f195114cba"' "$MANIFEST" \
  || detail_add "manifest missing leanin rev"
grep -qF '"inputRev": "v0.31.0"' "$MANIFEST" \
  || detail_add "manifest missing leanin inputRev"
if grep -qE 'leanin-fuse|LeanInFuseDevice|LeanInFuse' "$LAKE" "$MANIFEST"; then
  detail_add "forbidden package reference in lakefile or manifest"
fi
if detail_has; then report_fail A2 "$(detail_text)"; else report_ok A2; fi

# A3 — imports
detail_reset
while IFS= read -r file; do
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    module="${line#import }"
    case "$module" in
      Std|LeanIn|LeanIn.*|CachedProjection|CachedProjection.*|Fuse|Fuse.*) ;;
      *) detail_add "disallowed import $module in $file" ;;
    esac
  done < <(grep '^import ' "$file" || true)
done < <( {
  find "$ROOT/examples/cached-projection" \
    \( -path '*/.lake' -o -path '*/.lake/*' -o -path "$LAKE" \) -prune \
    -o -type f -name '*.lean' -print
  find "$ROOT/tests/example" -maxdepth 1 -type f -name '*.lean' -print
} )
bridge_import_count="$(grep -c '^import ' "$BRIDGE" || true)"
if [ "$bridge_import_count" != "4" ]; then
  detail_add "Bridge import count $bridge_import_count expected 4"
fi
for expected in CachedProjection.Service LeanIn.Runtime.Basic LeanIn.Sched.Executor LeanIn.Task.Error; do
  grep -qxF "import $expected" "$BRIDGE" || detail_add "Bridge missing import $expected"
done
while IFS= read -r line; do
  [ -z "$line" ] && continue
  case "$line" in
    'import CachedProjection.Service'|'import LeanIn.Runtime.Basic'|\
    'import LeanIn.Sched.Executor'|'import LeanIn.Task.Error') ;;
    *) detail_add "Bridge unexpected import: $line" ;;
  esac
done <<< "$(grep '^import ' "$BRIDGE" || true)"
for expected in CachedProjection.Types CachedProjection.Locks CachedProjection.Files \
  CachedProjection.Service CachedProjection.Bridge; do
  grep -qxF "import $expected" "$ROOTMOD" || detail_add "root module missing import $expected"
done
root_import_count="$(grep -c '^import ' "$ROOTMOD" || true)"
if [ "$root_import_count" != "5" ]; then
  detail_add "root module import count $root_import_count expected 5"
fi
if detail_has; then report_fail A3 "$(detail_text)"; else report_ok A3; fi

# A4 — forbidden mechanisms in owned Lean sources and run.sh
detail_reset
LEAN_FORBIDDEN='IO\.asTask|Thread\.create|pthread_create|\bsorry\b|\bnative_decide\b|\baxiom\b|\bmonoMsNow\b|\bmonotonic\b|\bIO\.sleep\b|\bSystem\.time\b|\bIO\.monoNanosNow\b|/dev/fuse|\bmount\b|\bnetwork\b|\bSocket\b|\bIO\.Process\.(spawn|run|output|check|wait)\b|\bLeanIn\.Net\b|\bIO\.Ref\b'
while IFS= read -r file; do
  matches="$(grep -nE -- "$LEAN_FORBIDDEN" "$file" || true)"
  if [ -n "$matches" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      detail_add "forbidden token $file:$match"
    done <<< "$matches"
  fi
done < <( {
  find "$ROOT/examples/cached-projection" \
    \( -path '*/.lake' -o -path '*/.lake/*' \) -prune \
    -o -type f -name '*.lean' -print
  find "$ROOT/tests/example" -maxdepth 1 -type f -name '*.lean' -print
} )
run_bad="$(grep -nE '(^|[^A-Za-z])(sleep|timeout|flock|curl|wget|nc)([^A-Za-z]|$)|/dev/fuse' "$RUNSH" || true)"
if [ -n "$run_bad" ]; then
  while IFS= read -r match; do
    [ -z "$match" ] && continue
    detail_add "run.sh forbidden usage: $match"
  done <<< "$run_bad"
fi
if detail_has; then report_fail A4 "$(detail_text)"; else report_ok A4; fi

# A5 — S1 bytes preserved
detail_reset
if git -C "$ROOT" show "$S1:tests/example/run.sh" > "$TMP_DIR/run.s1" 2>"$TMP_DIR/git.err"; then
  cmp -s "$TMP_DIR/run.s1" "$RUNSH" || detail_add "run.sh differs from S1 bytes"
else
  detail_add "git show S1 run.sh failed"
fi
hash_matches() {
  local rel="$1"
  local expected="$2"
  local out
  local actual
  out="$(sha256sum "$ROOT/$rel" 2>/dev/null || true)"
  actual="${out%% *}"
  if [ "$actual" != "$expected" ]; then
    detail_add "hash mismatch $rel: got $actual expected $expected"
  fi
}
hash_matches "examples/cached-projection/CachedProjection/Types.lean" \
  "b1fdddfcdb3c5aafb2b5b30772179dacd6a1230c70c55210b7a471c0cb2ca1a0"
hash_matches "examples/cached-projection/CachedProjection/Locks.lean" \
  "056ee9ce123f23ae64a085b57fdd004614a2c8ff841955e4843badc7a70a2137"
hash_matches "examples/cached-projection/CachedProjection/Files.lean" \
  "0b1b436544c06732a1ed2af2f1cfb1ae369dfa191495cc60af851a0f57fb76d3"
hash_matches "examples/cached-projection/CachedProjection/Service.lean" \
  "616781b885065d1c8b73fb642a0c1953278cca9141f8d2f1de589a7512f5ae49"
hash_matches "examples/cached-projection/lakefile.lean" \
  "0f3839e6ef5a0539e8922cd7361f83bcf9b91c1ef8aef20a80697c06f9247a28"
hash_matches "examples/cached-projection/lake-manifest.json" \
  "296df3ce81311a739285d9301eebeaaee13f633a522e63b15aacb39f388ca061"
hash_matches "examples/cached-projection/lean-toolchain" \
  "ca5f1f601d34c49079e38d7e7041eb0f2a9c227fbc1df0f404820069a052330c"
root_numstat="$(git -C "$ROOT" diff --numstat "$S1" -- examples/cached-projection/CachedProjection.lean || true)"
root_added=""
root_deleted=""
root_path=""
IFS=$'\t' read -r root_added root_deleted root_path <<< "$root_numstat"
if [ "$root_added" != "6" ] || [ "$root_deleted" != "0" ] || \
  [ "$root_path" != "examples/cached-projection/CachedProjection.lean" ]; then
  detail_add "root module numstat: $root_numstat"
fi
git -C "$ROOT" diff --unified=0 --no-color "$S1" -- \
  examples/cached-projection/CachedProjection.lean > "$TMP_DIR/root.diff" 2>/dev/null || true
grep '^+' "$TMP_DIR/root.diff" | grep -v '^+++' > "$TMP_DIR/root.added" || true
root_removed_lines="$(grep '^-' "$TMP_DIR/root.diff" | grep -v '^---' || true)"
printf '%s\n' \
  '+import CachedProjection.Bridge' \
  '+' \
  '+`CachedProjection.Bridge` wraps a `Service` in a LeanIn task executor with started carriers and' \
  '+exposes `Bridge.handle : Fuse.Request → IO (Except Fuse.Errno Fuse.Reply)`, the shape a mounted' \
  '+pump handler wraps, submitting each request through `Runtime.Handle.submit` with a fresh' \
  '+per-submission stop task and `Bridge.close` stopping and joining the carriers idempotently.' \
  > "$TMP_DIR/root.expected"
if ! cmp -s "$TMP_DIR/root.expected" "$TMP_DIR/root.added"; then
  detail_add "root added lines: $(<"$TMP_DIR/root.added")"
fi
if [ -n "$root_removed_lines" ]; then
  detail_add "root removed lines: $root_removed_lines"
fi
hash_matches "examples/cached-projection/CachedProjection.lean" \
  "3e9a23d57ca70036e351d0a5bb7d42ceb2030b6b1d362efbc3d416540b589c82"
if [ ! -f "$BRIDGE" ]; then
  detail_add "Bridge.lean absent"
fi
if git -C "$ROOT" show "$S1:tests/example/cached-projection.contract.md" > "$TMP_DIR/contract.s1" 2>/dev/null; then
  s1_size="$(wc -c < "$TMP_DIR/contract.s1")"
  head -c "$s1_size" "$CONTRACT" > "$TMP_DIR/contract.head"
  cmp -s "$TMP_DIR/contract.s1" "$TMP_DIR/contract.head" || detail_add "contract.md S1 prefix differs"
else
  detail_add "git show S1 contract.md failed"
fi
git -C "$ROOT" diff --unified=0 --no-color "$S1" -- \
  tests/example/CachedProjectionCheck.lean > "$TMP_DIR/check.diff" 2>/dev/null || true
grep '^-' "$TMP_DIR/check.diff" | grep -v '^---' > "$TMP_DIR/check.del" || true
while IFS= read -r line; do
  [ -z "$line" ] && continue
  case "$line" in
    *"Groups CP1 through CP12"*|*'("CP12", cp12Group)'*) ;;
    *) detail_add "unexpected deleted line: $line" ;;
  esac
done < "$TMP_DIR/check.del"
grep -q 'Groups CP1 through CP15' "$CHECK" || detail_add "check header group range not updated"
grep -q '("CP13", cp13Group)' "$CHECK" || detail_add "missing CP13 registration"
grep -q '("CP14", cp14Group)' "$CHECK" || detail_add "missing CP14 registration"
grep -q '("CP15", cp15Group)' "$CHECK" || detail_add "missing CP15 registration"
if detail_has; then report_fail A5 "$(detail_text)"; else report_ok A5; fi

# A6 — runner integration
detail_reset
grep -qF 'pkg="$root/examples/cached-projection"' "$RUNSH" \
  || detail_add "missing package path variable"
grep -qF '(cd "$pkg" && lake build)' "$RUNSH" \
  || detail_add "missing package build invocation"
grep -qF '(cd "$pkg" && lake build cached-projection-check)' "$RUNSH" \
  || detail_add "missing check-target build invocation"
grep -qF 'mktemp -d' "$RUNSH" || detail_add "missing mktemp -d"
grep -qE 'trap [A-Za-z_]+ EXIT' "$RUNSH" || detail_add "missing EXIT cleanup trap"
grep -qF 'export CACHED_PROJECTION_CACHE_ROOT="$cache_root"' "$RUNSH" \
  || detail_add "missing cache root export"
grep -qF 'lake exe cached-projection-check' "$RUNSH" \
  || detail_add "missing check executable invocation"
grep -qF 'exit 1' "$RUNSH" || detail_add "missing nonzero failure exit"
if grep -qi 'skip' "$RUNSH"; then
  detail_add "run.sh contains skip text"
fi
if grep -qE '(^|[^A-Za-z])flock([^A-Za-z]|$)' "$RUNSH"; then
  detail_add "run.sh uses flock"
fi
run_hash_out="$(sha256sum "$RUNSH" 2>/dev/null || true)"
run_hash="${run_hash_out%% *}"
if [ "$run_hash" != "1bfe2f0702ab4f07e329c79aedf6c9fa2d15c27bda077a01bad61cdb68950104" ]; then
  detail_add "run.sh S1 hash mismatch: got $run_hash"
fi
if detail_has; then report_fail A6 "$(detail_text)"; else report_ok A6; fi

# A7 — audit script behavior
detail_reset
if [ ! -f "$SELF" ]; then
  detail_add "audit.sh missing"
fi
grep -q 'mktemp -d' "$SELF" || detail_add "script lacks mktemp -d"
grep -qE 'trap [A-Za-z_]+ EXIT' "$SELF" || detail_add "script lacks EXIT trap"
grep -q 'rm -rf' "$SELF" || detail_add "script lacks temporary directory cleanup"
grep -q 'ok CP16/' "$SELF" || detail_add "script lacks per-check ok output"
grep -q 'FAIL CP16/' "$SELF" || detail_add "script lacks FAIL output"
grep -q 'ok CP16 (' "$SELF" || detail_add "script lacks final summary output"
grep -q 'exit 0' "$SELF" || detail_add "script lacks success exit"
grep -q 'exit 1' "$SELF" || detail_add "script lacks failure exit"
status_now="$(git -C "$ROOT" status --porcelain)"
if [ "$status_now" != "$STATUS_AT_START" ]; then
  detail_add "worktree status changed during audit"
fi
if detail_has; then report_fail A7 "$(detail_text)"; else report_ok A7; fi

if [ "$FAIL_COUNT" -eq 0 ]; then
  printf 'ok CP16 (%d checks)\n' "$TOTAL"
  exit 0
else
  printf 'FAIL CP16: %d of %d checks failed\n' "$FAIL_COUNT" "$TOTAL"
  exit 1
fi
