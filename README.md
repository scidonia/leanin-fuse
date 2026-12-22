# leanin-fuse

A Lean 4 FUSE protocol core and model: a pure, FFI-free implementation of the Linux FUSE kernel
wire protocol, with a LeanIn adapter planned separately to handle file operations as LeanIn tasks.

Status: scaffold only. `Fuse.lean` is an empty library root; no protocol module, model, proof,
adapter package, or check has landed. `ROADMAP.md` records the exploration: what the Linux FUSE
protocol requires, the pure model, the LeanIn adapter shape without a generic fd extension, and
the order of work.

## Intended shape

| piece | runtime | role |
| --- | --- | --- |
| root `fuse` | none | Linux FUSE wire codecs, session state machine (`INIT` negotiation, request/reply correlation, `FORGET`, interrupts), in-memory reference filesystem model, proofs |
| `packages/leanin-fuse` (planned) | LeanIn | per-request LeanIn tasks, bounded request/reply queues, off-engine reader/writer threads, fake device for checks |
| native device shim (planned) | none | `/dev/fuse` open/poll/read/writev and `fusermount3` mount/unmount, compiled as an `extern_lib` by the adapter package |
| tests (planned) | none | kernel ABI layout fixture from `<linux/fuse.h>`, fake-kernel protocol checks, mounted read-only filesystem check |

The core keeps the same split `sc-http-lean` and `leanin-quic` use: the library defines values and
decisions and performs no I/O; the adapter owns the device, executor, and tasks. A real backend is
deliberately out of the first model: the in-memory reference filesystem is the only filesystem
implementation, and checks drive a fake kernel/transport.

## Build

```sh
nix develop "path:$PWD" -c lake build
```

The library is the only default target; tests, checks, and adapter packages build on demand. See
`ROADMAP.md` for the planned layout and `AGENTS.md` for the repository's build, proof, and check
decisions.
