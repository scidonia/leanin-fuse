#!/usr/bin/env bash
# Read-only CP16 audit for the cached-projection example package and its deterministic checks.
# Verifies changed-path confinement and unchanged non-owned surfaces relative to the base revision,
# package requirements, imports and the module set, forbidden source tokens, absence of the
# removed bridge and any second executor/carrier set in example sources, direct
# Service.handleRequestAsync composition with affirmative detector controls, the read-only
# invariant, runner integration, and its own read-only behavior. Prints one `ok CP16/<label>`
# or `FAIL CP16/<label>: <detail>` line per check and a final `ok CP16 (7 checks)` line when every
# check passes.

BASE="a4d164bd0813801ad49b166dcc1ce298289a488d"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SELF="$ROOT/tests/example/audit.sh"
RUNSH="$ROOT/tests/example/run.sh"
CHECK="$ROOT/tests/example/CachedProjectionCheck.lean"
EXAMPLE_DIR="$ROOT/examples/cached-projection"
LAKE="$EXAMPLE_DIR/lakefile.lean"
MANIFEST="$EXAMPLE_DIR/lake-manifest.json"
ROOTMOD="$EXAMPLE_DIR/CachedProjection.lean"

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

# A1 — permitted change paths and unchanged non-owned surfaces relative to the base revision
detail_reset
owned_path() {
  case "$1" in
    Fuse/*|README.md|AGENTS.md|ROADMAP.md) return 0 ;;
    examples/cached-projection/*|examples/writable-projection/*) return 0 ;;
    packages/leanin-fuse/*|packages/leanin-fuse-device/*) return 0 ;;
    tests/example/*|tests/device/*|tests/passthrough/*|tests/mounted/*|\
    tests/writable-example/*|tests/writable-mounted/*) return 0 ;;
    tests/FuseCheck.lean|tests/FuseSessionCheck.lean|tests/FuseProjectionCheck.lean|\
    tests/FuseMemCheck.lean) return 0 ;;
    tests/abi/*|tests/session.contract.md|tests/wire.contract.md|\
    tests/write-model.contract.md) return 0 ;;
    *) return 1 ;;
  esac
}
a1_paths="$( {
  git -C "$ROOT" diff --name-only "$BASE" 2>/dev/null || true
  git -C "$ROOT" diff --cached --name-only "$BASE" 2>/dev/null || true
  git -C "$ROOT" ls-files --others --exclude-standard -- . 2>/dev/null || true
} | sort -u )"
while IFS= read -r path; do
  [ -z "$path" ] && continue
  if ! owned_path "$path"; then
    detail_add "path outside permitted change prefixes: $path"
  fi
done <<< "$a1_paths"
if ! git -C "$ROOT" diff --exit-code "$BASE" -- \
  Fuse Fuse.lean LICENSE NOTICE README.md ROADMAP.md AGENTS.md .gitignore flake.nix flake.lock \
  lakefile.lean lake-manifest.json lean-toolchain \
  ':(exclude)Fuse/*' ':(exclude)README.md' ':(exclude)ROADMAP.md' ':(exclude)AGENTS.md' \
  examples ':(exclude)examples/cached-projection' ':(exclude)examples/writable-projection' \
  packages ':(exclude)packages/leanin-fuse' ':(exclude)packages/leanin-fuse-device' \
  tests ':(exclude)tests/example' ':(exclude)tests/device' ':(exclude)tests/passthrough' \
    ':(exclude)tests/mounted' ':(exclude)tests/writable-example' ':(exclude)tests/writable-mounted' \
    ':(exclude)tests/FuseCheck.lean' ':(exclude)tests/FuseSessionCheck.lean' \
    ':(exclude)tests/FuseProjectionCheck.lean' ':(exclude)tests/FuseMemCheck.lean' \
    ':(exclude)tests/abi' ':(exclude)tests/session.contract.md' \
    ':(exclude)tests/wire.contract.md' ':(exclude)tests/write-model.contract.md' \
  > "$TMP_DIR/a1_surface" 2>&1; then
  detail_add "non-owned surface diff present"
fi
if ! git -C "$ROOT" diff --cached --exit-code "$BASE" -- \
  Fuse Fuse.lean LICENSE NOTICE README.md ROADMAP.md AGENTS.md .gitignore flake.nix flake.lock \
  lakefile.lean lake-manifest.json lean-toolchain \
  ':(exclude)Fuse/*' ':(exclude)README.md' ':(exclude)ROADMAP.md' ':(exclude)AGENTS.md' \
  examples ':(exclude)examples/cached-projection' ':(exclude)examples/writable-projection' \
  packages ':(exclude)packages/leanin-fuse' ':(exclude)packages/leanin-fuse-device' \
  tests ':(exclude)tests/example' ':(exclude)tests/device' ':(exclude)tests/passthrough' \
    ':(exclude)tests/mounted' ':(exclude)tests/writable-example' ':(exclude)tests/writable-mounted' \
    ':(exclude)tests/FuseCheck.lean' ':(exclude)tests/FuseSessionCheck.lean' \
    ':(exclude)tests/FuseProjectionCheck.lean' ':(exclude)tests/FuseMemCheck.lean' \
    ':(exclude)tests/abi' ':(exclude)tests/session.contract.md' \
    ':(exclude)tests/wire.contract.md' ':(exclude)tests/write-model.contract.md' \
  > "$TMP_DIR/a1_surface_staged" 2>&1; then
  detail_add "staged non-owned surface diff present"
fi
if detail_has; then report_fail A1 "$(detail_text)"; else report_ok A1; fi

# A2 — package requirements
detail_reset
require_count="$(grep -c '^require ' "$LAKE" || true)"
if [ "$require_count" != "2" ]; then
  detail_add "lakefile require count $require_count expected 2"
fi
grep -qxF 'require leanin from git "https://github.com/scidonia/leanin" @ "v0.32.1"' "$LAKE" \
  || detail_add "lakefile missing exact leanin require"
grep -qxF 'require fuse from "../.."' "$LAKE" \
  || detail_add "lakefile missing exact fuse require"
while IFS= read -r line; do
  [ -z "$line" ] && continue
  case "$line" in
    'require leanin from git "https://github.com/scidonia/leanin" @ "v0.32.1"'|\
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
grep -qF '"rev": "69a9c3a6415751ff5d0b8751c2cfabe79671caa0"' "$MANIFEST" \
  || detail_add "manifest missing leanin rev"
grep -qF '"inputRev": "v0.32.1"' "$MANIFEST" \
  || detail_add "manifest missing leanin inputRev"
if grep -qE 'leanin-fuse|LeanInFuseDevice|LeanInFuse' "$LAKE" "$MANIFEST"; then
  detail_add "forbidden package reference in lakefile or manifest"
fi
if detail_has; then report_fail A2 "$(detail_text)"; else report_ok A2; fi

# A3 — imports and module set without a bridge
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
  find "$EXAMPLE_DIR" \
    \( -path '*/.lake' -o -path '*/.lake/*' -o -path "$LAKE" \) -prune \
    -o -type f -name '*.lean' -print
  find "$ROOT/tests/example" -maxdepth 1 -type f -name '*.lean' -print
} )
if [ -e "$EXAMPLE_DIR/CachedProjection/Bridge.lean" ]; then
  detail_add "Bridge.lean present"
fi
for expected in CachedProjection.Types CachedProjection.Locks CachedProjection.Files \
  CachedProjection.Service; do
  grep -qxF "import $expected" "$ROOTMOD" || detail_add "root module missing import $expected"
done
if grep -q '^import CachedProjection.Bridge' "$ROOTMOD"; then
  detail_add "root module still imports CachedProjection.Bridge"
fi
root_import_count="$(grep -c '^import ' "$ROOTMOD" || true)"
if [ "$root_import_count" != "4" ]; then
  detail_add "root module import count $root_import_count expected 4"
fi
if [ "$(grep -c '^import ' "$ROOTMOD" || true)" != "4" ]; then
  detail_add "root module import count mismatch"
fi
while IFS= read -r file; do
  if grep -qE '^import .*(LeanInFuse|LeanInFuseDevice|P3|P4)' "$file"; then
    detail_add "forbidden module import in $file"
  fi
done < <( {
  find "$EXAMPLE_DIR" -path '*/.lake' -prune -o -type f -name '*.lean' -print
  find "$ROOT/tests/example" -maxdepth 1 -type f -name '*.lean' -print
} )
if detail_has; then report_fail A3 "$(detail_text)"; else report_ok A3; fi

# A4 — forbidden mechanisms in owned Lean sources, run.sh, and audit.sh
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
  find "$EXAMPLE_DIR" \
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
audit_bad="$(grep -nE '(^|[;&|][[:space:]]*)[[:space:]]*(sleep|timeout|flock|curl|wget|nc)[[:space:]]' "$SELF" || true)"
if [ -n "$audit_bad" ]; then
  while IFS= read -r match; do
    [ -z "$match" ] && continue
    detail_add "audit.sh forbidden usage: $match"
  done <<< "$audit_bad"
fi
if detail_has; then report_fail A4 "$(detail_text)"; else report_ok A4; fi

# A5 — no bridge/executor/carrier set, direct Service.handleRequestAsync composition,
# affirmative controls, and the read-only invariant
detail_reset
ABSENT_EXAMPLE='CachedProjection\.Bridge|\bBridge\b|Runtime\.Handle\.submit|\bSched\.Executor\b|startCarriers|\bHandle\.submit\b'
ABSENT_CHECK='CachedProjection\.Bridge|\bBridge\b|Runtime\.Handle\.submit|startCarriers|\bHandle\.submit\b'
while IFS= read -r file; do
  matches="$(grep -nE -- "$ABSENT_EXAMPLE" "$file" || true)"
  if [ -n "$matches" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      detail_add "forbidden example token $file:$match"
    done <<< "$matches"
  fi
done < <(find "$EXAMPLE_DIR" \
  \( -path '*/.lake' -o -path '*/.lake/*' \) -prune \
  -o -type f -name '*.lean' -print)
while IFS= read -r file; do
  matches="$(grep -nE -- "$ABSENT_CHECK" "$file" || true)"
  if [ -n "$matches" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      detail_add "forbidden check token $file:$match"
    done <<< "$matches"
  fi
done < <(find "$ROOT/tests/example" -maxdepth 1 -type f -name '*.lean' -print)
executor_count="$(grep -c 'LeanIn\.Sched\.Executor\.new' "$CHECK" || true)"
if [ "$executor_count" != "1" ]; then
  detail_add "check harness executor count $executor_count expected 1 (no second executor)"
fi
if grep -q 'startCarriers' "$CHECK"; then
  detail_add "check harness starts its own carriers"
fi
# Affirmative control for the absence detector: the same pattern must match a known-present
# control file in the temporary directory.
printf '%s\n' 'CachedProjection.Bridge' 'Runtime.Handle.submit' 'Sched.Executor' 'startCarriers' \
  > "$TMP_DIR/control.absent"
if ! grep -qE -- "$ABSENT_EXAMPLE" "$TMP_DIR/control.absent"; then
  detail_add "absence detector control failed to match known-present tokens"
fi
# Direct composition presence with an affirmative control.
if ! grep -qF 'Service.handleRequestAsync' "$ROOTMOD"; then
  detail_add "root module doc lacks direct Service.handleRequestAsync composition"
fi
if ! grep -qF 'Service.handleRequestAsync' "$CHECK"; then
  detail_add "check lacks Service.handleRequestAsync composition"
fi
if ! grep -qF 'def handleRequestAsync' "$EXAMPLE_DIR/CachedProjection/Service.lean"; then
  detail_add "Service lacks handleRequestAsync definition"
fi
printf '%s\n' 'Service.handleRequestAsync' > "$TMP_DIR/control.direct"
if ! grep -qF 'Service.handleRequestAsync' "$TMP_DIR/control.direct"; then
  detail_add "presence detector control failed to match known-present token"
fi
# Read-only invariant: the root doc states read-only refusal and the check still asserts rofs
# write-intent refusal and the readOnlyRefusals counter.
if ! grep -qF 'read-only' "$ROOTMOD"; then
  detail_add "root module doc lacks read-only invariant"
fi
if ! grep -qF 'rofs' "$CHECK"; then
  detail_add "check lacks rofs write-intent refusal assertions"
fi
if ! grep -qF 'readOnlyRefusals' "$CHECK"; then
  detail_add "check lacks readOnlyRefusals assertions"
fi
if detail_has; then report_fail A5 "$(detail_text)"; else report_ok A5; fi

# A6 — runner integration and preserved base bytes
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
if git -C "$ROOT" show "$BASE:tests/example/run.sh" > "$TMP_DIR/run.base" 2>"$TMP_DIR/git.err"; then
  if ! cmp -s "$TMP_DIR/run.base" "$RUNSH"; then
    detail_add "run.sh differs from base bytes"
  fi
else
  detail_add "git show base run.sh failed"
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
if [ "$TOTAL" != "7" ]; then
  detail_add "total check count $TOTAL expected 7"
fi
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
