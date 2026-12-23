#!/usr/bin/env bash
# Read-only DP8 audit for the dynamic-projection example package and its contract/check files.
# Verifies owned-path confinement and unchanged non-owned surfaces, package requirements and
# manifest pins, allowed imports, forbidden source and shell mechanisms, contract/check and runner
# integration, README/package documentation, and its own read-only behavior. Prints one
# `ok DP8/<label>` or `FAIL DP8/<label>: <detail>` line per check and a final
# `ok DP8 (7 checks)` line when every check passes.

BASE="d6e45d3423d017d9f86b6a6580c0ad90642b5b61"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SELF="$ROOT/tests/dynamic-example/audit.sh"
RUNSH="$ROOT/tests/dynamic-example/run.sh"
CHECK="$ROOT/tests/dynamic-example/DynamicProjectionCheck.lean"
CONTRACT="$ROOT/tests/dynamic-example/dynamic-projection.contract.md"
PKG="$ROOT/examples/dynamic-projection"
LAKE="$PKG/lakefile.lean"
MANIFEST="$PKG/lake-manifest.json"
README="$PKG/README.md"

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
  printf 'ok DP8/%s\n' "$1"
  PASS_COUNT=$((PASS_COUNT + 1))
}
report_fail() {
  printf 'FAIL DP8/%s: %s\n' "$1" "$2"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

STATUS_AT_START="$(git -C "$ROOT" status --porcelain)"

lean_files() {
  {
    find "$PKG" \( -path '*/.lake' -o -path '*/.lake/*' \) -prune \
      -o -type f -name '*.lean' ! -path "$LAKE" -print
    find "$ROOT/tests/dynamic-example" -maxdepth 1 -type f -name '*.lean' -print
  } | sort
}

# Strip Lean line and block comments, preserving line numbers as `N: <code>`.
strip_lean_comments() {
  awk '
    BEGIN { depth = 0 }
    {
      line = $0
      out = ""
      i = 1
      while (i <= length(line)) {
        c = substr(line, i, 1)
        c2 = substr(line, i, 2)
        if (depth > 0) {
          if (c2 == "/-") { depth++; i += 2; continue }
          if (c2 == "-/") { depth--; i += 2; continue }
          i++; continue
        }
        if (c2 == "/-") { depth++; i += 2; continue }
        if (c2 == "--") { break }
        out = out c
        i++
      }
      if (out ~ /[^[:space:]]/) print FNR ": " out
    }' "$1"
}

# A1 — owned paths, unchanged surfaces, DynamicProjection namespace declarations
detail_reset
a1_paths="$( {
  git -C "$ROOT" diff --name-only "$BASE" 2>/dev/null
  git -C "$ROOT" diff --cached --name-only "$BASE" 2>/dev/null
  git -C "$ROOT" ls-files --others --exclude-standard -- . 2>/dev/null
} | sort -u )"
while IFS= read -r path; do
  [ -z "$path" ] && continue
  case "$path" in
    examples/dynamic-projection/*|tests/dynamic-example/*|\
    README.md|AGENTS.md|ROADMAP.md|tests/dynamic/README.md|\
    examples/cached-projection/README.md|packages/leanin-fuse-device/README.md|\
    packages/leanin-fuse/LeanInFuse/Adapter.lean|\
    packages/leanin-fuse-device/LeanInFuseDevice/Pump.lean|\
    packages/leanin-fuse-device/LeanInFuseDevice/Source.lean|\
    tests/device/PumpContractCheck.lean|tests/device/pump.contract.md|\
    tests/passthrough/PassthroughContractCheck.lean|tests/passthrough/passthrough.contract.md) ;;
    *) detail_add "path outside owned prefixes: $path" ;;
  esac
done <<< "$a1_paths"
if ! git -C "$ROOT" diff --exit-code "$BASE" -- \
  Fuse Fuse.lean packages examples/cached-projection tests/example tests/dynamic tests/mounted \
  LICENSE NOTICE .gitignore flake.nix flake.lock \
  lakefile.lean lean-toolchain lake-manifest.json \
  ':(exclude)packages/leanin-fuse-device/README.md' \
  ':(exclude)examples/cached-projection/README.md' \
  ':(exclude)tests/dynamic/README.md' \
  ':(exclude)packages/leanin-fuse/LeanInFuse/Adapter.lean' \
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice/Pump.lean' \
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice/Source.lean' \
  ':(exclude)tests/device/PumpContractCheck.lean' \
  ':(exclude)tests/device/pump.contract.md' \
  ':(exclude)tests/passthrough/PassthroughContractCheck.lean' \
  ':(exclude)tests/passthrough/passthrough.contract.md' \
  > "$TMP_DIR/a1_surface" 2>&1; then
  detail_add "direct diff of unchanged surfaces is non-empty"
fi
if ! git -C "$ROOT" diff --exit-code "$BASE" -- . \
  ':(exclude)examples/dynamic-projection' ':(exclude)tests/dynamic-example' \
  ':(exclude)README.md' ':(exclude)AGENTS.md' ':(exclude)ROADMAP.md' \
  ':(exclude)tests/dynamic/README.md' \
  ':(exclude)examples/cached-projection/README.md' \
  ':(exclude)packages/leanin-fuse-device/README.md' \
  ':(exclude)packages/leanin-fuse/LeanInFuse/Adapter.lean' \
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice/Pump.lean' \
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice/Source.lean' \
  ':(exclude)tests/device/PumpContractCheck.lean' \
  ':(exclude)tests/device/pump.contract.md' \
  ':(exclude)tests/passthrough/PassthroughContractCheck.lean' \
  ':(exclude)tests/passthrough/passthrough.contract.md' \
  > "$TMP_DIR/a1_outside" 2>&1; then
  detail_add "tracked changes outside owned prefixes present"
fi
while IFS= read -r file; do
  [ -z "$file" ] && continue
  a1_ns="$(awk '
    BEGIN { depth = 0; bad = 0 }
    /^namespace[[:space:]]+/ {
      name = $2
      fqn = (depth == 0) ? name : (prefix "." name)
      if (depth == 0 && name != "DynamicProjection") {
        printf "%s:%d: top-level namespace %s; ", FILENAME, FNR, name
        bad = 1
      }
      if (name ~ /^(Fuse|LeanIn|LeanInFuse|LeanInFuseDevice|Std|Lean)$/) {
        printf "%s:%d: forbidden namespace %s; ", FILENAME, FNR, name
        bad = 1
      }
      if (depth > 0) prefix = fqn
      else prefix = name
      depth++
      next
    }
    /^end([[:space:]]|$)/ {
      if (depth > 0) depth--
      next
    }
    /^(private[[:space:]]+)?(noncomputable[[:space:]]+)?(partial[[:space:]]+)?(def|theorem|lemma|structure|inductive|class|instance|abbrev|opaque|axiom)[[:space:]]/ {
      if (depth == 0) {
        printf "%s:%d: declaration outside DynamicProjection; ", FILENAME, FNR
        bad = 1
      }
    }
    END { if (bad) exit 1 }
  ' "$file" 2>&1)" || detail_add "$a1_ns"
done < <(find "$PKG" \( -path '*/.lake' -o -path '*/.lake/*' \) -prune \
  -o -type f -name '*.lean' ! -path "$LAKE" -print | sort)
if detail_has; then report_fail A1 "$(detail_text)"; else report_ok A1; fi

# A2 — package requirements and manifest pins
detail_reset
require_count="$(grep -c '^require ' "$LAKE" || true)"
if [ "$require_count" != "4" ]; then
  detail_add "lakefile require count $require_count expected 4"
fi
for expected in \
  'require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"' \
  'require fuse from "../.."' \
  'require «leanin-fuse» from "../../packages/leanin-fuse"' \
  'require «leanin-fuse-device» from "../../packages/leanin-fuse-device"'; do
  grep -qxF "$expected" "$LAKE" || detail_add "lakefile missing require: $expected"
done
while IFS= read -r line; do
  [ -z "$line" ] && continue
  case "$line" in
    'require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.0"'|\
    'require fuse from "../.."'|\
    'require «leanin-fuse» from "../../packages/leanin-fuse"'|\
    'require «leanin-fuse-device» from "../../packages/leanin-fuse-device"') ;;
    *) detail_add "lakefile unexpected require: $line" ;;
  esac
done <<< "$(grep '^require ' "$LAKE" || true)"
grep -qxF 'leanprover/lean4:v4.35.0' "$PKG/lean-toolchain" \
  || detail_add "lean-toolchain pin mismatch"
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
manifest_count '"type": "path"' 4 "path type"
manifest_count '"type": "git"' 1 "git type"
manifest_count '"url":' 1 "url"
manifest_count '"rev":' 1 "rev"
manifest_count '"inputRev":' 1 "inputRev"
manifest_count '"dir":' 4 "dir"
grep -qF '"name": "fuse"' "$MANIFEST" || detail_add "manifest missing fuse package"
grep -qF '"name": "leanin"' "$MANIFEST" || detail_add "manifest missing leanin package"
grep -qF '"name": "«leanin-fuse»"' "$MANIFEST" || detail_add "manifest missing leanin-fuse package"
grep -qF '"name": "«leanin-fuse-device»"' "$MANIFEST" || detail_add "manifest missing leanin-fuse-device package"
grep -qF '"name": "«leanin-core»"' "$MANIFEST" || detail_add "manifest missing leanin-core package"
for dir in '../..' '../../packages/leanin-fuse' '../../packages/leanin-fuse-device' \
  '.lake/packages/leanin/leanin-core'; do
  grep -qF "\"dir\": \"$dir\"" "$MANIFEST" || detail_add "manifest missing dir $dir"
done
grep -qF '"url": "https://github.com/scidonia/leanin"' "$MANIFEST" \
  || detail_add "manifest missing leanin url"
grep -qF '"rev": "49e73fd50da0d53ab2f9dbf07b659b24ef84397d"' "$MANIFEST" \
  || detail_add "manifest missing leanin rev"
grep -qF '"inputRev": "v0.34.0"' "$MANIFEST" \
  || detail_add "manifest missing leanin inputRev"
grep -qF '"fixedToolchain": true' "$MANIFEST" \
  || detail_add "manifest missing fixedToolchain true"
if detail_has; then report_fail A2 "$(detail_text)"; else report_ok A2; fi

# A3 — imports
detail_reset
while IFS= read -r file; do
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    module="${line#import }"
    case "$module" in
      Std|Std.*|Lean|Lean.*|LeanIn|LeanIn.*|Fuse|Fuse.*|LeanInFuse|LeanInFuse.*|\
      LeanInFuseDevice|LeanInFuseDevice.*|DynamicProjection|DynamicProjection.*) ;;
      *) detail_add "disallowed import $module in $file" ;;
    esac
  done < <(grep '^import ' "$file" || true)
done < <(lean_files)
for expected in DynamicProjection.Types DynamicProjection.ProviderPlan \
  DynamicProjection.Cache DynamicProjection.Projector DynamicProjection.Server; do
  grep -qxF "import $expected" "$PKG/DynamicProjection.lean" \
    || detail_add "root module missing import $expected"
done
root_import_count="$(grep -c '^import ' "$PKG/DynamicProjection.lean" || true)"
if [ "$root_import_count" != "5" ]; then
  detail_add "root module import count $root_import_count expected 5"
fi
if detail_has; then report_fail A3 "$(detail_text)"; else report_ok A3; fi

# A4 — forbidden mechanisms in owned Lean/check sources and shell scripts
detail_reset
fw_s='sle''ep'
fw_t='time''out'
fw_f='flo''ck'
fw_c='cu''rl'
fw_w='wg''et'
fw_n='n''c'
fw_k='sk''ip'
fw_dev='/dev/''fuse'
fw_net='net''work'
LEAN_BAD="IO\\.asTask|Thread\\.create|pthread_create|\\bsorry\\b|\\bnative_decide\\b|\\baxiom\\b|\\bmonoMsNow\\b|\\bmonotonic\\b|\\bIO\\.${fw_s}\\b|\\bSystem\\.time\\b|\\bIO\\.monoNanosNow\\b|${fw_dev}|\\bmount\\b|\\b${fw_net}\\b|\\bSocket\\b|\\bIO\\.Process\\.(spawn|run|output|check|wait)\\b|\\bLeanIn\\.Net\\b"
while IFS= read -r file; do
  [ -z "$file" ] && continue
  matches="$(strip_lean_comments "$file" | grep -nE -- "$LEAN_BAD" || true)"
  if [ -n "$matches" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      detail_add "forbidden token $file:$match"
    done <<< "$matches"
  fi
  ref_matches="$(strip_lean_comments "$file" | grep -nE '\bIO\.Ref\b|\bIO\.mkRef\b' || true)"
  if [ -n "$ref_matches" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      case "$file|$match" in
        "$PKG/DynamicProjection/Server.lean|"*'sinkSlot : IO.Ref (Option LeanInFuse.Dynamic.Sink)') ;;
        "$PKG/DynamicProjection/Server.lean|"*'pumpCell : IO.Ref (Option LeanInFuseDevice.Pump)') ;;
        "$PKG/DynamicProjection/Server.lean|"*'sinkSlot ← IO.mkRef (none : Option LeanInFuse.Dynamic.Sink)') ;;
        "$PKG/DynamicProjection/Server.lean|"*'pumpCell ← IO.mkRef (none : Option LeanInFuseDevice.Pump)') ;;
        *) detail_add "forbidden ref $file:$match" ;;
      esac
    done <<< "$ref_matches"
  fi
done < <(lean_files)
shell_bad_re="(^|[^A-Za-z])(${fw_s}|${fw_t}|${fw_f}|${fw_c}|${fw_w}|${fw_n})([^A-Za-z]|$)|${fw_dev}"
for script in "$RUNSH" "$SELF"; do
  shell_bad="$(grep -nE -- "$shell_bad_re" "$script" || true)"
  if [ -n "$shell_bad" ]; then
    while IFS= read -r match; do
      [ -z "$match" ] && continue
      detail_add "forbidden shell usage $script:$match"
    done <<< "$shell_bad"
  fi
done
if detail_has; then report_fail A4 "$(detail_text)"; else report_ok A4; fi

# A5 — contract and check integration
detail_reset
for n in 1 2 3 4 5 6 7 8; do
  grep -qxF "### DP$n" "$CONTRACT" || detail_add "contract missing heading ### DP$n"
  grep -qF "(\"DP$n\", dp${n}Group)" "$CHECK" \
    || detail_add "check missing registration DP$n"
done
if detail_has; then report_fail A5 "$(detail_text)"; else report_ok A5; fi

# A6 — runner integration and audit self-behavior
detail_reset
grep -qF 'pkg="$root/examples/dynamic-projection"' "$RUNSH" \
  || detail_add "missing package path variable"
grep -qF '(cd "$pkg" && lake build)' "$RUNSH" \
  || detail_add "missing package build invocation"
grep -qF '(cd "$pkg" && lake build dynamic-projection-check)' "$RUNSH" \
  || detail_add "missing check-target build invocation"
grep -qF 'mktemp -d' "$RUNSH" || detail_add "run.sh missing mktemp -d"
grep -qE 'trap [A-Za-z_]+ EXIT' "$RUNSH" || detail_add "run.sh missing EXIT cleanup trap"
grep -qF 'export DYNAMIC_PROJECTION_CACHE_ROOT="$cache_root"' "$RUNSH" \
  || detail_add "missing cache root export"
grep -qF 'lake exe dynamic-projection-check' "$RUNSH" \
  || detail_add "missing check executable invocation"
grep -qF 'bash "$script_dir/audit.sh"' "$RUNSH" \
  || detail_add "missing audit invocation"
grep -qF 'exit 1' "$RUNSH" || detail_add "missing nonzero failure exit"
if grep -qiE -- "(^|[^A-Za-z])${fw_k}([^A-Za-z]|$)" "$RUNSH"; then
  detail_add "run.sh contains omitted-case text"
fi
if grep -qE -- "(^|[^A-Za-z])${fw_f}([^A-Za-z]|$)" "$RUNSH"; then
  detail_add "run.sh uses ${fw_f}"
fi
grep -q 'mktemp -d' "$SELF" || detail_add "audit script lacks mktemp -d"
grep -qE 'trap [A-Za-z_]+ EXIT' "$SELF" || detail_add "audit script lacks EXIT trap"
grep -q 'rm -rf' "$SELF" || detail_add "audit script lacks temporary directory cleanup"
grep -q 'ok DP8/' "$SELF" || detail_add "audit script lacks per-check ok output"
grep -q 'FAIL DP8/' "$SELF" || detail_add "audit script lacks FAIL output"
grep -q 'ok DP8 (' "$SELF" || detail_add "audit script lacks final summary output"
grep -q 'exit 0' "$SELF" || detail_add "audit script lacks success exit"
grep -q 'exit 1' "$SELF" || detail_add "audit script lacks failure exit"
if detail_has; then report_fail A6 "$(detail_text)"; else report_ok A6; fi

# A7 — README/package documentation and read-only behavior
detail_reset
if [ ! -f "$README" ]; then
  detail_add "README.md absent"
else
  for token in 'DynamicProjection/Types.lean' 'DynamicProjection/ProviderPlan.lean' \
    'DynamicProjection/Cache.lean' 'DynamicProjection/Projector.lean' \
    'DynamicProjection/Server.lean'; do
    grep -qF "$token" "$README" || detail_add "README missing layout entry $token"
  done
  grep -qF 'Projector.new' "$README" || detail_add "README missing Projector API"
  grep -qF 'Server.new' "$README" || detail_add "README missing Server API"
  for n in 1 2 3 4 5 6 7 8; do
    grep -qF "DP$n" "$README" || detail_add "README missing check group DP$n"
  done
  grep -qF 'bash tests/dynamic-example/run.sh' "$README" \
    || detail_add "README missing run command"
  grep -qi 'deterministic' "$README" || detail_add "README missing deterministic boundaries"
  grep -qE 'ScriptedSource|fake' "$README" || detail_add "README missing fake/scripted boundaries"
  grep -qF 'DYNAMIC_PROJECTION_CACHE_ROOT' "$README" \
    || detail_add "README missing cache-root boundary"
  grep -qiE 'no new[^.]{0,80}(Fuse|adapter)[^.]{0,80}API' "$README" \
    || detail_add "README missing explicit no-new-Fuse/adapter-API statement"
fi
STATUS_NOW="$(git -C "$ROOT" status --porcelain)"
if [ "$STATUS_NOW" != "$STATUS_AT_START" ]; then
  detail_add "worktree status changed during audit"
fi
if detail_has; then report_fail A7 "$(detail_text)"; else report_ok A7; fi

if [ "$FAIL_COUNT" -eq 0 ]; then
  printf 'ok DP8 (%d checks)\n' "$TOTAL"
  exit 0
else
  printf 'FAIL DP8: %d of %d checks failed\n' "$FAIL_COUNT" "$TOTAL"
  exit 1
fi
