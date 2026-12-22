import CachedProjection.Types
import CachedProjection.Locks
import CachedProjection.Files
import CachedProjection.Service

/-!
# `CachedProjection`

A self-contained consumer example that composes the public pure `Fuse` provider, in-memory
reference filesystem, and projection types with LeanIn's blocking pool, runtime, task, and sync
primitives.

It provides a user-scoped, read-only projection with a persistent per-user local cache:
download-on-miss through the blocking pool, deterministic `.metadata.json` virtual files with
per-open snapshot pinning, fresh per-open authorization evaluated through `Fuse.Mem.openPath`, a
changing permission policy, explicit and model-driven cache invalidation, and read-only refusal of
write-intent opens before any resolution, metadata load, cache read, or fetch.
-/
