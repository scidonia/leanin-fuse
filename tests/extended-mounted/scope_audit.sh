#!/usr/bin/env bash
# Read-only scope and evidence audit for the mounted extended-operation suite.
#
# Usage:
#   bash tests/extended-mounted/scope_audit.sh
#       static checks relative to the base revision: owned-path confinement, unchanged
#       non-owned surfaces, package requirements and pins, byte-identical VM flake/lock,
#       forbidden server token detectors with controls, required composition calls, no userspace
#       backing fallback, runner/VM/metrics wiring, explicit-failure anchors, process-vocabulary
#       check, README anchors, and read-only behavior.
#   bash tests/extended-mounted/scope_audit.sh --runtime <host-log> <guest-log> <report>...
#       static checks plus runtime checks over the current run's host log, guest log, and server
#       reports: METRIC schema and arithmetic, host READY/STATS/DONE/clean-unmount and blocker
#       evidence, privileged guest markers/evidence/reports, credential evidence, and absence of
#       failure lines.
#
# The script performs no repository writes; temporary files live outside the repository and are
# removed on every exit path. It uses bash, git, grep, sed, awk, and coreutils only.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"
base="3d59fabf5316d789837286c8fbbd9b61e8086fec"
base_spec="${base}^{commit}"
is_allowed_path() {
  case "$1" in
    tests/extended-mounted/*) return 0 ;;
    Fuse/Mem.lean|Fuse/Provider.lean) return 0 ;;
    packages/leanin-fuse/LeanInFuse/Adapter.lean|\
    packages/leanin-fuse/README.md|packages/leanin-fuse/tests/*|\
    packages/leanin-fuse/lakefile.lean|\
    packages/leanin-fuse/lake-manifest.json) return 0 ;;
    packages/leanin-fuse-device/LeanInFuseDevice.lean|\
    packages/leanin-fuse-device/LeanInFuseDevice/*|\
    packages/leanin-fuse-device/README.md|packages/leanin-fuse-device/tests/*|\
    packages/leanin-fuse-device/lakefile.lean|\
    packages/leanin-fuse-device/lake-manifest.json) return 0 ;;
    examples/cached-projection/README.md|\
    examples/cached-projection/lakefile.lean|\
    examples/cached-projection/lake-manifest.json|\
    examples/dynamic-projection/README.md|\
    examples/dynamic-projection/lakefile.lean|\
    examples/dynamic-projection/lake-manifest.json|\
    examples/writable-projection/README.md|\
    examples/writable-projection/lakefile.lean|\
    examples/writable-projection/lake-manifest.json) return 0 ;;
    tests/device/*|tests/integration/*|tests/integration.contract.md|\
    tests/passthrough/*|tests/dynamic-example/*|tests/mounted/*|\
    tests/writable-mounted/*|tests/dynamic/*) return 0 ;;
    README.md|AGENTS.md|ROADMAP.md) return 0 ;;
    tests/FuseMemCheck.lean|tests/FuseDynamicCheck.lean|\
    tests/mem.contract.md|tests/dynamic.contract.md|\
    tests/example/CachedProjectionCheck.lean|\
    tests/example/audit.sh|\
    tests/example/cached-projection.contract.md|\
    tests/writable-example/WritableProjectionCheck.lean|\
    tests/writable-example/audit.sh|\
    tests/writable-example/writable-projection.contract.md) return 0 ;;
    *) return 1 ;;
  esac
}
allowed_excludes=(
  ':(exclude)tests/extended-mounted'
  ':(exclude)Fuse/Mem.lean'
  ':(exclude)Fuse/Provider.lean'
  ':(exclude)packages/leanin-fuse/LeanInFuse/Adapter.lean'
  ':(exclude)packages/leanin-fuse/README.md'
  ':(exclude)packages/leanin-fuse/tests'
  ':(exclude)packages/leanin-fuse/lakefile.lean'
  ':(exclude)packages/leanin-fuse/lake-manifest.json'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice.lean'
  ':(exclude)packages/leanin-fuse-device/LeanInFuseDevice'
  ':(exclude)packages/leanin-fuse-device/README.md'
  ':(exclude)packages/leanin-fuse-device/tests'
  ':(exclude)packages/leanin-fuse-device/lakefile.lean'
  ':(exclude)packages/leanin-fuse-device/lake-manifest.json'
  ':(exclude)examples/cached-projection/README.md'
  ':(exclude)examples/cached-projection/lakefile.lean'
  ':(exclude)examples/cached-projection/lake-manifest.json'
  ':(exclude)examples/dynamic-projection/README.md'
  ':(exclude)examples/dynamic-projection/lakefile.lean'
  ':(exclude)examples/dynamic-projection/lake-manifest.json'
  ':(exclude)examples/writable-projection/README.md'
  ':(exclude)examples/writable-projection/lakefile.lean'
  ':(exclude)examples/writable-projection/lake-manifest.json'
  ':(exclude)tests/device'
  ':(exclude)tests/integration'
  ':(exclude)tests/integration.contract.md'
  ':(exclude)tests/passthrough'
  ':(exclude)tests/dynamic-example'
  ':(exclude)tests/mounted'
  ':(exclude)tests/writable-mounted'
  ':(exclude)tests/dynamic'
  ':(exclude)README.md'
  ':(exclude)AGENTS.md'
  ':(exclude)ROADMAP.md'
  ':(exclude)tests/FuseMemCheck.lean'
  ':(exclude)tests/FuseDynamicCheck.lean'
  ':(exclude)tests/mem.contract.md'
  ':(exclude)tests/dynamic.contract.md'
  ':(exclude)tests/example/CachedProjectionCheck.lean'
  ':(exclude)tests/example/audit.sh'
  ':(exclude)tests/example/cached-projection.contract.md'
  ':(exclude)tests/writable-example/WritableProjectionCheck.lean'
  ':(exclude)tests/writable-example/audit.sh'
  ':(exclude)tests/writable-example/writable-projection.contract.md'
)

mode="static"
runtime_host_log=""
runtime_guest_log=""
runtime_reports=()
if [ "$#" -eq 0 ]; then
  mode="static"
elif [ "$#" -ge 4 ] && [ "$1" = "--runtime" ]; then
  mode="runtime"
  runtime_host_log="$2"
  runtime_guest_log="$3"
  shift 3
  runtime_reports=("$@")
else
  echo "usage: tests/extended-mounted/scope_audit.sh [--runtime <host-log> <guest-log> <report>...]" >&2
  exit 2
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-extended-mounted-audit.XXXXXX")" || {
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
scan_hits_i() {
  local pattern="$1"
  shift
  if [ "$#" -eq 0 ]; then
    return 0
  fi
  grep -HniE -- "$pattern" "$@" 2>/dev/null || true
}
field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}
uint_ge() {
  local value="$1" min="$2"
  [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value >= min ))
}
uint_eq() {
  local value="$1" expected="$2"
  [[ "$value" =~ ^[0-9]+$ ]] && (( 10#$value == expected ))
}
uint_equal_fields() {
  local left="$1" right="$2"
  [[ "$left" =~ ^[0-9]+$ ]] && [[ "$right" =~ ^[0-9]+$ ]] &&
    (( 10#$left == 10#$right ))
}
check_run_metric() {
  local file="$1" label="$2" scope="$3" op="$4" phase="$5" count="$6" bytes="$7"
  local pattern hits
  if [ "$phase" = "latency" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=latency count=${count} bytes=${bytes} elapsedNs=[0-9]+ minNs=[0-9]+ p50Ns=[0-9]+ p95Ns=[0-9]+ p99Ns=[0-9]+ maxNs=[0-9]+\$"
  elif [ "$phase" = "throughput" ]; then
    pattern="^ok ${label}: METRIC mountTool=fusermount3 mountToolVersion=[0-9]+(\\.[0-9]+)+ protocol=7\\.[0-9]+ pump=leanin-iosource scope=${scope} op=${op} phase=throughput count=${count} bytes=${bytes} elapsedNs=[0-9]+ rateMiBps=[0-9]+\\.[0-9]{3}\$"
  else
    return 1
  fi
  hits="$(grep -Ec -- "$pattern" "$file" 2>/dev/null || true)"
  [ "$hits" = "1" ]
}

status_before="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"

# --- 1. base revision and owned-path confinement --------------------------------------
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

changed_file="$tmp/changed-paths.txt"
if [ "$base_ok" -eq 1 ]; then
  {
    git -C "$root" diff --name-only "$base" -- 2>/dev/null
    git -C "$root" ls-files --others --exclude-standard 2>/dev/null
  } | sed '/^$/d' | sort -u > "$changed_file"
  outside=""
  changed_count=0
  while IFS= read -r path; do
    [ -z "$path" ] && continue
    changed_count=$((changed_count + 1))
    if ! is_allowed_path "$path"; then
      outside="${outside}${outside:+ }${path}"
    fi
  done < "$changed_file"
  if [ -z "$outside" ] && [ "$changed_count" -ge 1 ]; then
    ok "scope-path-confinement changed=$changed_count"
  elif [ -n "$outside" ]; then
    bad "scope-path-confinement" "changed/untracked paths outside the permitted combined surfaces: $outside"
  else
    bad "scope-path-confinement" "no changed or untracked paths found on the permitted combined surfaces"
  fi
else
  bad "scope-path-confinement" "base revision unavailable"
fi

# --- 2. unchanged non-owned surfaces ---------------------------------------------------
if [ "$base_ok" -eq 1 ]; then
  if git -C "$root" diff --exit-code "$base" -- . "${allowed_excludes[@]}" \
      >/dev/null 2>&1; then
    ok "non-owned-surfaces-unchanged"
  else
    changed_non_owned="$(git -C "$root" diff --name-only "$base" -- . \
      "${allowed_excludes[@]}" 2>/dev/null | head -n 10 | tr '\n' ' ')"
    bad "non-owned-surfaces-unchanged" "changed non-owned path(s): $changed_non_owned"
  fi
  if [ -s "$changed_file" ]; then
    outside_count=0
    while IFS= read -r path; do
      [ -z "$path" ] && continue
      if ! is_allowed_path "$path"; then
        outside_count=$((outside_count + 1))
      fi
    done < "$changed_file"
    if [ "$outside_count" -eq 0 ]; then
      ok "non-owned-untracked-absent"
    else
      bad "non-owned-untracked-absent" "paths outside the permitted combined surfaces are present"
    fi
  else
    bad "non-owned-untracked-absent" "changed path list unavailable"
  fi
else
  bad "non-owned-surfaces-unchanged" "base revision unavailable"
  bad "non-owned-untracked-absent" "base revision unavailable"
fi

# --- 3. package requirements and pins --------------------------------------------------
pkg="$root/tests/extended-mounted"
lakefile="$pkg/lakefile.lean"
manifest="$pkg/lake-manifest.json"
pkg_toolchain="$pkg/lean-toolchain"
root_toolchain="$root/lean-toolchain"

if [ ! -f "$lakefile" ] || [ ! -f "$manifest" ] || [ ! -f "$pkg_toolchain" ]; then
  bad "package-files-present" "missing lakefile.lean, lake-manifest.json, or lean-toolchain"
  bad "package-requirements-and-pins" "package files missing"
  bad "lean-toolchain-pin-v4.35.0" "package files missing"
  bad "executable-link-args" "package files missing"
else
  ok "package-files-present"
  detail=""
  for line in \
    'require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"' \
    'require fuse from "../.."' \
    'require «leanin-fuse» from "../../packages/leanin-fuse"' \
    'require «writable-projection» from "../../examples/writable-projection"' \
    'require «leanin-fuse-device» from "../../packages/leanin-fuse-device"'; do
    grep -qxF -- "$line" "$lakefile" || detail="${detail}${detail:+; }missing require: $line"
  done
  require_count="$(grep -c '^require ' "$lakefile" 2>/dev/null || true)"
  [ "$require_count" = "5" ] || detail="${detail}${detail:+; }require count $require_count (expected 5)"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    case "$line" in
      'require leanin from git "https://github.com/scidonia/leanin" @ "v0.35.0"'|\
      'require fuse from "../.."'|\
      'require «leanin-fuse» from "../../packages/leanin-fuse"'|\
      'require «writable-projection» from "../../examples/writable-projection"'|\
      'require «leanin-fuse-device» from "../../packages/leanin-fuse-device"') ;;
      *) detail="${detail}${detail:+; }unexpected require: $line" ;;
    esac
  done <<< "$(grep '^require ' "$lakefile" 2>/dev/null || true)"
  grep -qF 'package «extended-mounted»' "$lakefile" || detail="${detail}${detail:+; }missing package name"
  grep -qF 'precompileImports := true' "$lakefile" || detail="${detail}${detail:+; }missing precompileImports := true"
  grep -qF 'lean_exe «leanin-fuse-extended-mounted»' "$lakefile" || detail="${detail}${detail:+; }missing server executable target"
  grep -qF 'root := `ServerMain' "$lakefile" || detail="${detail}${detail:+; }missing server root module"
  for check in \
    '"name": "«extended-mounted»"' \
    '"name": "leanin"' \
    '"name": "fuse"' \
    '"name": "«leanin-fuse»"' \
    '"name": "«writable-projection»"' \
    '"name": "«leanin-fuse-device»"' \
    '"dir": "../.."' \
    '"dir": "../../packages/leanin-fuse"' \
    '"dir": "../../examples/writable-projection"' \
    '"dir": "../../packages/leanin-fuse-device"' \
    '"url": "https://github.com/scidonia/leanin"' \
    '"inputRev": "v0.35.0"' \
    '"rev": "919801f4aae2acb81992d727fce05d5dc84fe33e"'; do
    grep -qF -- "$check" "$manifest" || detail="${detail}${detail:+; }manifest missing $check"
  done
  if [ -z "$detail" ]; then
    ok "package-requirements-and-pins"
  else
    bad "package-requirements-and-pins" "$detail"
  fi
  if grep -qxF 'leanprover/lean4:v4.35.0' "$pkg_toolchain" \
     && grep -qxF 'leanprover/lean4:v4.35.0' "$root_toolchain"; then
    ok "lean-toolchain-pin-v4.35.0"
  else
    bad "lean-toolchain-pin-v4.35.0" "nested or root lean-toolchain is not leanprover/lean4:v4.35.0"
  fi
  link_detail=""
  for token in \
    '"-L", ".lake/packages/leanin/.lake/build/lib"' \
    '"-L", ".lake/packages/leanin/leanin-core/.lake/build/lib"' \
    '"-lnetuv", "-luv"'; do
    grep -qF -- "$token" "$lakefile" || link_detail="${link_detail}${link_detail:+; }missing link arg: $token"
  done
  if [ -z "$link_detail" ]; then
    ok "executable-link-args"
  else
    bad "executable-link-args" "$link_detail"
  fi
fi

# --- 4. VM flake/lock byte identity and nixpkgs pin -----------------------------------
vm_flake="$pkg/vm/flake.nix"
vm_lock="$pkg/vm/flake.lock"
writable_vm="$root/tests/writable-mounted/vm"
vm_pin="151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4"
if [ -f "$vm_flake" ] && [ -f "$vm_lock" ] \
   && cmp -s "$vm_flake" "$writable_vm/flake.nix" \
   && cmp -s "$vm_lock" "$writable_vm/flake.lock"; then
  ok "vm-flake-lock-byte-identical"
else
  bad "vm-flake-lock-byte-identical" "vm/flake.nix or vm/flake.lock differs from tests/writable-mounted/vm/"
fi
if [ -f "$vm_flake" ] && [ -f "$vm_lock" ] \
   && grep -qF "github:NixOS/nixpkgs/$vm_pin" "$vm_flake" \
   && grep -qF "\"rev\": \"$vm_pin\"" "$vm_lock"; then
  ok "vm-nixpkgs-pin"
else
  bad "vm-nixpkgs-pin" "VM flake or lock does not pin nixpkgs $vm_pin"
fi

# --- 5. forbidden server tokens with detector controls --------------------------------
server_sources=()
while IFS= read -r -d '' path; do
  server_sources+=("$path")
done < <(find "$pkg" -path '*/.lake' -prune -o -type f \
  \( -name '*.lean' -o -name '*.c' -o -name '*.h' \) -print0 2>/dev/null)
if [ "${#server_sources[@]}" -ge 1 ]; then
  ok "server-sources-present count=${#server_sources[@]}"
else
  bad "server-sources-present" "no owned Lean/C server sources found under $pkg"
fi

projection_server="$pkg/ExtendedMounted/ProjectionServer.lean"
passthrough_server="$pkg/ExtendedMounted/PassthroughServer.lean"

# Removed entry-point and direct-shim names are assembled at runtime so the audit text
# carries no literal stale API names.
old_run_mounted="Device.run""Mounted"
old_run_sources="Device.run""Sources"
old_run_descriptors="Device.run""Descriptors"
old_pump_run="Pump.""run"
old_adapter_run="Adapter.""run"
old_shim_mount="Shim.""mount"
old_shim_mount_writable="Shim.""mount""Writable"
old_shim_unmount="Shim.""unmount"
old_stop_close="stop.""close"
regex_escape_dots() {
  printf '%s' "$1" | sed 's/\./\\./g'
}
old_run_mounted_re="$(regex_escape_dots "$old_run_mounted")([^A-Za-z_]|\$)"
old_run_sources_re="$(regex_escape_dots "$old_run_sources")([^A-Za-z_]|\$)"
old_run_descriptors_re="$(regex_escape_dots "$old_run_descriptors")([^A-Za-z_]|\$)"
old_pump_run_re="$(regex_escape_dots "$old_pump_run")([^A-Za-z_]|\$)"
old_adapter_run_re="$(regex_escape_dots "$old_adapter_run")([^A-Za-z_]|\$)"
old_shim_mount_re="$(regex_escape_dots "$old_shim_mount")([^A-Za-z_]|\$)"
old_shim_mount_writable_re="$(regex_escape_dots "$old_shim_mount_writable")"
old_shim_unmount_re="$(regex_escape_dots "$old_shim_unmount")"
old_stop_close_re="$(regex_escape_dots "$old_stop_close")"

forbidden_tokens=(
  'pthread_create'
  'std::thread'
  'std::jthread'
  'Std.Thread'
  'Thread.create'
  'IO.Process.spawn'
  'Control.Executor'
  'Runtime.Handle.submit'
  'startCarriers'
  "$old_run_mounted"
  "$old_run_sources"
  "$old_run_descriptors"
  "$old_pump_run"
  "$old_adapter_run"
  "$old_shim_mount"
  "$old_shim_mount_writable"
  "$old_shim_unmount"
)
forbidden_patterns=(
  'pthread_create'
  'std::thread'
  'std::jthread'
  'Std\.Thread'
  'Thread\.create'
  'IO\.Process\.spawn'
  'Control\.Executor'
  'Runtime\.Handle\.submit'
  'startCarriers'
  "$old_run_mounted_re"
  "$old_run_sources_re"
  "$old_run_descriptors_re"
  "$old_pump_run_re"
  "$old_adapter_run_re"
  "$old_shim_mount_re"
  "$old_shim_mount_writable_re"
  "$old_shim_unmount_re"
)
forbidden_labels=(
  'pthread-create'
  'std-thread'
  'std-jthread'
  'std-thread-lean'
  'thread-create'
  'io-process-spawn'
  'control-executor'
  'handle-submit'
  'start-carriers'
  'old-device-mount'
  'old-device-sources'
  'old-device-descriptors'
  'old-pump-run'
  'old-adapter-run'
  'direct-shim-mount'
  'direct-shim-mount-writable'
  'direct-shim-unmount'
)
for i in "${!forbidden_tokens[@]}"; do
  token="${forbidden_tokens[$i]}"
  pattern="${forbidden_patterns[$i]}"
  label="${forbidden_labels[$i]}"
  printf '%s\n' "$token" > "$tmp/forbidden-control.txt"
  if [ -n "$(scan_hits "$pattern" "$tmp/forbidden-control.txt")" ]; then
    ok "forbidden-${label}-detector-positive-control"
  else
    bad "forbidden-${label}-detector-positive-control" "detector missed ${token} in control file"
  fi
  hits="$(scan_hits "$pattern" "${server_sources[@]}")"
  if [ -z "$hits" ]; then
    ok "no-server-${label}"
  else
    bad "no-server-${label}" "$(first_hits "$hits")"
  fi
done
forbidden_re="pthread_create|std::thread|std::jthread|Std\\.Thread|Thread\\.create|IO\\.Process\\.spawn|Control\\.Executor|Runtime\\.Handle\\.submit|startCarriers|${old_run_mounted_re}|${old_run_sources_re}|${old_run_descriptors_re}|${old_pump_run_re}|${old_adapter_run_re}|${old_shim_mount_re}|${old_shim_mount_writable_re}|${old_shim_unmount_re}"
cat > "$tmp/forbidden-clean-control.lean" <<'LEAN'
def clean : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  LeanIn.Runtime.withCarrierLoop fun lp =>
    LeanIn.Runtime.runOn lp e (Device.runMountedAsync options stop config handler hooks)
  LeanIn.Runtime.Io.stop
  let _ := Shim.uninstallStopSignalHandlers
  let _ := Pump.runBlocking pool hooks action
  let _ := Pump.runAsync
  let _ := Shim.mountTool
LEAN
if [ -z "$(scan_hits "$forbidden_re" "$tmp/forbidden-clean-control.lean")" ]; then
  ok "forbidden-detector-negative-control"
else
  bad "forbidden-detector-negative-control" "detector flagged clean control snippet"
fi
entry_executor_ok=1
for server_file in "$projection_server" "$passthrough_server"; do
  count="$(grep -Ec 'LeanIn\.Sched\.Executor\.new' "$server_file" 2>/dev/null || true)"
  [ "${count:-0}" = "1" ] || entry_executor_ok=0
done
if [ -z "$(scan_hits "$forbidden_re" "${server_sources[@]}")" ] && [ "$entry_executor_ok" -eq 1 ]; then
  ok "single-pump-no-extra-executor-or-carrier"
else
  bad "single-pump-no-extra-executor-or-carrier" "$(first_hits "$(scan_hits "$forbidden_re" "${server_sources[@]}")") entry-executor-count=$entry_executor_ok"
fi

post_run_stop_close_hits() {
  local file="$1" line
  line="$(grep -nE 'Device\.runMountedAsync' "$file" 2>/dev/null | tail -n1 | cut -d: -f1)"
  if [[ "${line:-}" =~ ^[0-9]+$ ]]; then
    tail -n +"$((line + 1))" "$file" 2>/dev/null | grep -En -- "$old_stop_close_re" || true
  fi
}
printf '%s\n' 'Device.runMountedAsync options stop config handler hooks' "$old_stop_close" \
  > "$tmp/post-run-stop-close-affirm.lean"
printf '%s\n' "$old_stop_close" 'Device.runMountedAsync options stop config handler hooks' \
  'Shim.uninstallStopSignalHandlers' > "$tmp/post-run-stop-close-clean.lean"
if [ -n "$(post_run_stop_close_hits "$tmp/post-run-stop-close-affirm.lean")" ]; then
  ok "post-run-stop-close-detector-positive-control"
else
  bad "post-run-stop-close-detector-positive-control" "detector missed stop close after the mounted entry"
fi
if [ -z "$(post_run_stop_close_hits "$tmp/post-run-stop-close-clean.lean")" ]; then
  ok "post-run-stop-close-detector-negative-control"
else
  bad "post-run-stop-close-detector-negative-control" "detector flagged pre-run stop close or clean snippet"
fi
post_run_hits=""
for server_file in "$projection_server" "$passthrough_server"; do
  hits="$(post_run_stop_close_hits "$server_file")"
  [ -n "$hits" ] && post_run_hits="${post_run_hits}${post_run_hits:+; }${hits}"
done
if [ -z "$post_run_hits" ]; then
  ok "no-server-post-run-stop-close"
else
  bad "no-server-post-run-stop-close" "$(first_hits "$post_run_hits")"
fi

# --- 6. required composition calls ----------------------------------------------------
composition_specs=(
  'device-run-mounted-async|Device\.runMountedAsync'
  'mount-options|MountOptions'
  'entry-executor|LeanIn\.Sched\.Executor\.new'
  'carrier-loop|withCarrierLoop'
  'run-on|LeanIn\.Runtime\.runOn'
  'io-stop|LeanIn\.Runtime\.Io\.stop'
  'service-handle-request-async|WritableProjection\.Service\.handleRequestAsync'
  'passthrough-handler-with-stats|Passthrough\.handlerWithStats'
  'shim-open-read-only|Shim\.openReadOnly'
  'shim-open-writable|Shim\.openWritable'
)
composition_control="$tmp/composition-control.lean"
cat > "$composition_control" <<'LEAN'
def options : MountOptions := { mountpoint := mnt, fsname := "label", writable := true }
def control := Device.runMountedAsync options stop config handler hooks
def entry := LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
def loop := LeanIn.Runtime.withCarrierLoop fun lp => LeanIn.Runtime.runOn lp entry control
def stopRuntime := LeanIn.Runtime.Io.stop
def service := WritableProjection.Service.handleRequestAsync service request
def passthrough := Passthrough.handlerWithStats state adapter abi
def openRead := Shim.openReadOnly path
def openWrite := Shim.openWritable backingPath
LEAN
composition_control_ok=1
for spec in "${composition_specs[@]}"; do
  pattern="${spec##*|}"
  if [ -z "$(scan_hits "$pattern" "$composition_control")" ]; then
    composition_control_ok=0
  fi
done
if [ "$composition_control_ok" -eq 1 ]; then
  ok "composition-detector-positive-control"
else
  bad "composition-detector-positive-control" "composition detector missed a required token in control file"
fi
printf 'def clean : IO Unit := pure ()\n' > "$tmp/composition-clean.lean"
composition_negative_ok=1
for spec in "${composition_specs[@]}"; do
  pattern="${spec##*|}"
  if [ -n "$(scan_hits "$pattern" "$tmp/composition-clean.lean")" ]; then
    composition_negative_ok=0
  fi
done
if [ "$composition_negative_ok" -eq 1 ]; then
  ok "composition-detector-negative-control"
else
  bad "composition-detector-negative-control" "composition detector flagged clean control file"
fi
for spec in "${composition_specs[@]}"; do
  label="${spec%%|*}"
  pattern="${spec##*|}"
  hits="$(scan_hits "$pattern" "${server_sources[@]}")"
  if [ -n "$hits" ]; then
    ok "composition-${label}"
  else
    bad "composition-${label}" "required composition token missing: ${pattern}"
  fi
done

# --- 7. no userspace backing fallback -------------------------------------------------
handler="$pkg/ExtendedMounted/ProjectionHandler.lean"
platform="$pkg/ExtendedMounted/Platform.lean"
passthrough_server="$pkg/ExtendedMounted/PassthroughServer.lean"
projection_server="$pkg/ExtendedMounted/ProjectionServer.lean"
backing_branch_ok() {
  local file="$1" branch
  branch="$(awk '
    /^[[:space:]]*\| some \.backing =>/ { flag=1 }
    flag && /^[[:space:]]*\| some \.virtual =>/ { exit }
    flag { print }
  ' "$file" 2>/dev/null)"
  [ -n "$branch" ] || return 1
  printf '%s\n' "$branch" | grep -q 'readsBacking := current.readsBacking + 1' || return 1
  printf '%s\n' "$branch" | grep -q 'pure (\.error \.nosys)' || return 1
  if printf '%s\n' "$branch" | grep -Eq 'readFile|readBinFile|openReadOnly|cachePath|readFileMaybe|IO\.FS|handleRequestAsync|openWritable'; then
    return 1
  fi
  return 0
}
if [ -f "$handler" ] && backing_branch_ok "$handler"; then
  ok "handler-backing-read-refusal-no-userspace-fallback"
else
  bad "handler-backing-read-refusal-no-userspace-fallback" "ProjectionHandler .read backing branch lacks ENOSYS refusal or reads backing bytes in userspace"
fi
cat > "$tmp/backing-bad.lean" <<'LEAN'
    | some .backing =>
      LeanIn.Task.Async.ofIO (do let _ ← IO.FS.readFile "backing"; pure ())
      pure (.error .nosys)
    | some .virtual => pure ()
LEAN
if backing_branch_ok "$tmp/backing-bad.lean"; then
  bad "handler-fallback-detector-positive-control" "fallback detector accepted a userspace backing read"
else
  ok "handler-fallback-detector-positive-control"
fi
cat > "$tmp/backing-clean.lean" <<'LEAN'
    | some .backing =>
      LeanIn.Task.Async.ofIO <|
        StatsCell.modify stats fun current =>
          { current with readsBacking := current.readsBacking + 1 }
      pure (.error .nosys)
    | some .virtual => pure ()
LEAN
if backing_branch_ok "$tmp/backing-clean.lean"; then
  ok "handler-fallback-detector-negative-control"
else
  bad "handler-fallback-detector-negative-control" "fallback detector rejected a clean refusal branch"
fi

open_readonly_platform="$(scan_hits 'openReadOnly' "$platform")"
if [ -n "$open_readonly_platform" ] && grep -qF 'cachePath?' "$platform" \
   && grep -qF 'Shim.openReadOnly' "$platform"; then
  ok "platform-openreadonly-cache-anchor"
else
  bad "platform-openreadonly-cache-anchor" "Platform.lean does not open the cached backing file through Shim.openReadOnly and cachePath?"
fi
open_readonly_elsewhere=""
for f in "${server_sources[@]}"; do
  [ "$f" = "$platform" ] && continue
  hits="$(scan_hits 'openReadOnly' "$f")"
  [ -n "$hits" ] && open_readonly_elsewhere="${open_readonly_elsewhere}${open_readonly_elsewhere:+; }${hits}"
done
printf 'let fd <- Shim.openReadOnly path\n' > "$tmp/openreadonly-control.lean"
if [ -n "$(scan_hits 'openReadOnly' "$tmp/openreadonly-control.lean")" ]; then
  ok "openreadonly-detector-positive-control"
else
  bad "openreadonly-detector-positive-control" "openReadOnly detector missed control token"
fi
if [ -z "$open_readonly_elsewhere" ]; then
  ok "openreadonly-platform-only"
else
  bad "openreadonly-platform-only" "$(first_hits "$open_readonly_elsewhere")"
fi

server_entry_runtime_ok() {
  local file="$1" count anchor
  [ -f "$file" ] || return 1
  count="$(grep -Ec 'LeanIn\.Sched\.Executor\.new' "$file" 2>/dev/null || true)"
  [ "${count:-0}" = "1" ] || return 1
  for anchor in \
    'withCarrierLoop' \
    'LeanIn\.Runtime\.runOn' \
    'LeanIn\.Runtime\.Io\.stop' \
    'Device\.runMountedAsync' \
    'Device\.MountOptions' \
    'stop\.installSignalHandlers'; do
    grep -qE -- "$anchor" "$file" || return 1
  done
  return 0
}
if server_entry_runtime_ok "$projection_server" && server_entry_runtime_ok "$passthrough_server"; then
  ok "server-entry-runtime-anchors"
else
  bad "server-entry-runtime-anchors" "server files lack one explicit entry executor or caller-owned carrier-loop anchors"
fi
if [ -f "$passthrough_server" ] \
   && grep -qF 'Shim.openWritable backingPath' "$passthrough_server" \
   && grep -qF 'Passthrough.handlerWithStats' "$passthrough_server" \
   && grep -qF 'Backing.passthroughSessionConfig' "$passthrough_server" \
   && server_entry_runtime_ok "$passthrough_server"; then
  ok "passthrough-openwritable-and-handler-anchor"
else
  bad "passthrough-openwritable-and-handler-anchor" "PassthroughServer lacks writable backing open, handlerWithStats composition, or entry-runtime anchors"
fi
if [ -f "$projection_server" ] \
   && ! grep -qF 'Passthrough.handlerWithStats' "$projection_server" \
   && grep -qF 'Device.runMountedAsync' "$projection_server" \
   && grep -qF 'Backing.passthroughSessionConfig' "$projection_server" \
   && server_entry_runtime_ok "$projection_server"; then
  ok "projection-server-single-handler-anchor"
else
  bad "projection-server-single-handler-anchor" "ProjectionServer lacks single-pump runtime composition or references the passthrough handler"
fi

# --- 8. metrics, runner, VM, report, and contract wiring ------------------------------
client_driver="$pkg/client_driver.py"
host_suite="$pkg/host_suite.sh"
guest_test="$pkg/vm/guest_test.sh"
runsh="$pkg/run.sh"
self="$pkg/scope_audit.sh"
contract_md="$pkg/extended-mounted.contract.md"
contracts_dir="$pkg/contracts"

metrics_wiring_ok=1
for token in 'time.monotonic_ns()' 'METRIC' 'extended-projection' 'extended-virtual' \
             'kernel-backing-read' 'kernel-backing-write' 'minNs' 'p50Ns' 'p95Ns' 'p99Ns' \
             'maxNs' 'rateMiBps' ':.3f' 'measure_copy_file_range_metrics' \
             'measure_getxattr_metrics' 'measure_kernel_backing_read_metrics' \
             'measure_kernel_backing_write_metrics'; do
  grep -qF -- "$token" "$client_driver" || metrics_wiring_ok=0
done
if [ "$metrics_wiring_ok" -eq 1 ]; then
  ok "metrics-emission-wiring"
else
  bad "metrics-emission-wiring" "client_driver.py lacks required monotonic_ns METRIC schema anchors"
fi
if grep -qF 'METRIC mountTool=fusermount3' "$host_suite" \
   && grep -qF 'extended-projection' "$host_suite" \
   && grep -qF 'extended-virtual' "$host_suite" \
   && grep -qF 'kernel-backing-read' "$host_suite" \
   && grep -qF 'kernel-backing-write' "$host_suite" \
   && grep -qF 'METRIC mountTool=fusermount3' "$runsh" \
   && grep -qF 'check_metric_line' "$runsh" \
   && grep -qF 'extended-projection' "$runsh" \
   && grep -qF 'extended-virtual' "$runsh" \
   && grep -qF 'kernel-backing-read' "$runsh" \
   && grep -qF 'kernel-backing-write' "$runsh" \
   && grep -qF 'METRIC ' "$runsh"; then
  ok "metrics-assertion-wiring"
else
  bad "metrics-assertion-wiring" "host_suite.sh or run.sh lacks METRIC presence assertions"
fi
if grep -qF 'host_suite.sh' "$runsh" \
   && grep -qF 'client_driver.py' "$runsh" \
   && grep -qF 'nix build' "$runsh" \
   && grep -qF 'path:$flake' "$runsh" \
   && grep -qF 'timeout --kill-after=15s 300s' "$runsh" \
   && grep -qF 'guest_test' "$runsh" \
   && grep -qF 'scope_audit.sh' "$runsh" \
   && grep -qF 'run_step "scope audit" scope_audit_step' "$runsh" \
   && grep -qF -- '--runtime' "$runsh" \
   && grep -qF 'ok tests/extended-mounted/run.sh' "$runsh" \
   && grep -qF 'run_step "privileged VM passthrough" vm_suite' "$runsh" \
   && grep -qF 'run_step "host passthrough evidence" host_passthrough_evidence' "$runsh" \
   && grep -qF 'run_step "host projection evidence" host_projection_evidence' "$runsh" \
   && grep -qF 'run_step "build writable-projection example" build_writable_projection' "$runsh" \
   && grep -qF 'run_step "build leanin-fuse-device package" build_device_package' "$runsh" \
   && grep -qF 'run_step "build extended-mounted package" build_extended_mounted_package' "$runsh"; then
  ok "runner-audit-wiring"
else
  bad "runner-audit-wiring" "run.sh lacks host/VM/build/audit step wiring"
fi
if grep -qF '[ ! -e /dev/kvm ]' "$runsh" \
   && grep -qF '[ ! -r /dev/kvm ]' "$runsh" \
   && grep -qF '[ ! -w /dev/kvm ]' "$runsh" \
   && grep -qF 'no TCG fallback' "$runsh" \
   && grep -qF 'virtualisation.qemu.forceAccel = true' "$vm_flake"; then
  ok "vm-kvm-requirement-no-tcg"
else
  bad "vm-kvm-requirement-no-tcg" "run.sh or VM flake lacks KVM requirement without TCG fallback"
fi
if grep -qF 'CONFIG_FUSE_PASSTHROUGH=y' "$guest_test" \
   && grep -qF -- '--mode projection' "$guest_test" \
   && grep -qF -- '--mode passthrough' "$guest_test" \
   && grep -qF -- '--mode credentials' "$guest_test" \
   && grep -qF 'GUEST-KERNEL-CONFIG' "$guest_test" \
   && grep -qF 'GUEST-DEVICE /dev/fuse char=1' "$guest_test" \
   && grep -qF 'GUEST-MODULE fuse loaded=1' "$guest_test" \
   && grep -qF 'GUEST-PREFLIGHT server-usage-rc=2' "$guest_test" \
   && grep -qF 'GUEST-LIBS staged=' "$guest_test" \
   && grep -qF 'GUEST-PASS extended-vm' "$guest_test" \
   && grep -qF 'GUEST-EXIT rc=' "$guest_test" \
   && grep -qF 'poweroff' "$guest_test" \
   && grep -qF 'status_file' "$guest_test" \
   && grep -qF 'copy_outputs' "$guest_test"; then
  ok "guest-runner-wiring"
else
  bad "guest-runner-wiring" "vm/guest_test.sh lacks kernel/device/mode/marker/status/poweroff wiring"
fi
if grep -qF "github:NixOS/nixpkgs/$vm_pin" "$vm_flake" \
   && grep -qF 'forceAccel = true' "$vm_flake" \
   && grep -qF 'diskImage = null' "$vm_flake" \
   && grep -qF 'boot.kernelModules = [ "fuse" ]' "$vm_flake" \
   && grep -qF 'guest_test.sh' "$vm_flake" \
   && grep -qF 'TimeoutStartSec = "300"' "$vm_flake"; then
  ok "vm-flake-wiring"
else
  bad "vm-flake-wiring" "vm/flake.nix lacks KVM/kernel/guest/timeout wiring"
fi
if grep -qF 'trap cleanup EXIT' "$runsh" \
   && grep -qF "trap 'exit 130' INT" "$runsh" \
   && grep -qF "trap 'exit 143' TERM" "$runsh" \
   && grep -qF 'fusermount3 -u -z' "$runsh" \
   && grep -qF 'rm -rf "$run_tmp"' "$runsh" \
   && grep -qF 'rm -rf "$vm_root"' "$runsh" \
   && grep -qF 'trap cleanup EXIT' "$host_suite" \
   && grep -qF 'fusermount3 -u -z' "$host_suite" \
   && grep -qF 'rm -rf "$tmp"' "$host_suite" \
   && grep -qF 'trap finish EXIT' "$guest_test" \
   && grep -qF 'sync' "$guest_test" \
   && grep -qF 'poweroff -f' "$guest_test"; then
  ok "cleanup-traps-wiring"
else
  bad "cleanup-traps-wiring" "runner/host/guest scripts lack cleanup trap or unmount/removal anchors"
fi
if grep -qF 'READY pid=' "$projection_server" \
   && grep -qF 'READY pid=' "$passthrough_server" \
   && grep -qF 'BLOCKED phase=backing-open' "$projection_server" \
   && grep -qF 'BLOCKED phase=backing-open' "$passthrough_server" \
   && grep -qF 'DONE pid=' "$projection_server" \
   && grep -qF 'DONE pid=' "$passthrough_server" \
   && grep -qF 'STATS pid=' "$projection_server" \
   && grep -qF 'STATS pid=' "$passthrough_server" \
   && grep -qF 'pump=leanin-iosource' "$projection_server" \
   && grep -qF 'pump=leanin-iosource' "$passthrough_server" \
   && grep -qF 'maxStackDepth=' "$projection_server" \
   && grep -qF 'passthrough=negotiated' "$projection_server" \
   && grep -qF 'ERROR-DETAIL ' "$projection_server" \
   && grep -qF 'ERROR-DETAIL ' "$passthrough_server"; then
  ok "report-protocol-wiring"
else
  bad "report-protocol-wiring" "server sources lack required READY/BLOCKED/STATS/DONE/report anchors"
fi
if [ -f "$self" ] \
   && grep -qF 'mode="runtime"' "$self" \
   && grep -qF 'runtime_reports' "$self" \
   && grep -qF 'metrics.awk' "$self" \
   && grep -qF -- '--runtime' "$self"; then
  ok "scope-audit-runtime-wiring"
else
  bad "scope-audit-runtime-wiring" "scope_audit.sh lacks runtime mode or metrics validator wiring"
fi
if grep -qF 'export PYTHONDONTWRITEBYTECODE=1' "$runsh" \
   && grep -qF 'export PYTHONDONTWRITEBYTECODE=1' "$host_suite" \
   && grep -qF 'export PYTHONDONTWRITEBYTECODE=1' "$guest_test" \
   && grep -qF 'python3 -B' "$guest_test"; then
  ok "python-bytecode-suppression"
else
  bad "python-bytecode-suppression" "runner scripts lack PYTHONDONTWRITEBYTECODE/-B suppression"
fi
contracts_ok=1
contracts_detail=""
if [ ! -f "$contract_md" ] || [ ! -s "$contract_md" ]; then
  contracts_ok=0
  contracts_detail="extended-mounted.contract.md missing or empty"
else
  for n in 1 2 3 4 5 6 7 8 9 10; do
    if ! grep -q "^### XM${n}\$" "$contract_md"; then
      contracts_ok=0
      contracts_detail="missing XM${n} heading"
      break
    fi
  done
fi
if [ ! -d "$contracts_dir" ]; then
  contracts_ok=0
  contracts_detail="contracts directory missing"
else
  while IFS= read -r -d '' script; do
    if ! bash -n "$script" 2>/dev/null; then
      contracts_ok=0
      contracts_detail="contract script does not parse: $script"
      break
    fi
  done < <(find "$contracts_dir" -maxdepth 1 -type f -name 'xm*_*.sh' -print0 2>/dev/null)
  for n in 1 2 3 4 5 6 7 8 9 10; do
    found=0
    for script in "$contracts_dir"/xm"$n"_*.sh; do
      [ -f "$script" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
      contracts_ok=0
      contracts_detail="missing contract script for XM$n"
      break
    fi
  done
fi
if [ "$contracts_ok" -eq 1 ]; then
  ok "contract-files-present-and-parseable"
else
  bad "contract-files-present-and-parseable" "$contracts_detail"
fi

# --- 9. explicit failure, no silent-exit dialect, no external lock -------------------
runner_scripts=("$runsh" "$host_suite" "$guest_test" "$client_driver" "$self")
lock_word="flo""ck"
lock_re="\\b${lock_word}\\b"
printf '%s /tmp/lock\n' "$lock_word" > "$tmp/lock-control.txt"
if [ -n "$(scan_hits "$lock_re" "$tmp/lock-control.txt")" ]; then
  ok "external-lock-detector-positive-control"
else
  bad "external-lock-detector-positive-control" "lock detector missed control token"
fi
lock_hits=""
while IFS= read -r -d '' path; do
  hits="$(scan_hits "$lock_re" "$path")"
  [ -n "$hits" ] && lock_hits="${lock_hits}${lock_hits:+; }${hits}"
done < <(find "$pkg" -path '*/.lake' -prune -o -type f -print0 2>/dev/null)
if [ -z "$lock_hits" ]; then
  ok "no-external-lock-token-in-owned-files"
else
  bad "no-external-lock-token-in-owned-files" "$(first_hits "$lock_hits")"
fi
heavy_token="maren""-heavy-build.lock"
heavy_lock_re="maren""-heavy-build\\.lock"
printf 'lock=%s\n' "$heavy_token" > "$tmp/heavy-lock-control.txt"
if [ -n "$(scan_hits "$heavy_lock_re" "$tmp/heavy-lock-control.txt")" ]; then
  ok "host-lock-path-detector-positive-control"
else
  bad "host-lock-path-detector-positive-control" "host lock path detector missed control token"
fi
host_lock_hits=""
while IFS= read -r -d '' path; do
  hits="$(scan_hits "$heavy_lock_re" "$path")"
  [ -n "$hits" ] && host_lock_hits="${host_lock_hits}${host_lock_hits:+; }${hits}"
done < <(find "$pkg" -path '*/.lake' -prune -o -type f -print0 2>/dev/null)
if [ -z "$host_lock_hits" ]; then
  ok "no-host-lock-path-in-owned-files"
else
  bad "no-host-lock-path-in-owned-files" "$(first_hits "$host_lock_hits")"
fi

exit_dialect_re='^[[:space:]]*(echo|printf)[^#]*(skip|SKIP|skipped)|^[[:space:]]*skip([[:space:]]|$)|@unittest\.skip|self\.skipTest\(|pytest\.mark\.skip'
dialect_line_one="echo ""skip"
dialect_line_two="self.""skipTest(\"x\")"
printf '%s\n%s\n' "$dialect_line_one" "$dialect_line_two" > "$tmp/exit-dialect-control.txt"
if [ -n "$(scan_hits "$exit_dialect_re" "$tmp/exit-dialect-control.txt")" ]; then
  ok "silent-exit-dialect-detector-positive-control"
else
  bad "silent-exit-dialect-detector-positive-control" "silent-exit detector missed control lines"
fi
exit_dialect_hits="$(scan_hits "$exit_dialect_re" "${runner_scripts[@]}")"
if [ -z "$exit_dialect_hits" ]; then
  ok "no-silent-exit-dialect-in-owned-runners"
else
  bad "no-silent-exit-dialect-in-owned-runners" "$(first_hits "$exit_dialect_hits")"
fi

mask_re='(lake build|nix build|host_suite\.sh|client_driver\.py|vm_runner|scope_audit\.sh).*\|\| true'
printf 'lake build || true\n' > "$tmp/mask-control.txt"
if [ -n "$(scan_hits "$mask_re" "$tmp/mask-control.txt")" ]; then
  ok "critical-mask-detector-positive-control"
else
  bad "critical-mask-detector-positive-control" "mask detector missed control line"
fi
mask_hits="$(scan_hits "$mask_re" "$runsh")"
if [ -z "$mask_hits" ]; then
  ok "run-sh-no-critical-mask"
else
  bad "run-sh-no-critical-mask" "$(first_hits "$mask_hits")"
fi

failure_anchors_ok=1
grep -q 'failed=1' "$runsh" || failure_anchors_ok=0
grep -q 'exit 1' "$runsh" || failure_anchors_ok=0
grep -q 'FAIL ' "$runsh" || failure_anchors_ok=0
grep -q 'exit 1' "$host_suite" || failure_anchors_ok=0
grep -q 'FAIL ' "$host_suite" || failure_anchors_ok=0
grep -q 'result_status=1' "$guest_test" || failure_anchors_ok=0
grep -q 'exit 1' "$guest_test" || failure_anchors_ok=0
grep -q 'exit 1' "$self" || failure_anchors_ok=0
grep -q 'FAIL SCOPE' "$self" || failure_anchors_ok=0
if [ "$failure_anchors_ok" -eq 1 ]; then
  ok "explicit-nonzero-failure-anchors"
else
  bad "explicit-nonzero-failure-anchors" "runner scripts lack explicit nonzero FAIL exit anchors"
fi

if [ -f "$pkg/README.md" ] && [ -s "$pkg/README.md" ] \
   && grep -qF 'scope_audit.sh' "$pkg/README.md" \
   && grep -qF 'METRIC' "$pkg/README.md" \
   && grep -qF 'vm/guest_test.sh' "$pkg/README.md" \
   && grep -qF 'extended-projection' "$pkg/README.md" \
   && grep -qF 'extended-virtual' "$pkg/README.md" \
   && grep -qF 'kernel-backing-read' "$pkg/README.md" \
   && grep -qF 'kernel-backing-write' "$pkg/README.md" \
   && grep -qF 'pump=leanin-iosource' "$pkg/README.md" \
   && grep -qF 'fusermount3' "$pkg/README.md" \
   && grep -qF 'Limits' "$pkg/README.md" \
   && grep -qF 'BLOCKED phase=backing-open' "$pkg/README.md" \
   && grep -qF 'READY' "$pkg/README.md" \
   && grep -qF 'STATS' "$pkg/README.md" \
   && grep -qF 'DONE' "$pkg/README.md" \
   && grep -qF 'ERROR-DETAIL' "$pkg/README.md" \
   && grep -qF 'unshare -Urm' "$pkg/README.md" \
   && grep -qF '/dev/kvm' "$pkg/README.md" \
   && grep -qF 'no TCG' "$pkg/README.md" \
   && grep -qF '.metadata.json' "$pkg/README.md" \
   && grep -qF '262144' "$pkg/README.md" \
   && grep -qF 'extended-mounted.contract.md' "$pkg/README.md" \
   && grep -qF 'host_suite.sh' "$pkg/README.md" \
   && grep -qF 'report.projection' "$pkg/README.md" \
   && grep -qF 'report.passthrough' "$pkg/README.md" \
   && grep -qF 'report.credentials' "$pkg/README.md" \
   && grep -qF 'extended-mounted-host-projection' "$pkg/README.md" \
   && grep -qF 'extended-mounted-host-passthrough' "$pkg/README.md" \
   && grep -qF 'extended-vm-projection' "$pkg/README.md" \
   && grep -qF 'extended-vm-passthrough' "$pkg/README.md" \
   && grep -qF 'extended-vm-credentials' "$pkg/README.md" \
   && grep -qF 'mode=writable' "$pkg/README.md" \
   && grep -qF 'maxStackDepth=1' "$pkg/README.md" \
   && grep -qF 'passthrough=negotiated' "$pkg/README.md" \
   && grep -qF 'extended-mounted-host: projection evidence verified' "$pkg/README.md" \
   && grep -qF 'extended-mounted-host: passthrough evidence verified' "$pkg/README.md" \
   && grep -qF 'cached' "$pkg/README.md" \
   && grep -qF 'byte-identical' "$pkg/README.md" \
   && grep -qF -- '--runtime' "$pkg/README.md" \
   && grep -qF '3d59fabf5316d789837286c8fbbd9b61e8086fec' "$pkg/README.md" \
   && grep -qF 'Device.runMountedAsync' "$pkg/README.md" \
   && grep -qF 'MountOptions' "$pkg/README.md" \
   && grep -qF 'withCarrierLoop' "$pkg/README.md" \
   && grep -qF 'runOn' "$pkg/README.md" \
   && grep -qF 'Io.stop' "$pkg/README.md" \
   && grep -qF 'LeanIn.Sched.Executor' "$pkg/README.md" \
   && grep -qF 'Passthrough.handlerWithStats' "$pkg/README.md" \
   && grep -qF 'WritableProjection.Service.handleRequestAsync' "$pkg/README.md" \
   && grep -qF 'Shim.openReadOnly' "$pkg/README.md" \
   && grep -qF 'Shim.openWritable' "$pkg/README.md" \
   && grep -qF 'Pump.BlockingRunner' "$pkg/README.md"; then
  ok "owned-readme-content-anchors"
else
  bad "owned-readme-content-anchors" "owned README.md missing suite documentation anchors"
fi

vocab_words=(
  'plan''ner' 'co''der' 'rev''iewer' 'con''ductor' 'sup''ervisor'
  'work''flow' 'jour''nal' 'led''ger' 'cri''teria' 'de''viation'
  'feature-''lead' 'drift-''checker' 'run ''path' 'work ''item' 'plan-''review'
  'ag''ent' 'clau''de' 'deep''seek' 'open''ai' 'anthro''pic' 'qw''en' 'mi''mo'
)
vocab_re=""
for word in "${vocab_words[@]}"; do
  if [ -z "$vocab_re" ]; then
    vocab_re="\\b${word}\\b"
  else
    vocab_re="${vocab_re}|\\b${word}\\b"
  fi
done
printf '%s %s\n' "${vocab_words[0]}" "${vocab_words[5]}" > "$tmp/process-vocab-control.txt"
if [ -n "$(scan_hits_i "$vocab_re" "$tmp/process-vocab-control.txt")" ]; then
  ok "process-vocabulary-detector-positive-control"
else
  bad "process-vocabulary-detector-positive-control" "process vocabulary detector missed control words"
fi
printf 'def clean : IO Unit := Device.runMountedAsync options stop config handler hooks\n' > "$tmp/process-vocab-clean.txt"
if [ -z "$(scan_hits_i "$vocab_re" "$tmp/process-vocab-clean.txt")" ]; then
  ok "process-vocabulary-detector-negative-control"
else
  bad "process-vocabulary-detector-negative-control" "process vocabulary detector flagged clean control snippet"
fi
vocab_hits=""
while IFS= read -r -d '' path; do
  hits="$(scan_hits_i "$vocab_re" "$path")"
  [ -n "$hits" ] && vocab_hits="${vocab_hits}${vocab_hits:+; }${hits}"
done < <(find "$pkg" -path '*/.lake' -prune -o -type f -print0 2>/dev/null)
if [ -z "$vocab_hits" ]; then
  ok "no-process-vocabulary-in-owned-files"
else
  bad "no-process-vocabulary-in-owned-files" "$(first_hits "$vocab_hits")"
fi

# --- 10. runtime evidence checks ------------------------------------------------------
if [ "$mode" = "runtime" ]; then
  cat > "$tmp/metrics.awk" <<'AWK'
function add_error(msg) { errors = errors msg "\n" }
function parse_fields(str, arr,   n, i, tok, p, k, v, parts) {
  delete arr
  n = split(str, parts, /[ \t]+/)
  for (i = 1; i <= n; i++) {
    tok = parts[i]
    if (tok == "") continue
    p = index(tok, "=")
    if (p <= 1) { add_error("non key=value token '" tok "'"); continue }
    k = substr(tok, 1, p - 1)
    v = substr(tok, p + 1)
    if (k in arr) add_error("duplicate field " k)
    arr[k] = v
  }
}
function is_num(v) { return v ~ /^[0-9]+$/ }
BEGIN {
  split("mountTool mountToolVersion protocol pump scope op phase count bytes elapsedNs minNs p50Ns p95Ns p99Ns maxNs", latency_keys_list, " ")
  for (i in latency_keys_list) latency_allowed[latency_keys_list[i]] = 1
  split("mountTool mountToolVersion protocol pump scope op phase count bytes elapsedNs rateMiBps", throughput_keys_list, " ")
  for (i in throughput_keys_list) throughput_allowed[throughput_keys_list[i]] = 1
}
{
  line = $0
  idx = index(line, ": ")
  if (idx == 0) next
  prefix = substr(line, 1, idx - 1)
  if (substr(prefix, 1, 3) != "ok ") next
  label = substr(prefix, 4)
  rest = substr(line, idx + 2)
  if (rest ~ /^READY /) {
    parse_fields(substr(rest, 7), f)
    ready_mountTool[label] = f["mountTool"]
    ready_version[label] = f["mountToolVersion"]
    ready_protocol[label] = f["protocol"]
    ready_pump[label] = f["pump"]
    ready_seen[label] = 1
  } else if (rest ~ /^METRIC /) {
    parse_fields(substr(rest, 8), f)
    if (f["mountTool"] != "fusermount3") add_error("METRIC " label " mountTool=" f["mountTool"])
    if (f["mountToolVersion"] !~ /^[0-9]+(\.[0-9]+)+$/) add_error("METRIC " label " mountToolVersion=" f["mountToolVersion"])
    if (f["protocol"] !~ /^7\.[0-9]+$/) add_error("METRIC " label " protocol=" f["protocol"])
    if (f["pump"] != "leanin-iosource") add_error("METRIC " label " pump=" f["pump"])
    scope = f["scope"]
    op = f["op"]
    if (scope == "extended-projection" || scope == "extended-virtual") {
      if (op != "copy_file_range" && op != "getxattr") add_error("METRIC " label " invalid op=" op " for scope=" scope)
    } else if (scope == "kernel-backing-read") {
      if (op != "read") add_error("METRIC " label " invalid op=" op " for scope=" scope)
    } else if (scope == "kernel-backing-write") {
      if (op != "write") add_error("METRIC " label " invalid op=" op " for scope=" scope)
    } else {
      add_error("METRIC " label " unknown scope=" scope)
    }
    phase = f["phase"]
    if (phase != "latency" && phase != "throughput") add_error("METRIC " label " phase=" phase)
    if (!is_num(f["count"]) || f["count"] + 0 <= 0) add_error("METRIC " label " count=" f["count"])
    if (!is_num(f["bytes"]) || f["bytes"] + 0 <= 0) add_error("METRIC " label " bytes=" f["bytes"])
    if (!is_num(f["elapsedNs"]) || f["elapsedNs"] + 0 <= 0) add_error("METRIC " label " elapsedNs=" f["elapsedNs"])
    if (!(label in ready_seen)) {
      add_error("METRIC " label " has no READY line for binding")
    } else {
      if (f["mountTool"] != ready_mountTool[label]) add_error("METRIC " label " mountTool != READY")
      if (f["mountToolVersion"] != ready_version[label]) add_error("METRIC " label " mountToolVersion != READY")
      if (f["protocol"] != ready_protocol[label]) add_error("METRIC " label " protocol != READY")
      if (f["pump"] != ready_pump[label]) add_error("METRIC " label " pump != READY")
    }
    if (phase == "latency") {
      for (k in f) {
        if (!(k in latency_allowed)) add_error("METRIC " label " unexpected field " k)
      }
      split("minNs p50Ns p95Ns p99Ns maxNs", q, " ")
      for (i = 1; i <= 5; i++) {
        if (!(q[i] in f) || !is_num(f[q[i]])) add_error("METRIC " label " latency missing/invalid " q[i])
      }
      if (is_num(f["minNs"]) && is_num(f["p50Ns"]) && is_num(f["p95Ns"]) && is_num(f["p99Ns"]) && is_num(f["maxNs"])) {
        if (f["minNs"] + 0 > f["p50Ns"] + 0 || f["p50Ns"] + 0 > f["p95Ns"] + 0 || f["p95Ns"] + 0 > f["p99Ns"] + 0 || f["p99Ns"] + 0 > f["maxNs"] + 0)
          add_error("METRIC " label " latency quantiles out of order")
        if (f["maxNs"] + 0 > f["elapsedNs"] + 0)
          add_error("METRIC " label " latency maxNs exceeds elapsedNs")
      }
    } else if (phase == "throughput") {
      for (k in f) {
        if (!(k in throughput_allowed)) add_error("METRIC " label " unexpected field " k)
      }
      if (f["rateMiBps"] !~ /^[0-9]+\.[0-9][0-9][0-9]$/) {
        add_error("METRIC " label " throughput rateMiBps=" f["rateMiBps"])
      } else if (is_num(f["bytes"]) && is_num(f["elapsedNs"]) && f["elapsedNs"] + 0 > 0) {
        computed = (f["bytes"] + 0) * 1000000000.0 / ((f["elapsedNs"] + 0) * 1048576.0)
        rate = f["rateMiBps"] + 0
        diff = rate - computed
        if (diff < 0) diff = -diff
        if (diff > 0.002) add_error("METRIC " label " rateMiBps=" f["rateMiBps"] " != bytes/elapsed=" computed)
      }
    }
    counts[label SUBSEP scope SUBSEP op SUBSEP phase]++
  }
}
END {
  if (errors != "") {
    printf "%s", errors > "/dev/stderr"
    exit 1
  }
  for (k in counts) {
    split(k, parts, SUBSEP)
    print "COUNT", parts[1], parts[2], parts[3], parts[4], counts[k]
  }
}
AWK
  metric_count() {
    local summary="$1" label="$2" scope="$3" op="$4" phase="$5"
    printf '%s\n' "$summary" | awk -v l="$label" -v s="$scope" -v o="$op" -v p="$phase" \
      '$1 == "COUNT" && $2 == l && $3 == s && $4 == o && $5 == p { print $6 }'
  }

  host_proj_mode=""
  host_pt_mode=""
  if [ -f "$runtime_host_log" ] && [ -s "$runtime_host_log" ]; then
    ok "runtime-host-log-present"
    host_proj_open="$(grep -m1 -E '^ok extended-mounted-host-projection: backing-read-open path=data/backing\.bin mode=' "$runtime_host_log" 2>/dev/null || true)"
    host_pt_open="$(grep -m1 -E '^ok extended-mounted-host-passthrough: backing-write-open path=backing\.txt mode=' "$runtime_host_log" 2>/dev/null || true)"
    host_proj_mode="$(field_value mode "$host_proj_open")"
    host_pt_mode="$(field_value mode "$host_pt_open")"

    if host_summary="$(awk -f "$tmp/metrics.awk" "$runtime_host_log" 2>"$tmp/host-metrics.err")"; then
      ok "runtime-host-metrics-schema-arithmetic"
    else
      host_summary=""
      bad "runtime-host-metrics-schema-arithmetic" "$(head -n 3 "$tmp/host-metrics.err" | tr '\n' ';')"
    fi

    host_metrics_ok=1
    host_metrics_detail=""
    hm_fail() {
      host_metrics_ok=0
      if [ -z "$host_metrics_detail" ]; then host_metrics_detail="$*"; fi
    }
    check_run_metric "$runtime_host_log" "extended-mounted-host-projection" "extended-projection" "copy_file_range" "latency" 64 262144 || hm_fail "missing host projection copy_file_range latency METRIC"
    check_run_metric "$runtime_host_log" "extended-mounted-host-projection" "extended-projection" "copy_file_range" "throughput" 256 1048576 || hm_fail "missing host projection copy_file_range throughput METRIC"
    check_run_metric "$runtime_host_log" "extended-mounted-host-projection" "extended-projection" "getxattr" "latency" 64 576 || hm_fail "missing host projection getxattr latency METRIC"
    check_run_metric "$runtime_host_log" "extended-mounted-host-passthrough" "extended-virtual" "copy_file_range" "latency" 64 262144 || hm_fail "missing host passthrough copy_file_range latency METRIC"
    check_run_metric "$runtime_host_log" "extended-mounted-host-passthrough" "extended-virtual" "copy_file_range" "throughput" 256 1048576 || hm_fail "missing host passthrough copy_file_range throughput METRIC"
    check_run_metric "$runtime_host_log" "extended-mounted-host-passthrough" "extended-virtual" "getxattr" "latency" 64 576 || hm_fail "missing host passthrough getxattr latency METRIC"
    expected_host_metrics=6
    case "$host_proj_mode" in
      blocked)
        cnt="$(grep -Ec '^ok extended-mounted-host-projection: METRIC .* scope=kernel-backing-read ' "$runtime_host_log" 2>/dev/null || true)"
        [ "$cnt" = "0" ] || hm_fail "blocked host projection emitted $cnt kernel-backing-read METRIC lines"
        ;;
      privileged)
        expected_host_metrics=$((expected_host_metrics + 2))
        check_run_metric "$runtime_host_log" "extended-mounted-host-projection" "kernel-backing-read" "read" "latency" 64 262144 || hm_fail "missing privileged host projection kernel-backing-read latency METRIC"
        check_run_metric "$runtime_host_log" "extended-mounted-host-projection" "kernel-backing-read" "read" "throughput" 64 262144 || hm_fail "missing privileged host projection kernel-backing-read throughput METRIC"
        ;;
      *)
        hm_fail "host projection backing mode '${host_proj_mode}' is not blocked or privileged"
        ;;
    esac
    case "$host_pt_mode" in
      blocked)
        cnt="$(grep -Ec '^ok extended-mounted-host-passthrough: METRIC .* scope=kernel-backing-write ' "$runtime_host_log" 2>/dev/null || true)"
        [ "$cnt" = "0" ] || hm_fail "blocked host passthrough emitted $cnt kernel-backing-write METRIC lines"
        ;;
      privileged)
        expected_host_metrics=$((expected_host_metrics + 2))
        check_run_metric "$runtime_host_log" "extended-mounted-host-passthrough" "kernel-backing-write" "write" "latency" 64 262144 || hm_fail "missing privileged host passthrough kernel-backing-write latency METRIC"
        check_run_metric "$runtime_host_log" "extended-mounted-host-passthrough" "kernel-backing-write" "write" "throughput" 64 262144 || hm_fail "missing privileged host passthrough kernel-backing-write throughput METRIC"
        ;;
      *)
        hm_fail "host passthrough backing mode '${host_pt_mode}' is not blocked or privileged"
        ;;
    esac
    actual_host_metrics="$(grep -Ec ': METRIC ' "$runtime_host_log" 2>/dev/null || true)"
    [ "$actual_host_metrics" = "$expected_host_metrics" ] || hm_fail "host METRIC line count $actual_host_metrics (expected $expected_host_metrics)"
    if [ -n "$host_summary" ]; then
      for spec in \
        "extended-mounted-host-projection extended-projection copy_file_range latency" \
        "extended-mounted-host-projection extended-projection copy_file_range throughput" \
        "extended-mounted-host-projection extended-projection getxattr latency" \
        "extended-mounted-host-passthrough extended-virtual copy_file_range latency" \
        "extended-mounted-host-passthrough extended-virtual copy_file_range throughput" \
        "extended-mounted-host-passthrough extended-virtual getxattr latency"; do
        read -r ml ms mo mp <<< "$spec"
        [ "$(metric_count "$host_summary" "$ml" "$ms" "$mo" "$mp")" = "1" ] || hm_fail "host METRIC $spec count is not 1"
      done
      if [ "$host_proj_mode" = "privileged" ]; then
        [ "$(metric_count "$host_summary" "extended-mounted-host-projection" "kernel-backing-read" "read" "latency")" = "1" ] || hm_fail "privileged host projection kernel-backing-read latency count is not 1"
        [ "$(metric_count "$host_summary" "extended-mounted-host-projection" "kernel-backing-read" "read" "throughput")" = "1" ] || hm_fail "privileged host projection kernel-backing-read throughput count is not 1"
      fi
      if [ "$host_pt_mode" = "privileged" ]; then
        [ "$(metric_count "$host_summary" "extended-mounted-host-passthrough" "kernel-backing-write" "write" "latency")" = "1" ] || hm_fail "privileged host passthrough kernel-backing-write latency count is not 1"
        [ "$(metric_count "$host_summary" "extended-mounted-host-passthrough" "kernel-backing-write" "write" "throughput")" = "1" ] || hm_fail "privileged host passthrough kernel-backing-write throughput count is not 1"
      fi
    fi
    if [ "$host_metrics_ok" -eq 1 ]; then
      ok "runtime-host-metrics-required-scopes"
    else
      bad "runtime-host-metrics-required-scopes" "$host_metrics_detail"
    fi

    host_lifecycle_ok=1
    host_lifecycle_detail=""
    hl_fail() {
      host_lifecycle_ok=0
      if [ -z "$host_lifecycle_detail" ]; then host_lifecycle_detail="$*"; fi
    }
    for hl in extended-mounted-host-projection extended-mounted-host-passthrough; do
      ready_line="$(grep -m1 "^ok ${hl}: READY " "$runtime_host_log" 2>/dev/null || true)"
      done_line="$(grep -m1 "^ok ${hl}: DONE " "$runtime_host_log" 2>/dev/null || true)"
      stats_line="$(grep -m1 "^ok ${hl}: STATS " "$runtime_host_log" 2>/dev/null || true)"
      ready_count="$(grep -c "^ok ${hl}: READY " "$runtime_host_log" 2>/dev/null || true)"
      done_count="$(grep -c "^ok ${hl}: DONE " "$runtime_host_log" 2>/dev/null || true)"
      stats_count="$(grep -c "^ok ${hl}: STATS " "$runtime_host_log" 2>/dev/null || true)"
      unmount_count="$(grep -Ec "^ok ${hl}: clean-unmount mountpoint=.+ gone=1$" "$runtime_host_log" 2>/dev/null || true)"
      complete_count="$(grep -Fxc "ok ${hl}: suite complete" "$runtime_host_log" 2>/dev/null || true)"
      [ "$ready_count" = "1" ] || hl_fail "$hl READY count $ready_count"
      [ "$done_count" = "1" ] || hl_fail "$hl DONE count $done_count"
      [ "$stats_count" = "1" ] || hl_fail "$hl STATS count $stats_count"
      [ "$unmount_count" = "1" ] || hl_fail "$hl clean-unmount count $unmount_count"
      [ "$complete_count" = "1" ] || hl_fail "$hl suite complete count $complete_count"
      printf '%s\n' "$ready_line" | grep -Eq '^ok [^:]+: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=[^ ]+$' || hl_fail "$hl READY line malformed"
      printf '%s\n' "$done_line" | grep -Eq '^ok [^:]+: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=[^ ]+$' || hl_fail "$hl DONE line malformed"
      printf '%s\n' "$stats_line" | grep -Eq "^ok ${hl}: STATS " || hl_fail "$hl STATS line missing"
      flags="$(field_value flags "$ready_line")"
      if [[ "$flags" =~ ^[0-9]+$ ]] && (( (10#$flags & 8192) != 0 )); then :; else hl_fail "$hl READY flags lack FUSE_DO_READDIRPLUS bit 8192"; fi
      if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
        for key in mountTool mountToolVersion protocol mountpoint; do
          [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || hl_fail "$hl DONE $key differs from READY"
        done
      fi
      if [ -n "$stats_line" ]; then
        [ "$(field_value activeEntries "$stats_line")" = "0" ] || hl_fail "$hl STATS activeEntries != 0"
        [ "$(field_value activeHandles "$stats_line")" = "0" ] || hl_fail "$hl STATS activeHandles != 0"
        for key in readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod setxattr removexattr fallocate copy_file_range; do
          uint_ge "$(field_value "$key" "$stats_line")" 1 || hl_fail "$hl STATS $key < 1"
        done
        case "$hl" in
          *projection)
            for key in opensVirtual readsVirtual releases metadataRequests deniedOpens writeThroughs permissionRefusals fetches; do
              uint_ge "$(field_value "$key" "$stats_line")" 1 || hl_fail "$hl STATS $key < 1"
            done
            for key in openHandles releaseFailures closeFailures writeThroughFailures fetchFailures readsBacking opensBackingWritable; do
              uint_eq "$(field_value "$key" "$stats_line")" 0 || hl_fail "$hl STATS $key != 0"
            done
            ;;
          *passthrough)
            for key in opensVirtual readsVirtual releases metadataRequests writeRequests userspaceWrites deniedOpens; do
              uint_ge "$(field_value "$key" "$stats_line")" 1 || hl_fail "$hl STATS $key < 1"
            done
            for key in releaseFailures closeFailures readsBacking backingWriteRefusals; do
              uint_eq "$(field_value "$key" "$stats_line")" 0 || hl_fail "$hl STATS $key != 0"
            done
            ;;
        esac
      fi
      if [ "$hl" = "extended-mounted-host-projection" ]; then
        dirs=(/ /ext /data /cred)
        fixture_lines=(
          "ok ${hl}: fixture path=ext/mutable.txt bytes=25 exact=1"
          "ok ${hl}: fixture path=ext/readonly.txt bytes=26 exact=1"
          "ok ${hl}: fixture path=ext/perm-0444.txt bytes=25 exact=1"
          "ok ${hl}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm"
          "ok ${hl}: fixture path=data/backing.bin size=262144 mode=438"
          "ok ${hl}: fixture path=cred/owned.txt bytes=26 mode=420"
          "ok ${hl}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm"
        )
      else
        dirs=(/ /ext /cred /sub)
        fixture_lines=(
          "ok ${hl}: fixture path=ext/mutable.txt bytes=25 exact=1"
          "ok ${hl}: fixture path=ext/readonly.txt bytes=26 exact=1"
          "ok ${hl}: fixture path=ext/perm-0444.txt bytes=25 exact=1"
          "ok ${hl}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm"
          "ok ${hl}: fixture path=backing.txt size=262144 mode=438"
          "ok ${hl}: fixture path=cred/owned.txt bytes=26 mode=420"
          "ok ${hl}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm"
        )
      fi
      for dir in "${dirs[@]}"; do
        grep -Fqx "ok ${hl}: readdirplus path=${dir} exact=1 attrs=exact" "$runtime_host_log" || hl_fail "$hl missing readdirplus evidence for $dir"
      done
      for line in "${fixture_lines[@]}"; do
        grep -Fqx -- "$line" "$runtime_host_log" || hl_fail "$hl missing fixture evidence: $line"
      done
      common_lines=(
        "ok ${hl}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact"
        "ok ${hl}: statx path=cred/owned.txt attrs=exact"
        "ok ${hl}: statx path=ext/xe-missing errno=2"
        "ok ${hl}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged"
        "ok ${hl}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged"
        "ok ${hl}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged"
        "ok ${hl}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged"
        "ok ${hl}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged"
        "ok ${hl}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk"
        "ok ${hl}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1"
        "ok ${hl}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1"
        "ok ${hl}: fsyncdir paths=root,ext ok=1"
        "ok ${hl}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1"
        "ok ${hl}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1"
        "ok ${hl}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1"
        "ok ${hl}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact"
        "ok ${hl}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1"
      )
      for line in "${common_lines[@]}"; do
        grep -Fqx -- "$line" "$runtime_host_log" || hl_fail "$hl missing evidence: $line"
      done
    done
    if [ "$host_lifecycle_ok" -eq 1 ]; then
      ok "runtime-host-session-lifecycle"
    else
      bad "runtime-host-session-lifecycle" "$host_lifecycle_detail"
    fi

    host_blocked_ok=1
    host_blocked_detail=""
    hb_fail() {
      host_blocked_ok=0
      if [ -z "$host_blocked_detail" ]; then host_blocked_detail="$*"; fi
    }
    proj_ready="$(grep -m1 '^ok extended-mounted-host-projection: READY ' "$runtime_host_log" 2>/dev/null || true)"
    proj_protocol="$(field_value protocol "$proj_ready")"
    proj_mnt="$(field_value mountpoint "$proj_ready")"
    proj_open_count="$(grep -Ec '^ok extended-mounted-host-projection: backing-read-open path=data/backing\.bin mode=(blocked|privileged) ' "$runtime_host_log" 2>/dev/null || true)"
    [ "$proj_open_count" = "1" ] || hb_fail "host projection backing-read-open evidence count $proj_open_count"
    proj_stats="$(grep -m1 '^ok extended-mounted-host-projection: STATS ' "$runtime_host_log" 2>/dev/null || true)"
    case "$host_proj_mode" in
      blocked)
        grep -Fqx 'ok extended-mounted-host-projection: backing-read-open path=data/backing.bin mode=blocked errno=1 blocked-lines=1 cache=exact remote=exact' "$runtime_host_log" || hb_fail "blocked host projection backing-read-open line missing"
        if [ -n "$proj_protocol" ] && [ -n "$proj_mnt" ]; then
          grep -Fqx "ok extended-mounted-host-projection: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=${proj_protocol} mountpoint=${proj_mnt} blocked-lines=1" "$runtime_host_log" || hb_fail "blocked host projection blocker line missing or not bound to READY"
        else
          hb_fail "blocked host projection READY protocol/mountpoint unavailable"
        fi
        if [ -n "$proj_stats" ]; then
          uint_ge "$(field_value registerFailures "$proj_stats")" 1 || hb_fail "blocked host projection registerFailures < 1"
          uint_ge "$(field_value adapterRegisterFailures "$proj_stats")" 1 || hb_fail "blocked host projection adapterRegisterFailures < 1"
          uint_eq "$(field_value opensBacking "$proj_stats")" 0 || hb_fail "blocked host projection opensBacking != 0"
          uint_eq "$(field_value opensBackingWritable "$proj_stats")" 0 || hb_fail "blocked host projection opensBackingWritable != 0"
          uint_eq "$(field_value kernelOpens "$proj_stats")" 0 || hb_fail "blocked host projection kernelOpens != 0"
          uint_eq "$(field_value kernelCloses "$proj_stats")" 0 || hb_fail "blocked host projection kernelCloses != 0"
          uint_eq "$(field_value readsBacking "$proj_stats")" 0 || hb_fail "blocked host projection readsBacking != 0"
        else
          hb_fail "blocked host projection STATS line missing"
        fi
        ;;
      privileged)
        grep -Fqx 'ok extended-mounted-host-projection: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact' "$runtime_host_log" || hb_fail "privileged host projection backing-read-open line missing"
        if grep -Eq '^ok extended-mounted-host-projection: blocker ' "$runtime_host_log" 2>/dev/null; then hb_fail "privileged host projection emitted blocker evidence"; fi
        if [ -n "$proj_stats" ]; then
          uint_eq "$(field_value registerFailures "$proj_stats")" 0 || hb_fail "privileged host projection registerFailures != 0"
          uint_eq "$(field_value adapterRegisterFailures "$proj_stats")" 0 || hb_fail "privileged host projection adapterRegisterFailures != 0"
          uint_ge "$(field_value opensBacking "$proj_stats")" 1 || hb_fail "privileged host projection opensBacking < 1"
          uint_ge "$(field_value kernelOpens "$proj_stats")" 1 || hb_fail "privileged host projection kernelOpens < 1"
          uint_equal_fields "$(field_value kernelCloses "$proj_stats")" "$(field_value kernelOpens "$proj_stats")" || hb_fail "privileged host projection kernelCloses != kernelOpens"
          uint_eq "$(field_value readsBacking "$proj_stats")" 0 || hb_fail "privileged host projection readsBacking != 0"
        else
          hb_fail "privileged host projection STATS line missing"
        fi
        ;;
      *)
        hb_fail "host projection backing mode '${host_proj_mode}' is not blocked or privileged"
        ;;
    esac

    pt_ready="$(grep -m1 '^ok extended-mounted-host-passthrough: READY ' "$runtime_host_log" 2>/dev/null || true)"
    pt_protocol="$(field_value protocol "$pt_ready")"
    pt_mnt="$(field_value mountpoint "$pt_ready")"
    pt_open_count="$(grep -Ec '^ok extended-mounted-host-passthrough: backing-write-open path=backing\.txt mode=(blocked|privileged) ' "$runtime_host_log" 2>/dev/null || true)"
    [ "$pt_open_count" = "1" ] || hb_fail "host passthrough backing-write-open evidence count $pt_open_count"
    pt_stats="$(grep -m1 '^ok extended-mounted-host-passthrough: STATS ' "$runtime_host_log" 2>/dev/null || true)"
    case "$host_pt_mode" in
      blocked)
        grep -Fqx 'ok extended-mounted-host-passthrough: backing-write-open path=backing.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged' "$runtime_host_log" || hb_fail "blocked host passthrough backing-write-open line missing"
        if [ -n "$pt_protocol" ] && [ -n "$pt_mnt" ]; then
          grep -Fqx "ok extended-mounted-host-passthrough: blocker phase=backing-open errno=1 detail=registering backing file for logical id 1 failed: errno 1 mountTool=fusermount3 protocol=${pt_protocol} mountpoint=${pt_mnt} blocked-lines=1" "$runtime_host_log" || hb_fail "blocked host passthrough blocker line missing or not bound to READY"
        else
          hb_fail "blocked host passthrough READY protocol/mountpoint unavailable"
        fi
        if [ -n "$pt_stats" ]; then
          uint_ge "$(field_value registerFailures "$pt_stats")" 1 || hb_fail "blocked host passthrough registerFailures < 1"
          uint_ge "$(field_value adapterRegisterFailures "$pt_stats")" 1 || hb_fail "blocked host passthrough adapterRegisterFailures < 1"
          uint_eq "$(field_value opensBacking "$pt_stats")" 0 || hb_fail "blocked host passthrough opensBacking != 0"
          uint_eq "$(field_value opensBackingWritable "$pt_stats")" 0 || hb_fail "blocked host passthrough opensBackingWritable != 0"
          uint_eq "$(field_value kernelOpens "$pt_stats")" 0 || hb_fail "blocked host passthrough kernelOpens != 0"
          uint_eq "$(field_value kernelCloses "$pt_stats")" 0 || hb_fail "blocked host passthrough kernelCloses != 0"
          uint_eq "$(field_value readsBacking "$pt_stats")" 0 || hb_fail "blocked host passthrough readsBacking != 0"
          uint_eq "$(field_value backingWriteRefusals "$pt_stats")" 0 || hb_fail "blocked host passthrough backingWriteRefusals != 0"
        else
          hb_fail "blocked host passthrough STATS line missing"
        fi
        ;;
      privileged)
        grep -Fqx 'ok extended-mounted-host-passthrough: backing-write-open path=backing.txt mode=privileged patch=12 host-exact=1 mounted-exact=1' "$runtime_host_log" || hb_fail "privileged host passthrough backing-write-open line missing"
        grep -Fqx 'ok extended-mounted-host-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1' "$runtime_host_log" || hb_fail "privileged host passthrough backing-write-final line missing"
        if grep -Eq '^ok extended-mounted-host-passthrough: blocker ' "$runtime_host_log" 2>/dev/null; then hb_fail "privileged host passthrough emitted blocker evidence"; fi
        if [ -n "$pt_stats" ]; then
          uint_eq "$(field_value registerFailures "$pt_stats")" 0 || hb_fail "privileged host passthrough registerFailures != 0"
          uint_eq "$(field_value adapterRegisterFailures "$pt_stats")" 0 || hb_fail "privileged host passthrough adapterRegisterFailures != 0"
          uint_ge "$(field_value opensBacking "$pt_stats")" 1 || hb_fail "privileged host passthrough opensBacking < 1"
          uint_ge "$(field_value opensBackingWritable "$pt_stats")" 1 || hb_fail "privileged host passthrough opensBackingWritable < 1"
          uint_ge "$(field_value kernelOpens "$pt_stats")" 1 || hb_fail "privileged host passthrough kernelOpens < 1"
          uint_equal_fields "$(field_value kernelCloses "$pt_stats")" "$(field_value kernelOpens "$pt_stats")" || hb_fail "privileged host passthrough kernelCloses != kernelOpens"
          uint_eq "$(field_value readsBacking "$pt_stats")" 0 || hb_fail "privileged host passthrough readsBacking != 0"
          uint_eq "$(field_value backingWriteRefusals "$pt_stats")" 0 || hb_fail "privileged host passthrough backingWriteRefusals != 0"
        else
          hb_fail "privileged host passthrough STATS line missing"
        fi
        ;;
      *)
        hb_fail "host passthrough backing mode '${host_pt_mode}' is not blocked or privileged"
        ;;
    esac
    if [ "$host_blocked_ok" -eq 1 ]; then
      ok "runtime-host-blocked-evidence"
    else
      bad "runtime-host-blocked-evidence" "$host_blocked_detail"
    fi

    if grep -Eq '^FAIL |^ERROR |^ERROR-DETAIL |^BLOCKED ' "$runtime_host_log" 2>/dev/null \
       || grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$runtime_host_log" 2>/dev/null; then
      bad "runtime-host-no-failure-or-silent-exit-lines" "host log contains failure, raw BLOCKED/ERROR, or silent-exit lines"
    else
      ok "runtime-host-no-failure-or-silent-exit-lines"
    fi
  else
    bad "runtime-host-log-present" "host evidence log missing or empty: ${runtime_host_log:-<empty>}"
  fi

  if [ -f "$runtime_guest_log" ] && [ -s "$runtime_guest_log" ]; then
    ok "runtime-guest-log-present"
    if guest_summary="$(awk -f "$tmp/metrics.awk" "$runtime_guest_log" 2>"$tmp/guest-metrics.err")"; then
      ok "runtime-guest-metrics-schema-arithmetic"
    else
      guest_summary=""
      bad "runtime-guest-metrics-schema-arithmetic" "$(head -n 3 "$tmp/guest-metrics.err" | tr '\n' ';')"
    fi

    guest_metrics_ok=1
    guest_metrics_detail=""
    gm_fail() {
      guest_metrics_ok=0
      if [ -z "$guest_metrics_detail" ]; then guest_metrics_detail="$*"; fi
    }
    check_run_metric "$runtime_guest_log" "extended-vm-projection" "extended-projection" "copy_file_range" "latency" 64 262144 || gm_fail "missing VM projection copy_file_range latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-projection" "extended-projection" "copy_file_range" "throughput" 256 1048576 || gm_fail "missing VM projection copy_file_range throughput METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-projection" "extended-projection" "getxattr" "latency" 64 576 || gm_fail "missing VM projection getxattr latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-projection" "kernel-backing-read" "read" "latency" 64 262144 || gm_fail "missing VM projection kernel-backing-read latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-projection" "kernel-backing-read" "read" "throughput" 64 262144 || gm_fail "missing VM projection kernel-backing-read throughput METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "latency" 64 262144 || gm_fail "missing VM passthrough copy_file_range latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-passthrough" "extended-virtual" "copy_file_range" "throughput" 256 1048576 || gm_fail "missing VM passthrough copy_file_range throughput METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-passthrough" "extended-virtual" "getxattr" "latency" 64 576 || gm_fail "missing VM passthrough getxattr latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-passthrough" "kernel-backing-write" "write" "latency" 64 262144 || gm_fail "missing VM passthrough kernel-backing-write latency METRIC"
    check_run_metric "$runtime_guest_log" "extended-vm-passthrough" "kernel-backing-write" "write" "throughput" 64 262144 || gm_fail "missing VM passthrough kernel-backing-write throughput METRIC"
    actual_guest_metrics="$(grep -Ec ': METRIC ' "$runtime_guest_log" 2>/dev/null || true)"
    [ "$actual_guest_metrics" = "10" ] || gm_fail "guest METRIC line count $actual_guest_metrics (expected 10)"
    if [ -n "$guest_summary" ]; then
      for spec in \
        "extended-vm-projection extended-projection copy_file_range latency" \
        "extended-vm-projection extended-projection copy_file_range throughput" \
        "extended-vm-projection extended-projection getxattr latency" \
        "extended-vm-projection kernel-backing-read read latency" \
        "extended-vm-projection kernel-backing-read read throughput" \
        "extended-vm-passthrough extended-virtual copy_file_range latency" \
        "extended-vm-passthrough extended-virtual copy_file_range throughput" \
        "extended-vm-passthrough extended-virtual getxattr latency" \
        "extended-vm-passthrough kernel-backing-write write latency" \
        "extended-vm-passthrough kernel-backing-write write throughput"; do
        read -r ml ms mo mp <<< "$spec"
        [ "$(metric_count "$guest_summary" "$ml" "$ms" "$mo" "$mp")" = "1" ] || gm_fail "guest METRIC $spec count is not 1"
      done
    fi
    if [ "$guest_metrics_ok" -eq 1 ]; then
      ok "runtime-guest-metrics-required-scopes"
    else
      bad "runtime-guest-metrics-required-scopes" "$guest_metrics_detail"
    fi

    guest_lifecycle_ok=1
    guest_lifecycle_detail=""
    gl_fail() {
      guest_lifecycle_ok=0
      if [ -z "$guest_lifecycle_detail" ]; then guest_lifecycle_detail="$*"; fi
    }
    for gl in extended-vm-projection extended-vm-passthrough extended-vm-credentials; do
      ready_line="$(grep -m1 "^ok ${gl}: READY " "$runtime_guest_log" 2>/dev/null || true)"
      done_line="$(grep -m1 "^ok ${gl}: DONE " "$runtime_guest_log" 2>/dev/null || true)"
      stats_line="$(grep -m1 "^ok ${gl}: STATS " "$runtime_guest_log" 2>/dev/null || true)"
      ready_count="$(grep -c "^ok ${gl}: READY " "$runtime_guest_log" 2>/dev/null || true)"
      done_count="$(grep -c "^ok ${gl}: DONE " "$runtime_guest_log" 2>/dev/null || true)"
      stats_count="$(grep -c "^ok ${gl}: STATS " "$runtime_guest_log" 2>/dev/null || true)"
      unmount_count="$(grep -Ec "^ok ${gl}: clean-unmount mountpoint=/tmp/wm/.* gone=1$" "$runtime_guest_log" 2>/dev/null || true)"
      complete_count="$(grep -Fxc "ok ${gl}: suite complete" "$runtime_guest_log" 2>/dev/null || true)"
      [ "$ready_count" = "1" ] || gl_fail "$gl READY count $ready_count"
      [ "$done_count" = "1" ] || gl_fail "$gl DONE count $done_count"
      [ "$stats_count" = "1" ] || gl_fail "$gl STATS count $stats_count"
      [ "$unmount_count" = "1" ] || gl_fail "$gl clean-unmount count $unmount_count"
      [ "$complete_count" = "1" ] || gl_fail "$gl suite complete count $complete_count"
      printf '%s\n' "$ready_line" | grep -Eq '^ok [^:]+: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=/tmp/wm/[^ ]+$' || gl_fail "$gl READY line malformed"
      printf '%s\n' "$done_line" | grep -Eq '^ok [^:]+: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=/tmp/wm/[^ ]+$' || gl_fail "$gl DONE line malformed"
      printf '%s\n' "$stats_line" | grep -Eq "^ok ${gl}: STATS " || gl_fail "$gl STATS line missing"
      flags="$(field_value flags "$ready_line")"
      if [[ "$flags" =~ ^[0-9]+$ ]] && (( (10#$flags & 8192) != 0 )); then :; else gl_fail "$gl READY flags lack FUSE_DO_READDIRPLUS bit 8192"; fi
      if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
        for key in mountTool mountToolVersion protocol mountpoint; do
          [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || gl_fail "$gl DONE $key differs from READY"
        done
      fi
      if [ -n "$stats_line" ]; then
        [ "$(field_value activeEntries "$stats_line")" = "0" ] || gl_fail "$gl STATS activeEntries != 0"
        [ "$(field_value activeHandles "$stats_line")" = "0" ] || gl_fail "$gl STATS activeHandles != 0"
        if [ "$gl" != "extended-vm-credentials" ]; then
          for key in readdirplus readlink getxattr listxattr statx lseek fsyncdir symlink link mknod setxattr removexattr fallocate copy_file_range; do
            uint_ge "$(field_value "$key" "$stats_line")" 1 || gl_fail "$gl STATS $key < 1"
          done
        fi
      fi
      case "$gl" in
        extended-vm-projection|extended-vm-passthrough)
          if [ "$gl" = "extended-vm-projection" ]; then
            dirs=(/ /ext /data /cred)
            fixture_lines=(
              "ok ${gl}: fixture path=ext/mutable.txt bytes=25 exact=1"
              "ok ${gl}: fixture path=ext/readonly.txt bytes=26 exact=1"
              "ok ${gl}: fixture path=ext/perm-0444.txt bytes=25 exact=1"
              "ok ${gl}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm"
              "ok ${gl}: fixture path=data/backing.bin size=262144 mode=438"
              "ok ${gl}: fixture path=cred/owned.txt bytes=26 mode=420"
              "ok ${gl}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm"
            )
          else
            dirs=(/ /ext /cred /sub)
            fixture_lines=(
              "ok ${gl}: fixture path=ext/mutable.txt bytes=25 exact=1"
              "ok ${gl}: fixture path=ext/readonly.txt bytes=26 exact=1"
              "ok ${gl}: fixture path=ext/perm-0444.txt bytes=25 exact=1"
              "ok ${gl}: fixture path=ext/deny.txt size=27 mode=438 policy=deny-perm"
              "ok ${gl}: fixture path=backing.txt size=262144 mode=438"
              "ok ${gl}: fixture path=cred/owned.txt bytes=26 mode=420"
              "ok ${gl}: fixture path=cred/policy.txt size=27 mode=438 policy=deny-perm"
            )
          fi
          for dir in "${dirs[@]}"; do
            grep -Fqx "ok ${gl}: readdirplus path=${dir} exact=1 attrs=exact" "$runtime_guest_log" || gl_fail "$gl missing readdirplus evidence for $dir"
          done
          for line in "${fixture_lines[@]}"; do
            grep -Fqx -- "$line" "$runtime_guest_log" || gl_fail "$gl missing fixture evidence: $line"
          done
          common_lines=(
            "ok ${gl}: statx path=ext/mutable.txt mask=0x7ff blksize=4096 type=S_IFREG attrs=exact"
            "ok ${gl}: statx path=cred/owned.txt attrs=exact"
            "ok ${gl}: statx path=ext/xe-missing errno=2"
            "ok ${gl}: perm-readonly path=ext/readonly.txt open-write=30 setxattr=30 removexattr=30 bytes=unchanged xattrs=unchanged"
            "ok ${gl}: perm-mode path=ext/perm-0444.txt open-write=13 setxattr=13 removexattr=13 bytes=unchanged xattrs=unchanged"
            "ok ${gl}: perm-policy path=ext/deny.txt open=1 getxattr=1 listxattr=1 setxattr=1 removexattr=1 size=unchanged listing=unchanged"
            "ok ${gl}: perm-dir path=ext/dir-0555 symlink=13 mknod=13 link=13 listing=unchanged"
            "ok ${gl}: refusal-state ext-listing=unchanged dir0555-listing=unchanged bytes=unchanged xattrs=unchanged"
            "ok ${gl}: symlink path=ext/xe-link target=mutable.txt readlink=exact lstat=lnk read=exact einval=1 eloop=1 empty-target-errno=2 kernel-filtered=1 nofollow-statx=lnk"
            "ok ${gl}: hardlink path=ext/xe-hard source=ext/mutable.txt ino=shared nlink=2 bytes=exact write-shared=1 unlink-nlink=1 missing-enoent=1 dir-eperm=1 dir0555-eacces=1"
            "ok ${gl}: mknod path=ext/xe-mknod kind=reg size=0 mode=384 readwrite=1 fifo-eopnotsupp=1 dir0555-eacces=1"
            "ok ${gl}: fsyncdir paths=root,ext ok=1"
            "ok ${gl}: xattr path=ext/xt-xattr set=1 get=1 replace=1 list=1 create-eexist=1 replace-enodata=1 get-missing-enodata=1 size0=1 erange-get=1 erange-list=1 empty-name-errno=34 long-name-errno=34 long255=ok remove=1 remove-missing-enodata=1"
            "ok ${gl}: xattr-link path=ext/xt-xshare shared=1 replace=1 remove=1"
            "ok ${gl}: fallocate path=ext/xt-falloc.bin allocate=1 keep-size=1 punch-hole=1 zero-length-errno=22 kernel-filtered=1 unsupported-errno=95 size=4096 exact=1"
            "ok ${gl}: copy-file-range exact=8 offset=6 zero=0 flags-errno=22 dest-readonly=30 dest-mode=13 src-unchanged=1 dest-bytes=exact"
            "ok ${gl}: lseek path=ext/xt-lseek.bin data=0 hole=10 set=3 cur=5 end=6 end-neg=6 data-at-end=61 exact=1"
          )
          for line in "${common_lines[@]}"; do
            grep -Fqx -- "$line" "$runtime_guest_log" || gl_fail "$gl missing evidence: $line"
          done
          ;;
        extended-vm-credentials)
          cred_lines=(
            "ok ${gl}: cred-owner user=uid1000/gid100 role=owner read=ok write=ok bytes=23 remote=exact cache=exact xattr-set=1 xattr-get=1 xattr-list=1"
            "ok ${gl}: cred-policy user=uid1000/gid100 path=cred/policy.txt open-errno=1 setxattr-errno=1 getxattr-errno=1 listxattr-errno=1 removexattr-errno=1 unchanged=1"
            "ok ${gl}: cred-owner-namespace user=uid1000/gid100 symlink=ok mknod=ok hardlink=ok fallocate=ok copy-destination=ok cleanup=1"
            "ok ${gl}: cred-group user=uid2000/gid100 role=group read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1"
            "ok ${gl}: cred-other user=uid3001/gid3001 role=other read=ok getxattr=ok setxattr-errno=13 removexattr-errno=13 open-write-errno=13 fallocate-errno=13 copy-destination-errno=13 namespace-eacces=1"
            "ok ${gl}: cred-denied state=unchanged bytes=unchanged xattrs=unchanged remote=unchanged cache=unchanged"
            "ok ${gl}: cred-owner-xattr-remove user=uid1000/gid100 remove=1 get-missing-errno=61"
          )
          for line in "${cred_lines[@]}"; do
            grep -Fqx -- "$line" "$runtime_guest_log" || gl_fail "$gl missing credential evidence: $line"
          done
          if [ -n "$stats_line" ]; then
            for key in openHandles activeEntries activeHandles releaseFailures closeFailures readsBacking registerFailures opensBacking opensBackingWritable; do
              uint_eq "$(field_value "$key" "$stats_line")" 0 || gl_fail "$gl STATS $key != 0"
            done
            uint_ge "$(field_value permissionRefusals "$stats_line")" 1 || gl_fail "$gl STATS permissionRefusals < 1"
            uint_ge "$(field_value deniedOpens "$stats_line")" 1 || gl_fail "$gl STATS deniedOpens < 1"
            for key in getxattr listxattr setxattr removexattr symlink link mknod fallocate copy_file_range opensVirtual writeThroughs releases; do
              uint_ge "$(field_value "$key" "$stats_line")" 1 || gl_fail "$gl STATS $key < 1"
            done
          fi
          ;;
      esac
    done
    if [ "$guest_lifecycle_ok" -eq 1 ]; then
      ok "runtime-guest-session-lifecycle"
    else
      bad "runtime-guest-session-lifecycle" "$guest_lifecycle_detail"
    fi

    guest_markers_ok=1
    guest_markers_detail=""
    for pattern in \
      '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' \
      '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' \
      '^GUEST-DEVICE /dev/fuse char=1$' \
      '^GUEST-MODULE fuse loaded=1$' \
      '^GUEST-PREFLIGHT server-usage-rc=2$' \
      '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*ld-linux-x86-64\.so\.2$' \
      '^GUEST-PASS extended-vm$' \
      '^GUEST-EXIT rc=0 status=0$'; do
      count="$(grep -Ec -- "$pattern" "$runtime_guest_log" 2>/dev/null || true)"
      if [ "$count" != "1" ]; then
        guest_markers_ok=0
        [ -z "$guest_markers_detail" ] && guest_markers_detail="marker count $count for $pattern"
      fi
    done
    if [ "$guest_markers_ok" -eq 1 ]; then
      ok "runtime-guest-markers-status-zero"
    else
      bad "runtime-guest-markers-status-zero" "$guest_markers_detail"
    fi

    guest_priv_ok=1
    guest_priv_detail=""
    gp_fail() {
      guest_priv_ok=0
      if [ -z "$guest_priv_detail" ]; then guest_priv_detail="$*"; fi
    }
    grep -Fqx 'ok extended-vm-projection: backing-read-open path=data/backing.bin mode=privileged bytes=262144 exact=1 blocked-lines=0 cache=exact remote=exact' "$runtime_guest_log" || gp_fail "privileged VM projection backing-read-open evidence missing"
    grep -Fqx 'ok extended-vm-passthrough: backing-write-open path=backing.txt mode=privileged patch=12 host-exact=1 mounted-exact=1' "$runtime_guest_log" || gp_fail "privileged VM passthrough backing-write-open evidence missing"
    grep -Fqx 'ok extended-vm-passthrough: backing-write-final pattern=b host-exact=1 mounted-exact=1' "$runtime_guest_log" || gp_fail "privileged VM passthrough backing-write-final evidence missing"
    if grep -Eq '^ok extended-vm-(projection|passthrough): blocker ' "$runtime_guest_log" 2>/dev/null; then gp_fail "privileged VM session emitted blocker evidence"; fi
    if grep -Eq 'mode=blocked' "$runtime_guest_log" 2>/dev/null; then gp_fail "privileged VM log contains blocked backing evidence"; fi
    if [ "$guest_priv_ok" -eq 1 ]; then
      ok "runtime-guest-privileged-kernel-evidence"
    else
      bad "runtime-guest-privileged-kernel-evidence" "$guest_priv_detail"
    fi

    guest_stats_ok=1
    guest_stats_detail=""
    gs_fail() {
      guest_stats_ok=0
      if [ -z "$guest_stats_detail" ]; then guest_stats_detail="$*"; fi
    }
    gp_stats="$(grep -m1 '^ok extended-vm-projection: STATS ' "$runtime_guest_log" 2>/dev/null || true)"
    gpt_stats="$(grep -m1 '^ok extended-vm-passthrough: STATS ' "$runtime_guest_log" 2>/dev/null || true)"
    gc_stats="$(grep -m1 '^ok extended-vm-credentials: STATS ' "$runtime_guest_log" 2>/dev/null || true)"
    if [ -n "$gp_stats" ]; then
      uint_ge "$(field_value opensBacking "$gp_stats")" 1 || gs_fail "VM projection opensBacking < 1"
      uint_ge "$(field_value kernelOpens "$gp_stats")" 1 || gs_fail "VM projection kernelOpens < 1"
      uint_equal_fields "$(field_value kernelCloses "$gp_stats")" "$(field_value kernelOpens "$gp_stats")" || gs_fail "VM projection kernelCloses != kernelOpens"
      uint_eq "$(field_value registerFailures "$gp_stats")" 0 || gs_fail "VM projection registerFailures != 0"
      uint_eq "$(field_value readsBacking "$gp_stats")" 0 || gs_fail "VM projection readsBacking != 0"
    else
      gs_fail "VM projection STATS line missing"
    fi
    if [ -n "$gpt_stats" ]; then
      uint_ge "$(field_value opensBacking "$gpt_stats")" 1 || gs_fail "VM passthrough opensBacking < 1"
      uint_ge "$(field_value opensBackingWritable "$gpt_stats")" 1 || gs_fail "VM passthrough opensBackingWritable < 1"
      uint_ge "$(field_value kernelOpens "$gpt_stats")" 1 || gs_fail "VM passthrough kernelOpens < 1"
      uint_equal_fields "$(field_value kernelCloses "$gpt_stats")" "$(field_value kernelOpens "$gpt_stats")" || gs_fail "VM passthrough kernelCloses != kernelOpens"
      uint_eq "$(field_value registerFailures "$gpt_stats")" 0 || gs_fail "VM passthrough registerFailures != 0"
      uint_eq "$(field_value readsBacking "$gpt_stats")" 0 || gs_fail "VM passthrough readsBacking != 0"
      uint_eq "$(field_value backingWriteRefusals "$gpt_stats")" 0 || gs_fail "VM passthrough backingWriteRefusals != 0"
    else
      gs_fail "VM passthrough STATS line missing"
    fi
    if [ -n "$gc_stats" ]; then
      uint_eq "$(field_value opensBacking "$gc_stats")" 0 || gs_fail "VM credentials opensBacking != 0"
      uint_eq "$(field_value opensBackingWritable "$gc_stats")" 0 || gs_fail "VM credentials opensBackingWritable != 0"
      uint_eq "$(field_value registerFailures "$gc_stats")" 0 || gs_fail "VM credentials registerFailures != 0"
      uint_eq "$(field_value readsBacking "$gc_stats")" 0 || gs_fail "VM credentials readsBacking != 0"
      uint_ge "$(field_value permissionRefusals "$gc_stats")" 1 || gs_fail "VM credentials permissionRefusals < 1"
      uint_ge "$(field_value deniedOpens "$gc_stats")" 1 || gs_fail "VM credentials deniedOpens < 1"
      uint_eq "$(field_value activeEntries "$gc_stats")" 0 || gs_fail "VM credentials activeEntries != 0"
      uint_eq "$(field_value activeHandles "$gc_stats")" 0 || gs_fail "VM credentials activeHandles != 0"
    else
      gs_fail "VM credentials STATS line missing"
    fi
    if [ "$guest_stats_ok" -eq 1 ]; then
      ok "runtime-guest-privileged-stats"
    else
      bad "runtime-guest-privileged-stats" "$guest_stats_detail"
    fi

    if grep -Eq '^FAIL |^ERROR |^ERROR-DETAIL |^BLOCKED ' "$runtime_guest_log" 2>/dev/null \
       || grep -Eiq '(^|[[:space:]])skip([[:space:]]|$)' "$runtime_guest_log" 2>/dev/null; then
      bad "runtime-guest-no-failure-or-silent-exit-lines" "guest log contains failure, raw BLOCKED/ERROR, or silent-exit lines"
    else
      ok "runtime-guest-no-failure-or-silent-exit-lines"
    fi
  else
    bad "runtime-guest-log-present" "guest evidence log missing or empty: ${runtime_guest_log:-<empty>}"
  fi

  reports_ok=1
  reports_detail=""
  reports_fail() {
    reports_ok=0
    if [ -z "$reports_detail" ]; then reports_detail="$*"; fi
  }
  host_report_count=0
  host_projection_report_count=0
  host_passthrough_report_count=0
  guest_report_count=0
  guest_projection_report_count=0
  guest_passthrough_report_count=0
  guest_credentials_report_count=0
  privileged_guest_reports=0
  blocked_host_reports=0
  privileged_host_reports=0
  host_projection_report_mode=""
  host_passthrough_report_mode=""
  for report in "${runtime_reports[@]}"; do
    if [ ! -f "$report" ] || [ ! -s "$report" ]; then
      reports_fail "missing or empty report: $report"
      continue
    fi
    ready_line="$(grep -m1 '^READY ' "$report" 2>/dev/null || true)"
    stats_line="$(grep -m1 '^STATS ' "$report" 2>/dev/null || true)"
    done_line="$(grep -m1 '^DONE ' "$report" 2>/dev/null || true)"
    ready_count="$(grep -c '^READY ' "$report" 2>/dev/null || true)"
    stats_count="$(grep -c '^STATS ' "$report" 2>/dev/null || true)"
    done_count="$(grep -c '^DONE ' "$report" 2>/dev/null || true)"
    [ "$ready_count" = "1" ] && [ "$stats_count" = "1" ] && [ "$done_count" = "1" ] || reports_fail "report $report READY/STATS/DONE counts $ready_count/$stats_count/$done_count"
    printf '%s\n' "$ready_line" | grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=[^ ]+$' || reports_fail "report $report READY line malformed"
    printf '%s\n' "$stats_line" | grep -Eq '^STATS pid=[0-9]+ ' || reports_fail "report $report STATS line malformed"
    printf '%s\n' "$done_line" | grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=[^ ]+$' || reports_fail "report $report DONE line malformed"
    if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
      for key in mountTool mountToolVersion protocol mountpoint; do
        [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || reports_fail "report $report DONE $key differs from READY"
      done
    fi
    flags2="$(field_value flags2 "$ready_line")"
    if [[ "$flags2" =~ ^[0-9]+$ ]] && (( (10#$flags2 & 32) != 0 )); then :; else reports_fail "report $report flags2 lacks passthrough bit 32"; fi
    if [ -n "$stats_line" ]; then
      uint_eq "$(field_value activeEntries "$stats_line")" 0 || reports_fail "report $report activeEntries != 0"
      uint_eq "$(field_value activeHandles "$stats_line")" 0 || reports_fail "report $report activeHandles != 0"
      uint_eq "$(field_value readsBacking "$stats_line")" 0 || reports_fail "report $report readsBacking != 0"
      uint_equal_fields "$(field_value kernelCloses "$stats_line")" "$(field_value kernelOpens "$stats_line")" || reports_fail "report $report kernelCloses != kernelOpens"
    fi
    if grep -Eq '^(ERROR|ERROR-DETAIL|FAIL) ' "$report" 2>/dev/null; then
      reports_fail "report $report contains ERROR/ERROR-DETAIL/FAIL"
    fi
    mountpoint="$(field_value mountpoint "$ready_line")"
    blocked_count="$(grep -c '^BLOCKED ' "$report" 2>/dev/null || true)"
    case "$mountpoint" in
      *leanin-fuse-extended-mounted-host.*)
        host_report_count=$((host_report_count + 1))
        is_pt=0
        printf '%s\n' "$stats_line" | grep -q ' writeRequests=' && is_pt=1
        if [ "$is_pt" -eq 1 ]; then
          host_passthrough_report_count=$((host_passthrough_report_count + 1))
          host_passthrough_report_mode="$([ "$blocked_count" = "0" ] && printf 'privileged' || printf 'blocked')"
        else
          host_projection_report_count=$((host_projection_report_count + 1))
          host_projection_report_mode="$([ "$blocked_count" = "0" ] && printf 'privileged' || printf 'blocked')"
        fi
        if [ "$blocked_count" = "0" ]; then
          privileged_host_reports=$((privileged_host_reports + 1))
          uint_eq "$(field_value registerFailures "$stats_line")" 0 || reports_fail "privileged host report $report registerFailures != 0"
          uint_eq "$(field_value adapterRegisterFailures "$stats_line")" 0 || reports_fail "privileged host report $report adapterRegisterFailures != 0"
          uint_ge "$(field_value opensBacking "$stats_line")" 1 || reports_fail "privileged host report $report opensBacking < 1"
          uint_ge "$(field_value kernelOpens "$stats_line")" 1 || reports_fail "privileged host report $report kernelOpens < 1"
          uint_equal_fields "$(field_value kernelCloses "$stats_line")" "$(field_value kernelOpens "$stats_line")" || reports_fail "privileged host report $report kernelCloses != kernelOpens"
          if [ "$is_pt" -eq 1 ]; then
            uint_ge "$(field_value opensBackingWritable "$stats_line")" 1 || reports_fail "privileged host passthrough report $report opensBackingWritable < 1"
          fi
        elif [ "$blocked_count" = "1" ]; then
          blocked_host_reports=$((blocked_host_reports + 1))
          blocked_line="$(grep -m1 '^BLOCKED ' "$report" 2>/dev/null || true)"
          ready_protocol="$(field_value protocol "$ready_line")"
          if [[ "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]]; then
            [ "${BASH_REMATCH[1]}" = "$ready_protocol" ] || reports_fail "report $report BLOCKED protocol differs from READY"
            [ "${BASH_REMATCH[2]}" = "$mountpoint" ] || reports_fail "report $report BLOCKED mountpoint differs from READY"
          else
            reports_fail "report $report BLOCKED line does not match exact shape"
          fi
          uint_ge "$(field_value registerFailures "$stats_line")" 1 || reports_fail "blocked host report $report registerFailures < 1"
          uint_ge "$(field_value adapterRegisterFailures "$stats_line")" 1 || reports_fail "blocked host report $report adapterRegisterFailures < 1"
          uint_eq "$(field_value opensBacking "$stats_line")" 0 || reports_fail "blocked host report $report opensBacking != 0"
          uint_eq "$(field_value opensBackingWritable "$stats_line")" 0 || reports_fail "blocked host report $report opensBackingWritable != 0"
          uint_eq "$(field_value kernelOpens "$stats_line")" 0 || reports_fail "blocked host report $report kernelOpens != 0"
          uint_eq "$(field_value kernelCloses "$stats_line")" 0 || reports_fail "blocked host report $report kernelCloses != 0"
        else
          reports_fail "host report $report has $blocked_count BLOCKED lines"
        fi
        ;;
      /tmp/wm/*)
        guest_report_count=$((guest_report_count + 1))
        if [ "$blocked_count" != "0" ]; then
          reports_fail "guest report $report has $blocked_count BLOCKED lines"
        else
          privileged_guest_reports=$((privileged_guest_reports + 1))
        fi
        case "$mountpoint" in
          */credentials/mnt)
            guest_credentials_report_count=$((guest_credentials_report_count + 1))
            uint_eq "$(field_value opensBacking "$stats_line")" 0 || reports_fail "guest credentials report $report opensBacking != 0"
            uint_eq "$(field_value opensBackingWritable "$stats_line")" 0 || reports_fail "guest credentials report $report opensBackingWritable != 0"
            uint_eq "$(field_value kernelOpens "$stats_line")" 0 || reports_fail "guest credentials report $report kernelOpens != 0"
            uint_eq "$(field_value kernelCloses "$stats_line")" 0 || reports_fail "guest credentials report $report kernelCloses != 0"
            uint_eq "$(field_value registerFailures "$stats_line")" 0 || reports_fail "guest credentials report $report registerFailures != 0"
            uint_ge "$(field_value permissionRefusals "$stats_line")" 1 || reports_fail "guest credentials report $report permissionRefusals < 1"
            uint_ge "$(field_value deniedOpens "$stats_line")" 1 || reports_fail "guest credentials report $report deniedOpens < 1"
            ;;
          */projection/mnt)
            guest_projection_report_count=$((guest_projection_report_count + 1))
            uint_ge "$(field_value opensBacking "$stats_line")" 1 || reports_fail "guest projection report $report opensBacking < 1"
            uint_ge "$(field_value kernelOpens "$stats_line")" 1 || reports_fail "guest projection report $report kernelOpens < 1"
            uint_equal_fields "$(field_value kernelCloses "$stats_line")" "$(field_value kernelOpens "$stats_line")" || reports_fail "guest projection report $report kernelCloses != kernelOpens"
            uint_eq "$(field_value registerFailures "$stats_line")" 0 || reports_fail "guest projection report $report registerFailures != 0"
            ;;
          */passthrough/mnt)
            guest_passthrough_report_count=$((guest_passthrough_report_count + 1))
            uint_ge "$(field_value opensBacking "$stats_line")" 1 || reports_fail "guest passthrough report $report opensBacking < 1"
            uint_ge "$(field_value opensBackingWritable "$stats_line")" 1 || reports_fail "guest passthrough report $report opensBackingWritable < 1"
            uint_ge "$(field_value kernelOpens "$stats_line")" 1 || reports_fail "guest passthrough report $report kernelOpens < 1"
            uint_equal_fields "$(field_value kernelCloses "$stats_line")" "$(field_value kernelOpens "$stats_line")" || reports_fail "guest passthrough report $report kernelCloses != kernelOpens"
            uint_eq "$(field_value registerFailures "$stats_line")" 0 || reports_fail "guest passthrough report $report registerFailures != 0"
            uint_eq "$(field_value backingWriteRefusals "$stats_line")" 0 || reports_fail "guest passthrough report $report backingWriteRefusals != 0"
            ;;
          *)
            reports_fail "unexpected guest report mountpoint: $mountpoint"
            ;;
        esac
        ;;
      *)
        reports_fail "unexpected report mountpoint: $mountpoint"
        ;;
    esac
  done
  if [ -n "$host_proj_mode" ] && [ "$host_projection_report_mode" != "$host_proj_mode" ]; then
    reports_fail "host projection report mode '$host_projection_report_mode' != host log mode '$host_proj_mode'"
  fi
  if [ -n "$host_pt_mode" ] && [ "$host_passthrough_report_mode" != "$host_pt_mode" ]; then
    reports_fail "host passthrough report mode '$host_passthrough_report_mode' != host log mode '$host_pt_mode'"
  fi
  if [ "$reports_ok" -eq 1 ] \
     && [ "$host_report_count" = "2" ] \
     && [ "$host_projection_report_count" = "1" ] \
     && [ "$host_passthrough_report_count" = "1" ] \
     && [ "$guest_report_count" = "3" ] \
     && [ "$guest_projection_report_count" = "1" ] \
     && [ "$guest_passthrough_report_count" = "1" ] \
     && [ "$guest_credentials_report_count" = "1" ] \
     && [ "$privileged_guest_reports" = "3" ]; then
    ok "runtime-reports-clean-and-exact-blocked"
  else
    bad "runtime-reports-clean-and-exact-blocked" "report validation failed: ok=$reports_ok host_reports=$host_report_count/$host_projection_report_count/$host_passthrough_report_count guest_reports=$guest_report_count/$guest_projection_report_count/$guest_passthrough_report_count/$guest_credentials_report_count privileged_guest=$privileged_guest_reports blocked_host=$blocked_host_reports privileged_host=$privileged_host_reports detail=${reports_detail:-none}"
  fi
  if [ "${#runtime_reports[@]}" -ge 1 ]; then
    ok "runtime-reports-supplied"
  else
    bad "runtime-reports-supplied" "no server reports supplied"
  fi
fi

# --- 11. read-only invariant ----------------------------------------------------------
status_after="$(git -C "$root" status --porcelain=v1 -uall 2>&1 || true)"
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
   && [ "$status_before" = "$status_after" ]; then
  ok "readonly-git-status-unchanged"
else
  bad "readonly-git-status-unchanged" "git status changed during audit"
fi
bytecode_hits="$(find "$pkg" -path '*/.lake' -prune -o \( -name '__pycache__' -o -name '*.pyc' \) -print 2>/dev/null | head -n 10 | tr '\n' ' ')"
if [ -z "$bytecode_hits" ]; then
  ok "no-bytecode-under-owned-tree"
else
  bad "no-bytecode-under-owned-tree" "python bytecode present: $bytecode_hits"
fi

total=$((pass + fail))
if [ "$fail" -eq 0 ]; then
  echo "ok SCOPE ($total checks)"
  exit 0
fi
echo "FAIL SCOPE ($total checks, $fail failed)"
exit 1
