import DynamicProjection.Types
import DynamicProjection.ProviderPlan
import DynamicProjection.Cache
import DynamicProjection.Projector
import DynamicProjection.Server

/-!
# `DynamicProjection`

A dynamic cached-projection example composed from the public `Fuse.Provider.Snapshot`,
`Fuse.Mem`, `LeanInFuse.Dynamic` (`StateCell`, `Refresher`, `Sink`), and `LeanInFuseDevice`
(`Pump`) primitives. It adds no new `Fuse` or adapter API.

The package is organised as:

- `DynamicProjection.Types`: configuration, layout specs, injected fetcher/metadata/resource
  interfaces, and observable record types;
- `DynamicProjection.ProviderPlan`: pure conversion of a layout into a per-scope
  `Fuse.Provider.State`;
- `DynamicProjection.Cache`: deterministic content-cache key encoding and atomic cache-file I/O;
- `DynamicProjection.Projector`: the per-scope projector over one shared
  `Std.Mutex Fuse.Mem.State`, with install/refresh, generation-checked cache fills, metadata
  reload, open-handle and backing-resource retirement, and request handling;
- `DynamicProjection.Server`: a small server-side composition over a projector and a
  `LeanInFuseDevice.Pump` wired through `Pump.Hooks.onPump` and `Pump.toSink`.
-/
