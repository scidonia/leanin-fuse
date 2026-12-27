#!/usr/bin/env bash
# Read-only scope and absence audit for the mounted cached-projection verification suite.
#
# Usage:
#   bash tests/mounted/scope_audit.sh
#       static checks only (base confinement, shared surfaces, flake pin, absence detectors,
#       affirmative detector controls, read-only git-status check)
#   bash tests/mounted/scope_audit.sh --runtime <host-evidence-log> <guest-log> <server-report>
#       static checks plus runtime evidence checks against the actual files from the current run
#
# This script performs no repository writes; temporary files live outside the worktree and are
# removed on every exit path. It uses bash, git, grep, sed, awk, and coreutils only.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"
base="6f29202a51a36c50854e838c79f494f60e66fe84"
base_spec="${base}^{commit}"

mode="static"
runtime_host_log=""
runtime_guest_log=""
runtime_report=""
if [ "$#" -eq 0 ]; then
  mode="static"
elif [ "$#" -eq 4 ] && [ "$1" = "--runtime" ]; then
  mode="runtime"
  runtime_host_log="$2"
  runtime_guest_log="$3"
  runtime_report="$4"
else
  echo "usage: tests/mounted/scope_audit.sh [--runtime <host-log> <guest-log> <report>]" >&2
  exit 2
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-scope-audit.XXXXXX")" || {
  echo "FAIL SCOPE/audit-setup: mktemp failed"
  exit 1
}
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

export GIT_OPTIONAL_LOCKS=0
pass=0
fail=0
ok() {
  echo "ok SCOPE/$1"
  pass=$((pass + 1))
}
bad() {
  echo "FAIL SCOPE/$1: $2"
  fail=$((fail + 1))
}
first_hits() {
  printf '%s\n' "$1" | head -n 3 | tr '\n' ';'
}
scan_hits() {
  local pattern="$1"
  shift
  if [ "$#" -eq 0 ]; then
    return 0
  fi
  grep -HnE -- "$pattern" "$@" 2>/dev/null || true
}
kv_value() {
  local line="$1"
  local key="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}
is_owned_path() {
  case "$1" in
    Fuse.lean|Fuse/*) return 0 ;;
    README.md|AGENTS.md|ROADMAP.md) return 0 ;;
    packages/leanin-fuse/*) return 0 ;;
    packages/leanin-fuse-device/LeanInFuseDevice.lean) return 0 ;;
    packages/leanin-fuse-device/LeanInFuseDevice/*) return 0 ;;
    packages/leanin-fuse-device/README.md) return 0 ;;
    packages/leanin-fuse-device/c/*) return 0 ;;
    packages/leanin-fuse-device/tests/*) return 0 ;;
    packages/leanin-fuse-device/lakefile.lean|\
    packages/leanin-fuse-device/lake-manifest.json) return 0 ;;
    examples/cached-projection/*) return 0 ;;
    examples/writable-projection/*) return 0 ;;
    examples/dynamic-projection/DynamicProjection/Projector.lean|\
    examples/dynamic-projection/DynamicProjection/Server.lean|\
    examples/dynamic-projection/README.md|\
    examples/dynamic-projection/lakefile.lean|\
    examples/dynamic-projection/lake-manifest.json) return 0 ;;
    tests/FuseCheck.lean|tests/FuseSessionCheck.lean|tests/FuseProjectionCheck.lean|\
    tests/FuseMemCheck.lean|tests/FuseDynamicCheck.lean|tests/FuseNotificationCheck.lean) return 0 ;;
    tests/abi/*|tests/session.contract.md|tests/wire.contract.md|\
    tests/mem.contract.md|tests/write-model.contract.md) return 0 ;;
    tests/example/*) return 0 ;;
    tests/device/*) return 0 ;;
    tests/passthrough/*) return 0 ;;
    tests/mounted/*) return 0 ;;
    tests/writable-example/*) return 0 ;;
    tests/writable-mounted/*) return 0 ;;
    tests/dynamic-example/*) return 0 ;;
    tests/dynamic/*) return 0 ;;
    tests/dynamic.contract.md|tests/projection.contract.md|tests/extended-mounted/*) return 0 ;;
    tests/integration/*|tests/integration.contract.md) return 0 ;;
    *) return 1 ;;
  esac
}

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"

# --- 1. base revision and changed-path confinement ------------------------------------
base_ok=0
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if git -C "$root" cat-file -e "$base_spec" 2>/dev/null; then
    ok "base-reachable"
    base_ok=1
  else
    bad "base-reachable" "commit $base is not reachable in $root"
  fi
else
  bad "base-reachable" "$root is not a git worktree"
fi

if [ "$base_ok" -eq 1 ]; then
  changed_file="$tmp/changed-paths.txt"
  {
    git -C "$root" diff --name-only "$base" -- 2>/dev/null
    git -C "$root" diff --cached --name-only "$base" -- 2>/dev/null
    git -C "$root" ls-files --others --exclude-standard 2>/dev/null
  } | sed '/^$/d' | sort -u > "$changed_file"
  outside=""
  while IFS= read -r path; do
    [ -z "$path" ] && continue
    if ! is_owned_path "$path"; then
      outside="${outside}${outside:+ }${path}"
    fi
  done < "$changed_file"
  if [ -z "$outside" ]; then
    ok "scope-path-confinement"
  else
    bad "scope-path-confinement" "changed/untracked paths outside the permitted change prefixes: $outside"
  fi
else
  bad "scope-path-confinement" "base revision unavailable"
fi

# --- 2. unchanged root/shared surfaces -------------------------------------------------
shared_paths=(
  Fuse Fuse.lean packages examples tests README.md AGENTS.md ROADMAP.md
  flake.nix flake.lock lakefile.lean lake-manifest.json lean-toolchain
)
owned_excludes=(
  ':(exclude)Fuse'
  ':(exclude)README.md'
  ':(exclude)AGENTS.md'
  ':(exclude)ROADMAP.md'
  ':(exclude)packages/leanin-fuse'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice.lean'
  ':(exclude)packages/leanin-fuse-device/README.md'
  ':(exclude)packages/leanin-fuse-device/c'
  ':(exclude)packages/leanin-fuse-device/tests'
  ':(exclude)packages/leanin-fuse-device/lakefile.lean'
  ':(exclude)packages/leanin-fuse-device/lake-manifest.json'
  ':(exclude)examples/cached-projection'
  ':(exclude)examples/writable-projection'
  ':(exclude)examples/dynamic-projection/DynamicProjection/Projector.lean'
  ':(exclude)examples/dynamic-projection/DynamicProjection/Server.lean'
  ':(exclude)examples/dynamic-projection/README.md'
  ':(exclude)examples/dynamic-projection/lakefile.lean'
  ':(exclude)examples/dynamic-projection/lake-manifest.json'
  ':(exclude)tests/FuseCheck.lean'
  ':(exclude)tests/FuseSessionCheck.lean'
  ':(exclude)tests/FuseProjectionCheck.lean'
  ':(exclude)tests/FuseMemCheck.lean'
  ':(exclude)tests/FuseDynamicCheck.lean'
  ':(exclude)tests/FuseNotificationCheck.lean'
  ':(exclude)tests/abi'
  ':(exclude)tests/session.contract.md'
  ':(exclude)tests/wire.contract.md'
  ':(exclude)tests/mem.contract.md'
  ':(exclude)tests/write-model.contract.md'
  ':(exclude)tests/example'
  ':(exclude)tests/device'
  ':(exclude)tests/passthrough'
  ':(exclude)tests/mounted'
  ':(exclude)tests/writable-example'
  ':(exclude)tests/writable-mounted'
  ':(exclude)tests/dynamic-example'
  ':(exclude)tests/dynamic'
  ':(exclude)tests/dynamic.contract.md'
  ':(exclude)tests/projection.contract.md'
  ':(exclude)tests/extended-mounted'
  ':(exclude)tests/integration.contract.md'
  ':(exclude)tests/integration'
)
if [ "$base_ok" -eq 1 ]; then
  if git -C "$root" diff --exit-code "$base" -- "${shared_paths[@]}" "${owned_excludes[@]}" >/dev/null 2>&1; then
    ok "shared-surface-unstaged-unchanged"
  else
    changed_shared="$(git -C "$root" diff --name-only "$base" -- "${shared_paths[@]}" "${owned_excludes[@]}" 2>/dev/null | head -n 10 | tr '\n' ' ')"
    bad "shared-surface-unstaged-unchanged" "changed shared path(s): $changed_shared"
  fi
  if git -C "$root" diff --cached --exit-code "$base" -- "${shared_paths[@]}" "${owned_excludes[@]}" >/dev/null 2>&1; then
    ok "shared-surface-staged-unchanged"
  else
    changed_shared="$(git -C "$root" diff --cached --name-only "$base" -- "${shared_paths[@]}" "${owned_excludes[@]}" 2>/dev/null | head -n 10 | tr '\n' ' ')"
    bad "shared-surface-staged-unchanged" "staged shared path(s): $changed_shared"
  fi
else
  bad "shared-surface-unstaged-unchanged" "base revision unavailable"
  bad "shared-surface-staged-unchanged" "base revision unavailable"
fi
untracked_outside=""
while IFS= read -r path; do
  [ -z "$path" ] && continue
  if ! is_owned_path "$path"; then
    untracked_outside="${untracked_outside}${untracked_outside:+$'\n'}${path}"
  fi
done < <(git -C "$root" ls-files --others --exclude-standard 2>/dev/null || true)
if [ -z "$untracked_outside" ]; then
  ok "shared-no-untracked-outside"
else
  bad "shared-no-untracked-outside" "$(first_hits "$untracked_outside")"
fi

# --- 3. NixOS flake pin equality -------------------------------------------------------
extract_lock_locked_rev() {
  awk '
    !in_nix && /"nixpkgs"[[:space:]]*:[[:space:]]*\{/ { in_nix=1; next }
    in_nix && !in_locked && /"locked"[[:space:]]*:[[:space:]]*\{/ { in_locked=1; next }
    in_locked && /"rev"[[:space:]]*:/ {
      if (match($0, /"rev"[[:space:]]*:[[:space:]]*"[0-9a-f]+"/)) {
        s=substr($0, RSTART, RLENGTH)
        sub(/.*"rev"[[:space:]]*:[[:space:]]*"/, "", s)
        sub(/".*/, "", s)
        print s
        exit
      }
    }
  ' "$1"
}
extract_lock_original_ref() {
  awk '
    !in_nix && /"nixpkgs"[[:space:]]*:[[:space:]]*\{/ { in_nix=1; next }
    in_nix && !in_orig && /"original"[[:space:]]*:[[:space:]]*\{/ { in_orig=1; next }
    in_orig && /"ref"[[:space:]]*:/ {
      if (match($0, /"ref"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
        s=substr($0, RSTART, RLENGTH)
        sub(/.*"ref"[[:space:]]*:[[:space:]]*"/, "", s)
        sub(/".*/, "", s)
        print s
        exit
      }
    }
  ' "$1"
}

root_lock="$root/flake.lock"
vm_lock="$root/tests/mounted/vm/flake.lock"
vm_flake="$root/tests/mounted/vm/flake.nix"
root_flake="$root/flake.nix"
root_lock_rev="$(extract_lock_locked_rev "$root_lock")"
vm_lock_rev="$(extract_lock_locked_rev "$vm_lock")"
if [ -n "$root_lock_rev" ] && [ "$root_lock_rev" = "$vm_lock_rev" ]; then
  ok "nixpkgs-lock-rev-equal"
else
  bad "nixpkgs-lock-rev-equal" "root='$root_lock_rev' vm='$vm_lock_rev'"
fi
vm_flake_ref="$(sed -nE 's/.*nixpkgs\.url[[:space:]]*=[[:space:]]*"github:NixOS\/nixpkgs\/([^"]*)".*/\1/p' "$vm_flake" 2>/dev/null | head -n1)"
if [ -n "$vm_flake_ref" ] && [ "$vm_flake_ref" = "$vm_lock_rev" ]; then
  ok "vm-flake-ref-equal-lock"
else
  bad "vm-flake-ref-equal-lock" "vm flake.nix ref='$vm_flake_ref' lock='$vm_lock_rev'"
fi
root_flake_ref="$(sed -nE 's/.*nixpkgs\.url[[:space:]]*=[[:space:]]*"github:NixOS\/nixpkgs\/([^"]*)".*/\1/p' "$root_flake" 2>/dev/null | head -n1)"
root_lock_original_ref="$(extract_lock_original_ref "$root_lock")"
if [ -n "$root_flake_ref" ] && [ "$root_flake_ref" = "$root_lock_original_ref" ]; then
  ok "root-flake-ref-equal-original"
else
  bad "root-flake-ref-equal-original" "root flake.nix ref='$root_flake_ref' original='$root_lock_original_ref'"
fi

# --- 4. forbidden mechanism / absence detectors with affirmative controls --------------
server_files=()
for f in \
  "$root/tests/mounted/MountedProjection.lean" \
  "$root"/tests/mounted/MountedProjection/*.lean \
  "$root"/tests/mounted/c/*.c \
  "$root/tests/mounted/ServerMain.lean" \
  "$root/tests/mounted/run.sh" \
  "$root/tests/mounted/host_blocker.sh" \
  "$root/tests/mounted/vm/guest_test.sh"; do
  [ -f "$f" ] && server_files+=("$f")
done
server_lean=()
for f in \
  "$root/tests/mounted/MountedProjection.lean" \
  "$root"/tests/mounted/MountedProjection/*.lean \
  "$root/tests/mounted/ServerMain.lean"; do
  [ -f "$f" ] && server_lean+=("$f")
done

thread_re='Thread\.create|pthread_create|threading\.Thread|IO\.asTask|std::thread|std::jthread|foreign[ _-]?thread|LD_PRELOAD'
printf 'def bad():\n  Thread.create (fun _ => pure ())\n' > "$tmp/thread-control.lean"
if [ -n "$(scan_hits "$thread_re" "$tmp/thread-control.lean")" ]; then
  ok "thread-detector-positive-control"
else
  bad "thread-detector-positive-control" "detector missed Thread.create in control file"
fi
thread_hits="$(scan_hits "$thread_re" "${server_files[@]}")"
if [ -z "$thread_hits" ]; then
  ok "no-server-thread-mechanisms"
else
  bad "no-server-thread-mechanisms" "$(first_hits "$thread_hits")"
fi

client_driver="$root/tests/mounted/client_driver.py"
printf 'threading.Thread(target=worker)\n' > "$tmp/client-thread-control.py"
if [ -n "$(scan_hits 'threading\.(Thread|Barrier)' "$tmp/client-thread-control.py")" ] \
   && [ -n "$(scan_hits 'threading\.(Thread|Barrier)' "$client_driver")" ]; then
  ok "client-thread-allowlisted"
else
  bad "client-thread-allowlisted" "client_driver.py lacks documented client-only threading orchestration"
fi

pkg_code=()
while IFS= read -r -d '' f; do
  pkg_code+=("$f")
done < <(find "$root/packages" "$root/examples" -path '*/.lake' -prune -o -type f \
  \( -name '*.lean' -o -name '*.c' -o -name '*.h' \) -print0 2>/dev/null)
thread_code_re='Thread\.create|pthread_create|threading\.Thread|IO\.asTask|std::thread|std::jthread|LD_PRELOAD'
pkg_thread_hits="$(scan_hits "$thread_code_re" "${pkg_code[@]}")"
if [ -z "$pkg_thread_hits" ]; then
  ok "no-package-thread-mechanisms"
else
  bad "no-package-thread-mechanisms" "$(first_hits "$pkg_thread_hits")"
fi

handler="$root/tests/mounted/MountedProjection/Handler.lean"
platform="$root/tests/mounted/MountedProjection/Platform.lean"
if [ -f "$handler" ] \
   && [ -n "$(scan_hits 'fopenPassthrough|FOPEN_PASSTHROUGH' "$handler")" ] \
   && [ -n "$(scan_hits 'Backing\.Adapter\.register' "$handler")" ]; then
  ok "handler-passthrough-anchors"
else
  bad "handler-passthrough-anchors" "Handler lacks passthrough flag or backing adapter registration anchor"
fi

open_readonly_platform="$(scan_hits 'openReadOnly' "$platform")"
if [ -n "$open_readonly_platform" ]; then
  ok "openreadonly-platform-anchor"
else
  bad "openreadonly-platform-anchor" "Platform.lean does not reference Shim.openReadOnly"
fi
open_readonly_hits=""
for f in "${server_lean[@]}"; do
  [ "$f" = "$platform" ] && continue
  hits="$(scan_hits 'openReadOnly' "$f")"
  [ -n "$hits" ] && open_readonly_hits="${open_readonly_hits}${open_readonly_hits:+; }${hits}"
done
if [ -z "$open_readonly_hits" ]; then
  ok "openreadonly-no-outside-platform"
else
  bad "openreadonly-no-outside-platform" "$(first_hits "$open_readonly_hits")"
fi

fallback_re='memHandler|Passthrough\.handlerWithStats'
printf 'let h := memHandler state\n' > "$tmp/fallback-control.lean"
if [ -n "$(scan_hits "$fallback_re" "$tmp/fallback-control.lean")" ]; then
  ok "fallback-detector-positive-control"
else
  bad "fallback-detector-positive-control" "fallback detector missed control token"
fi
fallback_hits="$(scan_hits "$fallback_re" "${server_lean[@]}")"
if [ -z "$fallback_hits" ]; then
  ok "no-memhandler-or-fallback-handler"
else
  bad "no-memhandler-or-fallback-handler" "$(first_hits "$fallback_hits")"
fi

read_branch="$(awk '
  /^[[:space:]]*\| \.read / { flag=1 }
  /^[[:space:]]*\| \.release / { if (flag) exit }
  flag { print }
' "$handler" 2>/dev/null)"
if [ -n "$read_branch" ] \
   && printf '%s\n' "$read_branch" | grep -q 'CachedProjection\.Service\.handleRequestAsync' \
   && ! printf '%s\n' "$read_branch" | grep -Eq 'openReadOnly|readBinFile|IO\.FS\.readFile|cachePath|Bridge'; then
  ok "handler-read-branch-async-service"
else
  bad "handler-read-branch-async-service" "Handler .read branch does not await Service.handleRequestAsync directly without cache reads"
fi

composition_files=("${server_lean[@]}")
for f in \
  "$root/examples/cached-projection/CachedProjection.lean" \
  "$root"/examples/cached-projection/CachedProjection/*.lean; do
  [ -f "$f" ] && composition_files+=("$f")
done
absent_tokens=(
  'CachedProjection.Bridge'
  'Control.Executor'
  'Runtime.Handle.submit'
  'startCarriers'
)
absent_patterns=(
  'CachedProjection\.Bridge'
  'Control\.Executor'
  'Runtime\.Handle\.submit'
  'startCarriers'
)
absent_labels=(
  cached-projection-bridge
  control-executor
  runtime-handle-submit
  start-carriers
)
for i in "${!absent_tokens[@]}"; do
  token="${absent_tokens[$i]}"
  pattern="${absent_patterns[$i]}"
  label="${absent_labels[$i]}"
  printf '%s\n' "$token" > "$tmp/absent-composition-control.lean"
  if [ -n "$(scan_hits "$pattern" "$tmp/absent-composition-control.lean")" ]; then
    ok "${label}-detector-positive-control"
  else
    bad "${label}-detector-positive-control" "detector missed ${token} in control file"
  fi
  composition_hits="$(scan_hits "$pattern" "${composition_files[@]}")"
  if [ -z "$composition_hits" ]; then
    ok "no-${label}-in-mounted-server-or-example"
  else
    bad "no-${label}-in-mounted-server-or-example" "$(first_hits "$composition_hits")"
  fi
done

example_files=()
for f in \
  "$root/examples/cached-projection/CachedProjection.lean" \
  "$root"/examples/cached-projection/CachedProjection/*.lean; do
  [ -f "$f" ] && example_files+=("$f")
done
sched_executor_token='Sched.Executor'
printf '%s\n' "$sched_executor_token" > "$tmp/absent-sched-control.lean"
if [ -n "$(scan_hits 'Sched\.Executor' "$tmp/absent-sched-control.lean")" ]; then
  ok "sched-executor-detector-positive-control"
else
  bad "sched-executor-detector-positive-control" "detector missed Sched.Executor in control file"
fi
sched_executor_hits="$(scan_hits 'Sched\.Executor' "${example_files[@]}")"
if [ -z "$sched_executor_hits" ]; then
  ok "no-sched-executor-in-mounted-example"
else
  bad "no-sched-executor-in-mounted-example" "$(first_hits "$sched_executor_hits")"
fi

pkg_fallback_hits="$(scan_hits 'MountedProjection|leanin-fuse-mounted-projection' "${pkg_code[@]}")"
if [ -z "$pkg_fallback_hits" ]; then
  ok "packages-examples-no-p7-fallback"
else
  bad "packages-examples-no-p7-fallback" "$(first_hits "$pkg_fallback_hits")"
fi

if grep -q 'emitBlockedBackingOpen' "$handler" \
   && grep -q 'phase=backing-open' "$handler" \
   && grep -Fq 'isRegistrationError err && rawErrno == 1' "$handler" \
   && grep -Fq 'pure (.error (errnoToFuse rawErrno))' "$handler"; then
  ok "eperm-not-masked-blocked-emit"
else
  bad "eperm-not-masked-blocked-emit" "Handler lacks exact EPERM BLOCKED emit or error return anchor"
fi

# Runner/contract scripts: no external lock helper, no skip command/output, no critical masking.
runner_scripts=(
  "$root/tests/mounted/run.sh"
  "$root/tests/mounted/vm/guest_test.sh"
  "$root/tests/mounted/host_blocker.sh"
)
for f in "$root"/tests/mounted/contracts/*.sh; do
  [ -f "$f" ] && runner_scripts+=("$f")
done
lock_word="flo""ck"
lock_re="\\b${lock_word}\\b"
printf '%s\n' "$lock_word /tmp/lock" > "$tmp/lock-control.txt"
if [ -n "$(scan_hits "$lock_re" "$tmp/lock-control.txt")" ]; then
  ok "external-lock-detector-positive-control"
else
  bad "external-lock-detector-positive-control" "lock detector missed control token"
fi
lock_hits="$(scan_hits "$lock_re" "${runner_scripts[@]}")"
if [ -z "$lock_hits" ]; then
  ok "no-external-lock-token-in-runner-scripts"
else
  bad "no-external-lock-token-in-runner-scripts" "$(first_hits "$lock_hits")"
fi

skip_re='^[[:space:]]*(echo|printf)[^#]*(skip|SKIP|skipped)|^[[:space:]]*skip([[:space:]]|$)'
printf 'echo skip\n' > "$tmp/skip-control.txt"
if [ -n "$(scan_hits "$skip_re" "$tmp/skip-control.txt")" ]; then
  ok "skip-detector-positive-control"
else
  bad "skip-detector-positive-control" "skip detector missed control line"
fi
skip_hits="$(scan_hits "$skip_re" "${runner_scripts[@]}")"
if [ -z "$skip_hits" ]; then
  ok "runner-scripts-no-skip-commands"
else
  bad "runner-scripts-no-skip-commands" "$(first_hits "$skip_hits")"
fi

mask_re='(lake build|nix build|host_blocker\.sh|client_driver\.py|vm_runner|scope_audit\.sh).*\|\| true'
printf 'lake build || true\n' > "$tmp/mask-control.txt"
if [ -n "$(scan_hits "$mask_re" "$tmp/mask-control.txt")" ]; then
  ok "critical-mask-detector-positive-control"
else
  bad "critical-mask-detector-positive-control" "mask detector missed control line"
fi
mask_hits="$(scan_hits "$mask_re" "$root/tests/mounted/run.sh")"
if [ -z "$mask_hits" ]; then
  ok "run-sh-no-critical-mask"
else
  bad "run-sh-no-critical-mask" "$(first_hits "$mask_hits")"
fi
if grep -q 'failed=1' "$root/tests/mounted/run.sh" \
   && grep -q 'exit 1' "$root/tests/mounted/run.sh" \
   && grep -q 'FAIL ' "$root/tests/mounted/run.sh"; then
  ok "run-sh-nonzero-failure-exits"
else
  bad "run-sh-nonzero-failure-exits" "run.sh lacks explicit nonzero failure exit handling"
fi

eprintln_re='eprintln'
printf 'eprintln "bad"\n' > "$tmp/eprintln-control.txt"
if [ -n "$(scan_hits "$eprintln_re" "$tmp/eprintln-control.txt")" ]; then
  ok "eprintln-detector-positive-control"
else
  bad "eprintln-detector-positive-control" "eprintln detector missed control token"
fi
eprintln_hits="$(scan_hits "$eprintln_re" "${runner_scripts[@]}")"
if [ -z "$eprintln_hits" ]; then
  ok "runner-scripts-no-eprintln"
else
  bad "runner-scripts-no-eprintln" "$(first_hits "$eprintln_hits")"
fi

server_impl=("${server_lean[@]}")
for f in "$root"/tests/mounted/c/*.c; do
  [ -f "$f" ] && server_impl+=("$f")
done
sleep_re='IO\.sleep|System\.sleep|usleep|nanosleep|/dev/fuse'
printf 'IO.sleep 100\nopen("/dev/fuse", 0)\n' > "$tmp/sleep-control.txt"
if [ -n "$(scan_hits "$sleep_re" "$tmp/sleep-control.txt")" ]; then
  ok "sleep-devfuse-detector-positive-control"
else
  bad "sleep-devfuse-detector-positive-control" "sleep/dev-fuse detector missed control token"
fi
sleep_hits="$(scan_hits "$sleep_re" "${server_impl[@]}")"
if [ -z "$sleep_hits" ]; then
  ok "no-server-sleep-or-dev-fuse"
else
  bad "no-server-sleep-or-dev-fuse" "$(first_hits "$sleep_hits")"
fi
if grep -q '/dev/fuse' "$root/tests/mounted/vm/guest_test.sh"; then
  ok "guest-runner-dev-fuse-allowlisted"
else
  bad "guest-runner-dev-fuse-allowlisted" "guest_test.sh lacks documented /dev/fuse presence check"
fi

# Server composition anchors: one explicit entry executor/caller-owned carrier loop, mounted
# async entry, hooks, passthrough config, and no direct mount/unmount or removed entry points.
# Removed entry-point names and the direct-shim names are assembled at runtime.
server_lean_file="$root/tests/mounted/MountedProjection/Server.lean"
old_run_mounted="Device.run""Mounted"
old_run_sources="Device.run""Sources"
old_run_descriptors="Device.run""Descriptors"
old_pump_run="Pump.""run"
old_adapter_run="Adapter.""run"
old_shim_mount="Shim.""mount"
old_shim_mount_writable="Shim.""mount""Writable"
old_shim_unmount="Shim.""unmount"
old_stop_close="stop.""close"
old_run_mounted_re='Device\.runMounted([^A-Za-z_]|$)'
old_run_sources_re='Device\.runSources([^A-Za-z_]|$)'
old_run_descriptors_re='Device\.runDescriptors([^A-Za-z_]|$)'
old_pump_run_re='Pump\.run([^A-Za-z_]|$)'
old_adapter_run_re='Adapter\.run([^A-Za-z_]|$)'
old_shim_mount_re='Shim\.mount([^A-Za-z_]|$)'
old_shim_mount_writable_re='Shim\.mountWritable'
old_shim_unmount_re='Shim\.unmount'
old_stop_close_re='stop\.close'
{
  printf '%s\n' "$old_run_mounted mnt"
  printf '%s\n' "$old_run_sources config"
  printf '%s\n' "$old_run_descriptors 3 4"
  printf '%s\n' "$old_pump_run pump"
  printf '%s\n' "$old_adapter_run adapter"
  printf '%s\n' "$old_shim_mount mnt fsname"
  printf '%s\n' "$old_shim_mount_writable mnt fsname"
  printf '%s\n' "$old_shim_unmount mnt"
  printf '%s\n' "$old_stop_close"
} > "$tmp/removed-entry-affirm.txt"
printf '%s\n' 'Device.runMountedAsync options stop config handler hooks' \
  'Shim.mountTool Shim.mountToolVersion Shim.uninstallStopSignalHandlers' \
  'Pump.runBlocking pool hooks action' 'Pump.runAsync' \
  > "$tmp/removed-entry-clean.txt"
removed_entry_detector_ok=1
for pair in \
  "$old_run_mounted_re" \
  "$old_run_sources_re" \
  "$old_run_descriptors_re" \
  "$old_pump_run_re" \
  "$old_adapter_run_re" \
  "$old_shim_mount_re" \
  "$old_shim_mount_writable_re" \
  "$old_shim_unmount_re" \
  "$old_stop_close_re"; do
  if ! grep -Eq -- "$pair" "$tmp/removed-entry-affirm.txt"; then
    removed_entry_detector_ok=0
  fi
  if grep -Eq -- "$pair" "$tmp/removed-entry-clean.txt"; then
    removed_entry_detector_ok=0
  fi
done
server_anchor_ok=1
server_anchor_detail=""
require_server_anchor() {
  if ! grep -Eq -- "$1" "$server_lean_file"; then
    server_anchor_ok=0
    server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }missing $1"
  fi
}
entry_executor_count="$(grep -Ec 'LeanIn\.Sched\.Executor\.new' "$server_lean_file" 2>/dev/null || true)"
if [ "${entry_executor_count:-0}" != "1" ]; then
  server_anchor_ok=0
  server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }entry executor count=${entry_executor_count:-0}"
fi
for anchor in \
  'withCarrierLoop' \
  'runOn' \
  'Io\.stop' \
  'Device\.runMountedAsync' \
  'MountOptions' \
  'stop\.installSignalHandlers' \
  'Pump\.Hooks' \
  'onStart' \
  'onBeforeClose' \
  'onFuseSource' \
  'Backing\.passthroughSessionConfig' \
  'Backing\.passthroughEnabled' \
  'Pump\.(Config|Handler|Hooks)'; do
  require_server_anchor "$anchor"
done
if ! grep -Eq '\bSource\b' "$platform"; then
  server_anchor_ok=0
  server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }missing Source in Platform"
fi
for pattern in \
  "$old_run_mounted_re" \
  "$old_run_sources_re" \
  "$old_run_descriptors_re" \
  "$old_pump_run_re" \
  "$old_adapter_run_re" \
  "$old_shim_mount_re" \
  "$old_shim_mount_writable_re" \
  "$old_shim_unmount_re"; do
  if grep -Eq -- "$pattern" "$server_lean_file"; then
    server_anchor_ok=0
    server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }forbidden server token matched"
  fi
done
run_async_line="$(grep -nE 'Device\.runMountedAsync' "$server_lean_file" 2>/dev/null | tail -n1 | cut -d: -f1)"
if [[ "${run_async_line:-}" =~ ^[0-9]+$ ]]; then
  post_run_teardown="$(tail -n +"$((run_async_line + 1))" "$server_lean_file" 2>/dev/null | grep -En -- "$old_stop_close_re" || true)"
else
  post_run_teardown="missing Device.runMountedAsync"
fi
if [ -n "$post_run_teardown" ]; then
  server_anchor_ok=0
  server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }post-run stop descriptor close present"
fi
if [ "$removed_entry_detector_ok" -ne 1 ]; then
  server_anchor_ok=0
  server_anchor_detail="${server_anchor_detail}${server_anchor_detail:+; }removed-entry detector controls failed"
fi
if [ "$server_anchor_ok" -eq 1 ]; then
  ok "server-composition-anchors"
else
  bad "server-composition-anchors" "server composition check failed: $server_anchor_detail"
fi

# --- 5. runtime evidence checks (only when --runtime is supplied) ----------------------
if [ "$mode" = "runtime" ]; then
  if [ -n "$runtime_host_log" ] && [ -f "$runtime_host_log" ] && [ -s "$runtime_host_log" ]; then
    ok "runtime-host-log-present"
    host_blocker_ok=0
    host_priv_ok=0
    if grep -Eq '^ok host-blocker: BLOCKED phase=backing-open errno=1 detail=.+ mountTool=fusermount3 protocol=7\.[0-9]+ mountpoint=.+$' "$runtime_host_log" \
       && grep -Eq '^ok host-blocker: DONE status=error cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)* protocol=7\.[0-9]+ mountpoint=.+$' "$runtime_host_log" \
       && grep -Eq '^ok host-blocker: STATS opensBacking=0 registerFailures=[1-9][0-9]* kernelOpens=0$' "$runtime_host_log"; then
      host_blocker_ok=1
    fi
    if grep -Eq '^ok mounted-host: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated pump=leanin-iosource mountpoint=.+$' "$runtime_host_log" \
       && grep -Eq '^ok mounted-host: STATS .*readsBacking=0 .*activeEntries=0 activeHandles=0 ' "$runtime_host_log" \
       && grep -Eq '^ok mounted-host: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=.+$' "$runtime_host_log" \
       && grep -Eq '^ok mounted-host: clean-unmount mountpoint=.+ gone=1$' "$runtime_host_log"; then
      host_priv_ok=1
    fi
    if [ "$host_blocker_ok" -eq 1 ] || [ "$host_priv_ok" -eq 1 ]; then
      ok "runtime-host-outcome"
    else
      bad "runtime-host-outcome" "host log has neither exact unprivileged BLOCKED/clean-unmount evidence nor privileged pass evidence"
    fi
  else
    bad "runtime-host-log-present" "host evidence log missing or empty: ${runtime_host_log:-<empty>}"
  fi

  if [ -n "$runtime_guest_log" ] && [ -f "$runtime_guest_log" ] && [ -s "$runtime_guest_log" ]; then
    ok "runtime-guest-log-present"
    if grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' "$runtime_guest_log" \
       && grep -Eq '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' "$runtime_guest_log"; then
      ok "runtime-guest-kernel-config"
    else
      bad "runtime-guest-kernel-config" "guest kernel config markers missing"
    fi
    if grep -Eq '^GUEST-DEVICE /dev/fuse char=1$' "$runtime_guest_log" \
       && grep -Eq '^GUEST-MODULE fuse loaded=1$' "$runtime_guest_log"; then
      ok "runtime-guest-device-module"
    else
      bad "runtime-guest-device-module" "guest /dev/fuse or fuse module markers missing"
    fi
    ready_line="$(grep -m1 '^ok mounted-vm: READY ' "$runtime_guest_log" 2>/dev/null || true)"
    if [ -n "$ready_line" ] \
       && printf '%s\n' "$ready_line" | grep -Eq '^ok mounted-vm: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated pump=leanin-iosource mountpoint=.+$'; then
      ok "runtime-guest-ready-fields"
    else
      bad "runtime-guest-ready-fields" "guest READY line missing required pump/protocol/passthrough fields"
    fi
    ready_flags2="$(kv_value "$ready_line" flags2)"
    if [[ "${ready_flags2:-}" =~ ^[0-9]+$ ]] && (( (10#$ready_flags2 & 32) != 0 )); then
      ok "runtime-guest-ready-flags2-passthrough-bit"
    else
      bad "runtime-guest-ready-flags2-passthrough-bit" "guest READY flags2='${ready_flags2:-}' lacks bit 32"
    fi
    guest_stats="$(grep -m1 '^ok mounted-vm: STATS ' "$runtime_guest_log" 2>/dev/null || true)"
    guest_ko="$(kv_value "$guest_stats" kernelOpens)"
    guest_kc="$(kv_value "$guest_stats" kernelCloses)"
    if [ -n "$guest_stats" ] \
       && printf '%s\n' "$guest_stats" | grep -Eq '^ok mounted-vm: STATS readsBacking=0 .*activeEntries=0 activeHandles=0 ' \
       && [[ "${guest_ko:-}" =~ ^[0-9]+$ ]] && [[ "${guest_kc:-}" =~ ^[0-9]+$ ]] \
       && [ "$guest_ko" = "$guest_kc" ]; then
      ok "runtime-guest-stats-safety"
    else
      bad "runtime-guest-stats-safety" "guest STATS readsBacking/active/kernel-balance evidence invalid"
    fi
    metric_count="$(grep -c '^ok mounted-vm: METRIC ' "$runtime_guest_log" 2>/dev/null || true)"
    metric_missing_control="$(grep '^ok mounted-vm: METRIC ' "$runtime_guest_log" 2>/dev/null | grep -vc 'control-delta=0' || true)"
    if [ "${metric_count:-0}" -ge 1 ] && [ "${metric_missing_control:-0}" -eq 0 ]; then
      ok "runtime-metrics-control-delta-zero"
    else
      bad "runtime-metrics-control-delta-zero" "metric_count=${metric_count:-0} missing_control_delta=${metric_missing_control:-0}"
    fi
    metrics_shapes_ok=1
    for pattern in \
      'ok mounted-vm: METRIC kind=latency phase=measurement target=virtual-operation method=stat' \
      'ok mounted-vm: METRIC kind=latency phase=measurement target=virtual-userspace method=open-read-close' \
      'ok mounted-vm: METRIC kind=latency phase=measurement target=metadata method=open-read-close' \
      'ok mounted-vm: METRIC kind=latency phase=measurement target=backing-passthrough method=open-close' \
      'ok mounted-vm: METRIC kind=throughput phase=measurement target=backing-passthrough' \
      'ok mounted-vm: METRIC kind=throughput phase=measurement target=virtual-userspace' \
      'ok mounted-vm: METRIC kind=control-throughput phase=measurement target=virtual' \
      'ok mounted-vm: METRIC kind=control-throughput phase=measurement target=backing'; do
      if ! grep -Fq "$pattern" "$runtime_guest_log" 2>/dev/null; then
        metrics_shapes_ok=0
      fi
    done
    if [ "$metrics_shapes_ok" -eq 1 ]; then
      ok "runtime-metrics-required-shapes"
    else
      bad "runtime-metrics-required-shapes" "one or more required METRIC latency/throughput records missing"
    fi
    start_seq="$(sed -n 's/^ok mounted-vm: measurement phase=started control-seq=\([0-9][0-9]*\).*/\1/p' "$runtime_guest_log" 2>/dev/null | head -n1)"
    finish_seq="$(sed -n 's/^ok mounted-vm: measurement phase=finished control-seq=\([0-9][0-9]*\).*/\1/p' "$runtime_guest_log" 2>/dev/null | head -n1)"
    if [ -n "$start_seq" ] && [ "$start_seq" = "$finish_seq" ]; then
      ok "runtime-measurement-control-seq"
    else
      bad "runtime-measurement-control-seq" "start='${start_seq:-}' finish='${finish_seq:-}'"
    fi
    if grep -Eq '^ok mounted-vm: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$runtime_guest_log" \
       && grep -Eq '^ok mounted-vm: clean-unmount mountpoint=/tmp/.* gone=1$' "$runtime_guest_log" \
       && grep -Eq '^GUEST-PASS mounted-vm$' "$runtime_guest_log"; then
      ok "runtime-guest-done-clean-unmount"
    else
      bad "runtime-guest-done-clean-unmount" "guest DONE/clean-unmount/PASS evidence missing"
    fi
  else
    bad "runtime-guest-log-present" "guest log missing or empty: ${runtime_guest_log:-<empty>}"
  fi

  if [ -n "$runtime_report" ] && [ -f "$runtime_report" ] && [ -s "$runtime_report" ]; then
    ok "runtime-report-present"
    report_ready="$(grep -m1 '^READY ' "$runtime_report" 2>/dev/null || true)"
    if [ -n "$report_ready" ] \
       && printf '%s\n' "$report_ready" | grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mountpoint=/tmp/.* pump=leanin-iosource$'; then
      ok "runtime-report-ready-fields"
    else
      bad "runtime-report-ready-fields" "report READY line missing required fields"
    fi
    report_flags2="$(kv_value "$report_ready" flags2)"
    if [[ "${report_flags2:-}" =~ ^[0-9]+$ ]] && (( (10#$report_flags2 & 32) != 0 )); then
      ok "runtime-report-ready-flags2-passthrough-bit"
    else
      bad "runtime-report-ready-flags2-passthrough-bit" "report READY flags2='${report_flags2:-}' lacks bit 32"
    fi
    report_stats="$(grep -m1 '^STATS ' "$runtime_report" 2>/dev/null || true)"
    rb="$(kv_value "$report_stats" readsBacking)"
    ko="$(kv_value "$report_stats" kernelOpens)"
    kc="$(kv_value "$report_stats" kernelCloses)"
    ae="$(kv_value "$report_stats" activeEntries)"
    ah="$(kv_value "$report_stats" activeHandles)"
    rf="$(kv_value "$report_stats" registerFailures)"
    rlf="$(kv_value "$report_stats" releaseFailures)"
    cf="$(kv_value "$report_stats" closeFailures)"
    arf="$(kv_value "$report_stats" adapterRegisterFailures)"
    rel="$(kv_value "$report_stats" releases)"
    ob="$(kv_value "$report_stats" opensBacking)"
    ov="$(kv_value "$report_stats" opensVirtual)"
    if [ -n "$report_stats" ] && [ "$rb" = "0" ] \
       && [[ "${ko:-}" =~ ^[0-9]+$ ]] && [[ "${kc:-}" =~ ^[0-9]+$ ]] && [ "$ko" = "$kc" ] \
       && [ "$ae" = "0" ] && [ "$ah" = "0" ] \
       && [ "$rf" = "0" ] && [ "$rlf" = "0" ] && [ "$cf" = "0" ] && [ "$arf" = "0" ]; then
      ok "runtime-report-stats-safety"
    else
      bad "runtime-report-stats-safety" "report STATS readsBacking/active/kernel-balance/safety-failure fields invalid"
    fi
    if [[ "${rel:-}" =~ ^[0-9]+$ ]] && [[ "${ob:-}" =~ ^[0-9]+$ ]] && [[ "${ov:-}" =~ ^[0-9]+$ ]] \
       && [ "$rel" -eq $((ob + ov)) ]; then
      ok "runtime-report-stats-release-balance"
    else
      bad "runtime-report-stats-release-balance" "report STATS releases='${rel:-}' opensBacking='${ob:-}' opensVirtual='${ov:-}'"
    fi
    if grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/.*$' "$runtime_report"; then
      ok "runtime-report-done-clean-unmount"
    else
      bad "runtime-report-done-clean-unmount" "report DONE status/cleanUnmount evidence missing"
    fi
  else
    bad "runtime-report-present" "server report missing or empty: ${runtime_report:-<empty>}"
  fi
fi

# --- 6. read-only invariant ------------------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
   && [ "$status_before" = "$status_after" ]; then
  ok "readonly-git-status-unchanged"
else
  bad "readonly-git-status-unchanged" "git status changed during audit"
fi

total=$((pass + fail))
if [ "$fail" -eq 0 ]; then
  echo "ok SCOPE ($total checks)"
  exit 0
fi
echo "FAIL SCOPE ($total checks, $fail failed)"
exit 1
