#!/usr/bin/env bash
# Read-only scope and evidence audit for the mounted writable-projection suite.
#
# Usage:
#   bash tests/writable-mounted/scope_audit.sh
#       static checks relative to the base revision: owned-path confinement, unchanged
#       non-owned surfaces, package requirements and pins, VM nixpkgs pin, forbidden server
#       thread/executor/carrier/process tokens with detector controls, required composition
#       calls, no userspace backing fallback, runner/VM/metrics/audit wiring, explicit-failure
#       anchors, and read-only behavior.
#   bash tests/writable-mounted/scope_audit.sh --runtime <host-log> <guest-log> <report>...
#       static checks plus runtime checks over the current run's host log, guest log, and
#       server reports: packet/metric schema and arithmetic, exact unprivileged BLOCKED line,
#       privileged VM kernel read/write evidence, clean unmount, and absence of failure lines.
#
# The script performs no repository writes; temporary files live outside the repository and are
# removed on every exit path. It uses bash, git, grep, sed, awk, and coreutils only.
set -u

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${LEANIN_FUSE_WORKTREE:-$(cd "$script_dir/../.." && pwd)}"
base="6f29202a51a36c50854e838c79f494f60e66fe84"
base_spec="${base}^{commit}"
owned_prefix="tests/writable-mounted/"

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
  echo "usage: tests/writable-mounted/scope_audit.sh [--runtime <host-log> <guest-log> <report>...]" >&2
  exit 2
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/leanin-fuse-writable-mounted-audit.XXXXXX")" || {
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
field_value() {
  local key="$1" line="$2"
  printf '%s\n' "$line" | tr ' ' '\n' | sed -n "s/^${key}=//p" | head -n1
}
is_owned_path() {
  case "$1" in
    "$owned_prefix"*) return 0 ;;
    ROADMAP.md|README.md|AGENTS.md) return 0 ;;
    Fuse.lean|Fuse/*) return 0 ;;
    packages/leanin-fuse/*) return 0 ;;
    packages/leanin-fuse-device/LeanInFuseDevice.lean|\
    packages/leanin-fuse-device/LeanInFuseDevice/*) return 0 ;;
    packages/leanin-fuse-device/README.md|packages/leanin-fuse-device/c/*|\
    packages/leanin-fuse-device/tests/*|packages/leanin-fuse-device/lakefile.lean|\
    packages/leanin-fuse-device/lake-manifest.json) return 0 ;;
    examples/cached-projection/*|examples/writable-projection/*) return 0 ;;
    examples/dynamic-projection/DynamicProjection/Projector.lean|\
    examples/dynamic-projection/DynamicProjection/Server.lean|\
    examples/dynamic-projection/README.md|\
    examples/dynamic-projection/lakefile.lean|\
    examples/dynamic-projection/lake-manifest.json) return 0 ;;
    tests/FuseCheck.lean|tests/FuseSessionCheck.lean|tests/FuseProjectionCheck.lean|\
    tests/FuseMemCheck.lean|tests/FuseDynamicCheck.lean|\
    tests/FuseNotificationCheck.lean) return 0 ;;
    tests/abi/*|tests/session.contract.md|tests/wire.contract.md|\
    tests/mem.contract.md|tests/write-model.contract.md) return 0 ;;
    tests/device/*|tests/example/*|tests/passthrough/*|tests/mounted/*|\
    tests/writable-example/*|tests/writable-mounted/*|tests/dynamic-example/*) return 0 ;;
    tests/dynamic/*|tests/integration/*|tests/integration.contract.md) return 0 ;;
    tests/dynamic.contract.md|tests/projection.contract.md|tests/extended-mounted/*) return 0 ;;
    *) return 1 ;;
  esac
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

if [ "$base_ok" -eq 1 ]; then
  changed_file="$tmp/changed-paths.txt"
  {
    git -C "$root" diff --name-only "$base" -- 2>/dev/null
    git -C "$root" ls-files --others --exclude-standard 2>/dev/null
  } | sed '/^$/d' | sort -u > "$changed_file"
  outside=""
  changed_count=0
  while IFS= read -r path; do
    [ -z "$path" ] && continue
    changed_count=$((changed_count + 1))
    if ! is_owned_path "$path"; then
      outside="${outside}${outside:+ }${path}"
    fi
  done < "$changed_file"
  if [ -z "$outside" ] && [ "$changed_count" -ge 1 ]; then
    ok "scope-path-confinement changed=$changed_count"
  elif [ -n "$outside" ]; then
    bad "scope-path-confinement" "changed/untracked paths outside ${owned_prefix}: $outside"
  else
    bad "scope-path-confinement" "no changed or untracked paths found under ${owned_prefix}"
  fi
else
  bad "scope-path-confinement" "base revision unavailable"
fi

# --- 2. unchanged non-owned surfaces ---------------------------------------------------
non_owned_paths=(
  Fuse Fuse.lean LICENSE NOTICE README.md AGENTS.md ROADMAP.md .gitignore
  flake.nix flake.lock lakefile.lean lake-manifest.json lean-toolchain
  packages examples tests
)
own_excludes=(
  ':(exclude)ROADMAP.md' ':(exclude)README.md' ':(exclude)AGENTS.md'
  ':(exclude)Fuse'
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
  ':(exclude)tests/writable-mounted'
  ':(exclude)tests/device' ':(exclude)tests/example' ':(exclude)tests/passthrough'
  ':(exclude)tests/mounted' ':(exclude)tests/writable-example'
  ':(exclude)tests/dynamic-example'
  ':(exclude)tests/dynamic'
  ':(exclude)tests/dynamic.contract.md'
  ':(exclude)tests/projection.contract.md'
  ':(exclude)tests/extended-mounted'
  ':(exclude)tests/integration.contract.md'
  ':(exclude)tests/integration'
  ':(exclude)tests/FuseCheck.lean' ':(exclude)tests/FuseSessionCheck.lean'
  ':(exclude)tests/FuseProjectionCheck.lean' ':(exclude)tests/FuseMemCheck.lean'
  ':(exclude)tests/FuseDynamicCheck.lean' ':(exclude)tests/FuseNotificationCheck.lean'
  ':(exclude)tests/abi'
  ':(exclude)tests/session.contract.md' ':(exclude)tests/wire.contract.md'
  ':(exclude)tests/mem.contract.md' ':(exclude)tests/write-model.contract.md'
)
if [ "$base_ok" -eq 1 ]; then
  if git -C "$root" diff --exit-code "$base" -- "${non_owned_paths[@]}" \
      "${own_excludes[@]}" >/dev/null 2>&1; then
    ok "non-owned-surfaces-unchanged"
  else
    changed_non_owned="$(git -C "$root" diff --name-only "$base" -- "${non_owned_paths[@]}" \
      "${own_excludes[@]}" 2>/dev/null | head -n 10 | tr '\n' ' ')"
    bad "non-owned-surfaces-unchanged" "changed non-owned path(s): $changed_non_owned"
  fi
  if [ -z "$changed_file" ]; then
    bad "non-owned-untracked-absent" "changed path list unavailable"
  else
    bad_count=0
    while IFS= read -r path; do
      [ -z "$path" ] && continue
      if ! is_owned_path "$path"; then
        bad_count=$((bad_count + 1))
      fi
    done < "$changed_file"
    if [ "$bad_count" -eq 0 ]; then
      ok "non-owned-untracked-absent"
    else
      bad "non-owned-untracked-absent" "untracked paths outside ${owned_prefix} are present"
    fi
  fi
else
  bad "non-owned-surfaces-unchanged" "base revision unavailable"
  bad "non-owned-untracked-absent" "base revision unavailable"
fi

# --- 3. package requirements and pins --------------------------------------------------
pkg="$root/tests/writable-mounted"
lakefile="$pkg/lakefile.lean"
manifest="$pkg/lake-manifest.json"
pkg_toolchain="$pkg/lean-toolchain"
root_toolchain="$root/lean-toolchain"

package_ok=1
if [ ! -f "$lakefile" ] || [ ! -f "$manifest" ] || [ ! -f "$pkg_toolchain" ]; then
  package_ok=0
  bad "package-files-present" "missing lakefile.lean, lake-manifest.json, or lean-toolchain"
else
  ok "package-files-present"
  detail=""
  for line in \
    'require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.2"' \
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
      'require leanin from git "https://github.com/scidonia/leanin" @ "v0.34.2"'|\
      'require fuse from "../.."'|\
      'require «leanin-fuse» from "../../packages/leanin-fuse"'|\
      'require «writable-projection» from "../../examples/writable-projection"'|\
      'require «leanin-fuse-device» from "../../packages/leanin-fuse-device"') ;;
      *) detail="${detail}${detail:+; }unexpected require: $line" ;;
    esac
  done <<< "$(grep '^require ' "$lakefile" 2>/dev/null || true)"
  grep -qF 'package «writable-mounted»' "$lakefile" || detail="${detail}${detail:+; }missing package name"
  grep -qF 'precompileImports := true' "$lakefile" || detail="${detail}${detail:+; }missing precompileImports := true"
  grep -qF 'lean_exe «leanin-fuse-writable-mounted»' "$lakefile" || detail="${detail}${detail:+; }missing server executable target"
  grep -qF 'root := `ServerMain' "$lakefile" || detail="${detail}${detail:+; }missing server root module"
  if grep -qxF 'leanprover/lean4:v4.35.0' "$pkg_toolchain" \
     && grep -qxF 'leanprover/lean4:v4.35.0' "$root_toolchain"; then
    ok "lean-toolchain-pin-v4.35.0"
  else
    bad "lean-toolchain-pin-v4.35.0" "nested or root lean-toolchain is not leanprover/lean4:v4.35.0"
  fi
  for check in \
    '"name": "«writable-mounted»"' \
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
    '"inputRev": "v0.34.2"' \
    '"rev": "10af664b9d93b25d63bb23b7f5d16472c01a5964"'; do
    grep -qF -- "$check" "$manifest" || detail="${detail}${detail:+; }manifest missing $check"
  done
  if [ -z "$detail" ]; then
    ok "package-requirements-and-pins"
  else
    bad "package-requirements-and-pins" "$detail"
  fi
fi

# --- 4. VM nixpkgs pin ----------------------------------------------------------------
vm_flake="$pkg/vm/flake.nix"
vm_lock="$pkg/vm/flake.lock"
vm_pin="151fa4e8ddfdd8dd25d945ad94ed54a13de9f6e4"
if [ -f "$vm_flake" ] && [ -f "$vm_lock" ] \
   && grep -qF "github:NixOS/nixpkgs/$vm_pin" "$vm_flake" \
   && grep -qF "\"rev\": \"$vm_pin\"" "$vm_lock"; then
  ok "vm-nixpkgs-pin"
else
  bad "vm-nixpkgs-pin" "VM flake or lock does not pin nixpkgs $vm_pin"
fi

# --- 5. forbidden server mechanisms with detector controls ----------------------------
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

projection_server="$pkg/WritableMounted/ProjectionServer.lean"
passthrough_server="$pkg/WritableMounted/PassthroughServer.lean"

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
def open := Shim.openWritable backingPath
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
handler="$pkg/WritableMounted/ProjectionHandler.lean"
platform="$pkg/WritableMounted/Platform.lean"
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
  if printf '%s\n' "$branch" | grep -Eq 'readFile|readBinFile|openReadOnly|cachePath|readFileMaybe|IO\.FS|handleRequestAsync'; then
    return 1
  fi
  return 0
}
if [ -f "$handler" ] && backing_branch_ok "$handler"; then
  ok "handler-backing-read-refusal-no-userspace-fallback"
else
  bad "handler-backing-read-refusal-no-userspace-fallback" "ProjectionHandler .read backing branch lacks ENOSYS refusal or reads bytes in userspace"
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

open_readonly_platform=""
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

# --- 8. metrics, runner, VM, and audit wiring -----------------------------------------
client_driver="$pkg/client_driver.py"
host_suite="$pkg/host_suite.sh"
guest_test="$pkg/vm/guest_test.sh"
runsh="$pkg/run.sh"
self="$pkg/scope_audit.sh"

metrics_wiring_ok=1
for token in 'time.monotonic_ns()' 'METRIC' 'projection-userspace' 'passthrough-virtual' \
             'kernel-passthrough' 'minNs' 'p50Ns' 'p95Ns' 'p99Ns' 'maxNs' 'rateMiBps' ':.3f'; do
  grep -qF -- "$token" "$client_driver" || metrics_wiring_ok=0
done
if [ "$metrics_wiring_ok" -eq 1 ]; then
  ok "metrics-emission-wiring"
else
  bad "metrics-emission-wiring" "client_driver.py lacks required monotonic_ns METRIC schema anchors"
fi
if grep -qF 'METRIC mountTool=fusermount3' "$host_suite" \
   && grep -qF 'projection-userspace' "$host_suite" \
   && grep -qF 'passthrough-virtual' "$host_suite" \
   && grep -qF 'kernel-passthrough' "$host_suite" \
   && grep -qF 'METRIC mountTool=fusermount3' "$runsh" \
   && grep -qF 'scope=projection-userspace' "$runsh" \
   && grep -qF 'scope=passthrough-virtual' "$runsh" \
   && grep -qF 'scope=kernel-passthrough' "$runsh" \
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
   && grep -qF 'ok tests/writable-mounted/run.sh' "$runsh" \
   && grep -qF 'run_step "privileged VM passthrough" vm_suite' "$runsh" \
   && grep -qF 'run_step "host passthrough evidence" host_passthrough_evidence' "$runsh"; then
  ok "runner-audit-wiring"
else
  bad "runner-audit-wiring" "run.sh lacks host/VM build/run/audit step wiring"
fi
if grep -qF 'CONFIG_FUSE_PASSTHROUGH=y' "$guest_test" \
   && grep -qF -- '--mode projection' "$guest_test" \
   && grep -qF -- '--phase all' "$guest_test" \
   && grep -qF -- '--phase credentials' "$guest_test" \
   && grep -qF 'GUEST-PASS writable-vm' "$guest_test" \
   && grep -qF 'poweroff' "$guest_test" \
   && grep -qF 'status_file' "$guest_test"; then
  ok "guest-runner-wiring"
else
  bad "guest-runner-wiring" "vm/guest_test.sh lacks kernel/device/mode/status wiring"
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
if [ -f "$self" ] \
   && grep -qF 'mode="runtime"' "$self" \
   && grep -qF 'runtime_reports' "$self" \
   && grep -qF 'metrics.awk' "$self"; then
  ok "scope-audit-runtime-wiring"
else
  bad "scope-audit-runtime-wiring" "scope_audit.sh lacks runtime mode or metrics validator wiring"
fi

# --- 9. explicit failure, no silent-exit dialect, no external lock --------------------
runner_scripts=("$runsh" "$host_suite" "$guest_test" "$client_driver" "$self")
lock_word="flo""ck"
lock_re="\\b${lock_word}\\b"
printf '%s\n' "$lock_word /tmp/lock" > "$tmp/lock-control.txt"
if [ -n "$(scan_hits "$lock_re" "$tmp/lock-control.txt")" ]; then
  ok "external-lock-detector-positive-control"
else
  bad "external-lock-detector-positive-control" "lock detector missed control token"
fi
lock_hits="$(scan_hits "$lock_re" "${runner_scripts[@]}" "$vm_flake")"
if [ -z "$lock_hits" ]; then
  ok "no-external-lock-token-in-owned-runners"
else
  bad "no-external-lock-token-in-owned-runners" "$(first_hits "$lock_hits")"
fi
heavy_lock_re="maren""-heavy-build\\.lock"
printf 'lock=%s\n' "maren""-heavy-build.lock" > "$tmp/heavy-lock-control.txt"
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
grep -q 'result_status=1' "$guest_test" || failure_anchors_ok=0
grep -q 'exit 1' "$self" || failure_anchors_ok=0
if [ "$failure_anchors_ok" -eq 1 ]; then
  ok "explicit-nonzero-failure-anchors"
else
  bad "explicit-nonzero-failure-anchors" "runner scripts lack explicit nonzero FAIL exit anchors"
fi

if [ -f "$pkg/README.md" ] && [ -s "$pkg/README.md" ] \
   && grep -qF 'scope_audit.sh' "$pkg/README.md" \
   && grep -qF 'METRIC' "$pkg/README.md" \
   && grep -qF 'vm/guest_test.sh' "$pkg/README.md" \
   && grep -qF 'kernel-passthrough' "$pkg/README.md" \
   && grep -qF 'pump=leanin-iosource' "$pkg/README.md" \
   && grep -qF 'fusermount3' "$pkg/README.md" \
   && grep -qF 'Device.runMountedAsync' "$pkg/README.md" \
   && grep -qF 'MountOptions' "$pkg/README.md" \
   && grep -qF 'withCarrierLoop' "$pkg/README.md" \
   && grep -qF 'runOn' "$pkg/README.md" \
   && grep -qF 'Io.stop' "$pkg/README.md" \
   && grep -qF 'LeanIn.Sched.Executor' "$pkg/README.md" \
   && grep -qF 'Limits' "$pkg/README.md"; then
  ok "owned-readme-content-anchors"
else
  bad "owned-readme-content-anchors" "owned README.md missing suite documentation anchors"
fi

# --- 10. runtime evidence checks ------------------------------------------------------
if [ "$mode" = "runtime" ]; then
  cat > "$tmp/metrics.awk" <<'AWK'
function add_error(msg) { errors = errors msg "\n" }
function parse_fields(str, arr,   n, i, tok, p, k, v) {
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
    if (scope != "projection-userspace" && scope != "passthrough-virtual" && scope != "kernel-passthrough")
      add_error("METRIC " label " unknown scope=" scope)
    if (f["op"] != "write") add_error("METRIC " label " op=" f["op"])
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
      if (f["rateMiBps"] !~ /^[0-9]+\.[0-9][0-9][0-9]$/) {
        add_error("METRIC " label " throughput rateMiBps=" f["rateMiBps"])
      } else if (is_num(f["bytes"]) && is_num(f["elapsedNs"]) && f["elapsedNs"] + 0 > 0) {
        computed = (f["bytes"] + 0) * 1000000000.0 / ((f["elapsedNs"] + 0) * 1048576.0)
        rate = f["rateMiBps"] + 0
        diff = rate - computed
        if (diff < 0) diff = -diff
        if (diff > 0.00051) add_error("METRIC " label " rateMiBps=" f["rateMiBps"] " != bytes/elapsed=" computed)
      }
    }
    counts[label SUBSEP scope SUBSEP phase]++
  }
}
END {
  if (errors != "") {
    printf "%s", errors > "/dev/stderr"
    exit 1
  }
  for (k in counts) {
    split(k, parts, SUBSEP)
    print "COUNT", parts[1], parts[2], parts[3], counts[k]
  }
}
AWK

  metric_count() {
    local summary="$1" label="$2" scope="$3" phase="$4"
    printf '%s\n' "$summary" | awk -v l="$label" -v s="$scope" -v p="$phase" \
      '$1 == "COUNT" && $2 == l && $3 == s && $4 == p { print $5 }'
  }

  if [ -f "$runtime_host_log" ] && [ -s "$runtime_host_log" ]; then
    ok "runtime-host-log-present"
    if host_summary="$(awk -f "$tmp/metrics.awk" "$runtime_host_log" 2>"$tmp/host-metrics.err")"; then
      ok "runtime-host-metrics-schema-arithmetic"
    else
      host_summary=""
      bad "runtime-host-metrics-schema-arithmetic" "$(head -n 3 "$tmp/host-metrics.err" | tr '\n' ';')"
    fi
    host_required_ok=1
    for spec in \
      "writable-mounted-host projection-userspace latency 1" \
      "writable-mounted-host projection-userspace throughput 1" \
      "writable-mounted-host-passthrough passthrough-virtual latency 1" \
      "writable-mounted-host-passthrough passthrough-virtual throughput 1"; do
      read -r ml ms mp expected <<< "$spec"
      actual="$(metric_count "$host_summary" "$ml" "$ms" "$mp")"
      [ "${actual:-0}" = "$expected" ] || host_required_ok=0
    done
    kernel_host_count="$(printf '%s\n' "$host_summary" | awk '$1 == "COUNT" && $3 == "kernel-passthrough" { total += $5 } END { print total + 0 }')"
    if grep -Eq '^ok writable-mounted-host-passthrough: backing-write-open path=backing\.txt mode=blocked ' "$runtime_host_log"; then
      [ "$kernel_host_count" = "0" ] || host_required_ok=0
    else
      for mp in latency throughput; do
        actual="$(metric_count "$host_summary" "writable-mounted-host-passthrough" "kernel-passthrough" "$mp")"
        [ "${actual:-0}" = "1" ] || host_required_ok=0
      done
    fi
    if [ "$host_required_ok" -eq 1 ]; then
      ok "runtime-host-metrics-required-scopes"
    else
      bad "runtime-host-metrics-required-scopes" "host METRIC counts do not match required projection/passthrough scopes or blocked kernel absence"
    fi

    host_labels=(writable-mounted-host writable-mounted-host-faults \
                writable-mounted-host-backing writable-mounted-host-passthrough)
    host_lifecycle_ok=1
    for ml in "${host_labels[@]}"; do
      ready_line="$(grep -m1 "^ok ${ml}: READY " "$runtime_host_log" 2>/dev/null || true)"
      done_line="$(grep -m1 "^ok ${ml}: DONE " "$runtime_host_log" 2>/dev/null || true)"
      stats_line="$(grep -m1 "^ok ${ml}: STATS " "$runtime_host_log" 2>/dev/null || true)"
      ready_count="$(grep -c "^ok ${ml}: READY " "$runtime_host_log" 2>/dev/null || true)"
      done_count="$(grep -c "^ok ${ml}: DONE " "$runtime_host_log" 2>/dev/null || true)"
      unmount_count="$(grep -Ec "^ok ${ml}: clean-unmount mountpoint=.+ gone=1$" "$runtime_host_log" 2>/dev/null || true)"
      [ "$ready_count" = "1" ] && [ "$done_count" = "1" ] && [ "$unmount_count" = "1" ] || host_lifecycle_ok=0
      printf '%s\n' "$ready_line" | grep -Eq '^ok [^:]+: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=[^ ]+$' || host_lifecycle_ok=0
      printf '%s\n' "$done_line" | grep -Eq '^ok [^:]+: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=[^ ]+$' || host_lifecycle_ok=0
      printf '%s\n' "$stats_line" | grep -Eq "^ok ${ml}: STATS " || host_lifecycle_ok=0
      if [ -n "$stats_line" ]; then
        [ "$(field_value activeEntries "$stats_line")" = "0" ] || host_lifecycle_ok=0
        [ "$(field_value activeHandles "$stats_line")" = "0" ] || host_lifecycle_ok=0
      fi
      if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
        for key in mountToolVersion protocol mountpoint; do
          [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || host_lifecycle_ok=0
        done
      fi
    done
    if [ "$host_lifecycle_ok" -eq 1 ]; then
      ok "runtime-host-session-lifecycle"
    else
      bad "runtime-host-session-lifecycle" "host READY/STATS/DONE/clean-unmount bindings missing or mismatched"
    fi
    if grep -Eq '^ok writable-mounted-host-backing: backing-read-open path=data/blob mode=blocked errno=1 blocked-lines=1 ' "$runtime_host_log" \
       && grep -Eq '^ok writable-mounted-host-passthrough: backing-write-open path=backing\.txt mode=blocked errno=1 blocked-lines=1 backing=unchanged$' "$runtime_host_log"; then
      ok "runtime-host-blocked-evidence"
    else
      bad "runtime-host-blocked-evidence" "host log lacks blocked backing read-open or blocked passthrough write-open evidence"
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
    guest_required_ok=1
    for spec in \
      "writable-vm projection-userspace latency 1" \
      "writable-vm projection-userspace throughput 1" \
      "writable-vm-passthrough passthrough-virtual latency 1" \
      "writable-vm-passthrough passthrough-virtual throughput 1" \
      "writable-vm-passthrough kernel-passthrough latency 1" \
      "writable-vm-passthrough kernel-passthrough throughput 1"; do
      read -r ml ms mp expected <<< "$spec"
      actual="$(metric_count "$guest_summary" "$ml" "$ms" "$mp")"
      [ "${actual:-0}" = "$expected" ] || guest_required_ok=0
    done
    if [ "$guest_required_ok" -eq 1 ]; then
      ok "runtime-guest-metrics-required-scopes"
    else
      bad "runtime-guest-metrics-required-scopes" "guest METRIC counts do not match required projection/passthrough/kernel scopes"
    fi

    guest_labels=(writable-vm writable-vm-faults writable-vm-backing \
                  writable-vm-passthrough writable-vm-credentials)
    guest_lifecycle_ok=1
    for ml in "${guest_labels[@]}"; do
      ready_line="$(grep -m1 "^ok ${ml}: READY " "$runtime_guest_log" 2>/dev/null || true)"
      done_line="$(grep -m1 "^ok ${ml}: DONE " "$runtime_guest_log" 2>/dev/null || true)"
      stats_line="$(grep -m1 "^ok ${ml}: STATS " "$runtime_guest_log" 2>/dev/null || true)"
      ready_count="$(grep -c "^ok ${ml}: READY " "$runtime_guest_log" 2>/dev/null || true)"
      done_count="$(grep -c "^ok ${ml}: DONE " "$runtime_guest_log" 2>/dev/null || true)"
      unmount_count="$(grep -Ec "^ok ${ml}: clean-unmount mountpoint=.+ gone=1$" "$runtime_guest_log" 2>/dev/null || true)"
      [ "$ready_count" = "1" ] && [ "$done_count" = "1" ] && [ "$unmount_count" = "1" ] || guest_lifecycle_ok=0
      printf '%s\n' "$ready_line" | grep -Eq '^ok [^:]+: READY mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable pump=leanin-iosource mountpoint=[^ ]+$' || guest_lifecycle_ok=0
      printf '%s\n' "$done_line" | grep -Eq '^ok [^:]+: DONE status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=[^ ]+$' || guest_lifecycle_ok=0
      if [ -n "$stats_line" ]; then
        [ "$(field_value activeEntries "$stats_line")" = "0" ] || guest_lifecycle_ok=0
        [ "$(field_value activeHandles "$stats_line")" = "0" ] || guest_lifecycle_ok=0
      else
        guest_lifecycle_ok=0
      fi
      if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
        for key in mountToolVersion protocol mountpoint; do
          [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || guest_lifecycle_ok=0
        done
      fi
    done
    if [ "$guest_lifecycle_ok" -eq 1 ]; then
      ok "runtime-guest-session-lifecycle"
    else
      bad "runtime-guest-session-lifecycle" "guest READY/STATS/DONE/clean-unmount bindings missing or mismatched"
    fi
    guest_markers_ok=1
    for pattern in \
      '^GUEST-KERNEL-CONFIG CONFIG_FUSE_FS=(m|y)$' \
      '^GUEST-KERNEL-CONFIG CONFIG_FUSE_PASSTHROUGH=y$' \
      '^GUEST-DEVICE /dev/fuse char=1$' \
      '^GUEST-MODULE fuse loaded=1$' \
      '^GUEST-PREFLIGHT server-usage-rc=2$' \
      '^GUEST-LIBS staged=[0-9]+ loader=/tmp/.*ld-linux-x86-64\.so\.2$' \
      '^GUEST-PASS writable-vm$' \
      '^GUEST-EXIT rc=0 status=0$'; do
      count="$(grep -Ec -- "$pattern" "$runtime_guest_log" 2>/dev/null || true)"
      [ "$count" = "1" ] || guest_markers_ok=0
    done
    if [ "$guest_markers_ok" -eq 1 ]; then
      ok "runtime-guest-markers-status-zero"
    else
      bad "runtime-guest-markers-status-zero" "guest kernel/device/module/preflight/PASS/EXIT markers missing or duplicated"
    fi
    if grep -Eq '^ok writable-vm-backing: backing-read-open path=data/blob mode=privileged bytes=64 exact=1 opensBacking-delta=2 kernelOpens-delta=2 kernelCloses-delta=2 registerFailures-delta=0 readsBacking-delta=0 cache=exact remote=exact$' "$runtime_guest_log" \
       && ! grep -Eq '^ok writable-vm-backing: backing-read-open .*mode=blocked' "$runtime_guest_log" \
       && grep -Eq '^ok writable-vm-passthrough: backing-write-open path=backing\.txt mode=privileged patch=12 host-exact=1 mounted-exact=1$' "$runtime_guest_log" \
       && ! grep -Eq '^ok writable-vm-passthrough: backing-write-open .*mode=blocked' "$runtime_guest_log"; then
      ok "runtime-guest-privileged-kernel-evidence"
    else
      bad "runtime-guest-privileged-kernel-evidence" "guest privileged kernel read/write passthrough evidence missing"
    fi
    guest_stats_backing="$(grep -m1 '^ok writable-vm-backing: STATS ' "$runtime_guest_log" || true)"
    guest_stats_pt="$(grep -m1 '^ok writable-vm-passthrough: STATS ' "$runtime_guest_log" || true)"
    guest_stats_ok=1
    for stats_line in "$guest_stats_backing" "$guest_stats_pt"; do
      [ -n "$stats_line" ] || { guest_stats_ok=0; continue; }
      ko="$(field_value kernelOpens "$stats_line")"
      kc="$(field_value kernelCloses "$stats_line")"
      rf="$(field_value registerFailures "$stats_line")"
      rb="$(field_value readsBacking "$stats_line")"
      [[ "$ko" =~ ^[0-9]+$ ]] && (( ko >= 1 )) || guest_stats_ok=0
      [ "$ko" = "$kc" ] || guest_stats_ok=0
      [ "$rf" = "0" ] || guest_stats_ok=0
      [ "$rb" = "0" ] || guest_stats_ok=0
    done
    if [ -n "$guest_stats_pt" ]; then
      obw_guest="$(field_value opensBackingWritable "$guest_stats_pt")"
      [[ "$obw_guest" =~ ^[0-9]+$ ]] && (( obw_guest >= 1 )) || guest_stats_ok=0
      [ "$(field_value backingWriteRefusals "$guest_stats_pt")" = "0" ] || guest_stats_ok=0
    else
      guest_stats_ok=0
    fi
    if [ "$guest_stats_ok" -eq 1 ]; then
      ok "runtime-guest-privileged-stats"
    else
      bad "runtime-guest-privileged-stats" "guest privileged backing/passthrough STATS invariants invalid"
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
  blocked_reports=0
  privileged_reports=0
  for report in "${runtime_reports[@]}"; do
    if [ ! -f "$report" ] || [ ! -s "$report" ]; then
      reports_ok=0
      continue
    fi
    ready_line="$(grep -m1 '^READY ' "$report" 2>/dev/null || true)"
    stats_line="$(grep -m1 '^STATS ' "$report" 2>/dev/null || true)"
    done_line="$(grep -m1 '^DONE ' "$report" 2>/dev/null || true)"
    ready_count="$(grep -c '^READY ' "$report" 2>/dev/null || true)"
    stats_count="$(grep -c '^STATS ' "$report" 2>/dev/null || true)"
    done_count="$(grep -c '^DONE ' "$report" 2>/dev/null || true)"
    [ "$ready_count" = "1" ] && [ "$stats_count" = "1" ] && [ "$done_count" = "1" ] || reports_ok=0
    printf '%s\n' "$ready_line" | grep -Eq '^READY pid=[0-9]+ mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ flags=[0-9]+ flags2=[0-9]+ maxStackDepth=1 passthrough=negotiated mode=writable mountpoint=[^ ]+ pump=leanin-iosource$' || reports_ok=0
    printf '%s\n' "$stats_line" | grep -Eq '^STATS pid=[0-9]+ ' || reports_ok=0
    printf '%s\n' "$done_line" | grep -Eq '^DONE pid=[0-9]+ status=ok cleanUnmount=ok mountTool=fusermount3 mountToolVersion=[0-9]+(\.[0-9]+)+ protocol=7\.[0-9]+ mountpoint=[^ ]+$' || reports_ok=0
    if [ -n "$ready_line" ] && [ -n "$done_line" ]; then
      for key in mountToolVersion protocol mountpoint; do
        [ "$(field_value "$key" "$ready_line")" = "$(field_value "$key" "$done_line")" ] || reports_ok=0
      done
    fi
    flags2="$(field_value flags2 "$ready_line")"
    if [[ "$flags2" =~ ^[0-9]+$ ]] && (( (10#$flags2 & 32) != 0 )); then :; else reports_ok=0; fi
    if [ -n "$stats_line" ]; then
      [ "$(field_value activeEntries "$stats_line")" = "0" ] || reports_ok=0
      [ "$(field_value activeHandles "$stats_line")" = "0" ] || reports_ok=0
      ko="$(field_value kernelOpens "$stats_line")"
      kc="$(field_value kernelCloses "$stats_line")"
      rf="$(field_value registerFailures "$stats_line")"
      rb="$(field_value readsBacking "$stats_line")"
      [[ "$ko" =~ ^[0-9]+$ ]] && [[ "$kc" =~ ^[0-9]+$ ]] && [[ "$rf" =~ ^[0-9]+$ ]] || reports_ok=0
      [ "$ko" = "$kc" ] || reports_ok=0
      [ "$rb" = "0" ] || reports_ok=0
      opens="$(field_value opensBacking "$stats_line")"
      if [[ "$opens" =~ ^[0-9]+$ ]] && (( opens >= 1 )); then
        privileged_reports=$((privileged_reports + 1))
        (( ko >= 1 )) || reports_ok=0
        [ "$rf" = "0" ] || reports_ok=0
        obw="$(field_value opensBackingWritable "$stats_line")"
        if [ -n "$obw" ]; then
          [[ "$obw" =~ ^[0-9]+$ ]] && (( obw >= 1 )) || reports_ok=0
        fi
        bwr="$(field_value backingWriteRefusals "$stats_line")"
        if [ -n "$bwr" ]; then
          [ "$bwr" = "0" ] || reports_ok=0
        fi
      fi
    fi
    if grep -Eq '^ERROR |^ERROR-DETAIL |^FAIL ' "$report" 2>/dev/null; then
      reports_ok=0
    fi
    ready_mp="$(field_value mountpoint "$ready_line")"
    ready_protocol="$(field_value protocol "$ready_line")"
    blocked_count="$(grep -c '^BLOCKED ' "$report" 2>/dev/null || true)"
    if [ "$blocked_count" != "0" ]; then
      case "$ready_mp" in
        *"/leanin-fuse-writable-mounted-host."*) ;;
        *) reports_ok=0 ;;
      esac
      [ "$blocked_count" = "1" ] || reports_ok=0
      blocked_line="$(grep -m1 '^BLOCKED ' "$report" 2>/dev/null || true)"
      if [[ "$blocked_line" =~ ^BLOCKED\ phase=backing-open\ errno=1\ detail=registering\ backing\ file\ for\ logical\ id\ 1\ failed:\ errno\ 1\ mountTool=fusermount3\ protocol=([0-9]+\.[0-9]+)\ mountpoint=(.+)$ ]]; then
        [ "${BASH_REMATCH[1]}" = "$ready_protocol" ] || reports_ok=0
        [ "${BASH_REMATCH[2]}" = "$ready_mp" ] || reports_ok=0
        blocked_reports=$((blocked_reports + 1))
      else
        reports_ok=0
      fi
    fi
  done
  if [ "$reports_ok" -eq 1 ] && [ "$blocked_reports" -ge 1 ]; then
    ok "runtime-reports-clean-and-exact-blocked"
  else
    bad "runtime-reports-clean-and-exact-blocked" "report validation failed: ok=$reports_ok blocked_reports=$blocked_reports privileged_reports=$privileged_reports"
  fi
  if [ "${#runtime_reports[@]}" -ge 1 ]; then
    ok "runtime-reports-supplied"
  else
    bad "runtime-reports-present" "no server reports supplied"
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

total=$((pass + fail))
if [ "$fail" -eq 0 ]; then
  echo "ok SCOPE ($total checks)"
  exit 0
fi
echo "FAIL SCOPE ($total checks, $fail failed)"
exit 1
