# Mounted read-only smoke behavior scenarios

### SMOKE1 — Mount, tool, and protocol report

- **Actor:** a user/checker running `tests/device/mounted-smoke.sh` (directly or through `tests/device/run.sh`) on a Linux host, mounting a read-only `Fuse.Mem` filesystem through `/dev/fuse` via `fusermount3`.
- **Boundary:** the mounted filesystem at the temporary mountpoint, the kernel `/dev/fuse` `INIT` negotiation reported by `Pump.Hooks.onNegotiated`, the `fusermount3` helper identity/version from `Shim.mount`/`Shim.mountToolVersion`, and the server's machine-readable `READY`/`BLOCKED` report lines and exit status.
- **Given:** a live server process started for a fresh temporary mountpoint `$mnt` and a report path, with the real `fusermount3` helper on `PATH`; or a host where the mount syscall/helper is refused (for example outside a user namespace without `CAP_SYS_ADMIN`).
- **When:** the server mounts `$mnt` read-only through `Shim.mount`, completes the kernel `INIT` exchange, and writes its `READY` line; the shell parses that line and validates every field.
- **Then:** the `READY` line carries `pid=` equal to the server's numeric process id; `mountTool=` equal to `fusermount3`; `mountToolVersion=` a dotted-numeric version matching the installed `fusermount3` helper; `protocol=<major>.<minor>` with major `7` whose value equals the protocol version negotiated in the kernel `INIT` reply (`out.major`.`out.minor` recorded by `onNegotiated`), not a retyped constant; and `mountpoint=` equal to the exact `$mnt` path. The shell fails if any field is absent, malformed, or disagrees with the expected value. On a host where mounting is refused, the server reports `BLOCKED phase=mount ... mountTool=fusermount3 ...` with the exact helper/syscall detail and exits nonzero without emitting `READY` or claiming mounted success.
- **Why:** so a mounted run proves the real kernel exchange happened through the reported tool and negotiated protocol version, and an unmountable host reports its exact blocker instead of a false success.

### SMOKE2 — Directory listing and file contents

- **Actor:** a user/checker running client commands (`ls`, `cat`) against the mounted temporary mountpoint.
- **Boundary:** the mounted filesystem visible at `$mnt` and its nested directory `sub`, served from the `Fuse.Mem` tree (`hello.txt`, `answer.txt`, `sub/nested.txt`) over the pump.
- **Given:** a server serving the in-memory tree with virtual file contents `hello from leanin-fuse mounted smoke\n`, `42\n`, and `nested value\n`, and the shell's expected fixture files with those exact bytes.
- **When:** the checker lists the mountpoint root and `sub` with `ls -1` (locale `C`, sorted), and reads each of the three files with `cat` into captured output files.
- **Then:** the root listing equals exactly `answer.txt`, `hello.txt`, `sub` (sorted, no extra entries); the `sub` listing equals exactly `nested.txt`; and each captured file is byte-for-byte equal to its expected fixture file (`cmp` equality of the `hello.txt`, `answer.txt`, and `sub/nested.txt` bytes), not merely containing the expected tokens.
- **Why:** so reads through the real mounted kernel path return the exact in-memory provider bytes and directory structure.

### SMOKE3 — Concurrent readers

- **Actor:** a user/checker starting twelve simultaneous `cat` client processes against the mounted temporary mountpoint.
- **Boundary:** the mounted filesystem at `$mnt` serving concurrent `READ`/`OPEN` requests through the pump's per-request LeanIn tasks bounded by `Pump.Config.maxInFlight` (16).
- **Given:** a live mounted server over the `Fuse.Mem` tree, and the expected fixture bytes for `hello.txt`, `answer.txt`, and `sub/nested.txt`.
- **When:** twelve `cat` processes are started together, spanning the three files, and the checker waits for each process and captures its output.
- **Then:** every one of the twelve readers exits with status `0`, and each reader's captured output is byte-for-byte equal to the expected fixture bytes for the file that reader requested.
- **Why:** so concurrent kernel requests are served correctly and completely without interleaving or corruption.

### SMOKE4 — Read-only enforcement

- **Actor:** a user/checker attempting to write to a file on the mounted temporary mountpoint.
- **Boundary:** the read-only mounted filesystem at `$mnt` and the `Fuse.Mem` virtual file `hello.txt`.
- **Given:** a live mounted server whose `hello.txt` has expected content `hello from leanin-fuse mounted smoke\n`, and the shell's expected fixture file with those bytes.
- **When:** the checker opens `$mnt/hello.txt` for writing (truncating shell redirection) and attempts to write `x`, then re-reads `hello.txt`.
- **Then:** the write attempt fails (nonzero shell status; the open/write is refused), and `hello.txt` re-read is byte-for-byte equal to its expected fixture bytes, unchanged.
- **Why:** so the mount is genuinely read-only and refuses mutation without altering the served content.

### SMOKE5 — Stop, drain, and clean unmount

- **Actor:** a user/checker signaling the mounted server to stop and inspecting its shutdown report and the kernel mount table.
- **Boundary:** SIGTERM delivered to the server process, the server's `Shim.StopDescriptor`, `Device.runMounted`'s drain/close/one-shot shutdown cleanup (`Shim.unmount`), the server's `DONE` report line and exit status, `/proc/self/mountinfo`, and the shell cleanup trap.
- **Given:** a live mounted server that has emitted `READY` with `mountTool=fusermount3`, `protocol=<major>.<minor>`, and `mountpoint=$mnt`.
- **When:** the checker sends SIGTERM to the server's reported pid and waits for the server process to exit, then reads the report file and `/proc/self/mountinfo`; separately, the shell script exits on any path (success, failure, or interrupt) with its cleanup trap armed.
- **Then:** SIGTERM triggers the stop descriptor, the pump drains in-flight work and closes its sources once, and the one-shot shutdown cleanup closes the stop descriptor and unmounts through `fusermount3` once; the server exits with status `0` and its `DONE` line reports `status=ok`, `cleanUnmount=ok`, the same `mountTool=fusermount3` as `READY`, and the same `protocol` value as `READY`; the mountpoint path `$mnt` is no longer listed in `/proc/self/mountinfo`; and on every shell exit path the cleanup trap force-unmounts any still-mounted `$mnt` and removes the temporary directory.
- **Why:** so stopping the server drains cleanly, unmounts the kernel mount once, reports the same tool/protocol as startup, and leaves no mounted or temporary residue.

### SMOKE6 — Full runner integration

- **Actor:** a user/checker running `tests/device/run.sh` from the worktree root inside the flake dev shell, with and without `--deterministic-only`.
- **Boundary:** the shell runner's ordered step execution (`package build`, `device deterministic check`, `shim contract check`, `pump contract check`, `mounted smoke`), its per-step `ok`/`FAIL` output lines, its `--deterministic-only` skip report, and its process exit status; `tests/device/mounted-smoke.sh` self-wrapping the mounted run in `unshare -Urm` when the caller lacks privilege.
- **Given:** a worktree with the `leanin-fuse-device` package and device `tests/device/` checks, `lake` available through the dev shell, and a host with `/dev/fuse` and `fusermount3` (or an environment where the mount/userns attempt is refused).
- **When:** run `tests/device/run.sh` with no arguments, and separately run `tests/device/run.sh --deterministic-only`.
- **Then:** the default run builds the package and executes the deterministic device check (reporting `all checks passed (50 cases)`), shim contract check (reporting `all contract checks passed (56 cases)`), pump contract check (reporting `all contract checks passed (208 cases)`), and real mounted smoke in order, printing `ok <step>` for each passing step or `FAIL <step>` plus a final `FAIL tests/device/run.sh` and nonzero exit if any step fails, and exits `0` only when all steps including the mounted smoke pass; the mounted smoke receives the worktree root and runs the real mount (self-wrapped in `unshare -Urm` when unprivileged), and a non-userns environment attempt reports the exact blocker through that self-wrap path rather than faking success; `--deterministic-only` runs only the package build and three deterministic checks and explicitly reports `skip mounted smoke (--deterministic-only)`; a failure in any executed step yields a nonzero exit status.
- **Why:** so one documented command exercises both deterministic contracts and the live mounted smoke, and explicit skip/failure modes never masquerade as a green mounted run.
