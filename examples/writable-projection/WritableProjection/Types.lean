import Std
import Fuse.Provider

/-!
# `WritableProjection.Types`

Configuration, injected dependencies, statistics, failure helpers, and the deterministic per-user
cache path layout for the writable-projection composition.

The cache root contains a `users` directory; each user scope owns
`<cacheRoot>/users/<uid>/<gid>/`, and storage path components are appended below that scope
directory with every UTF-8 byte outside `[A-Za-z0-9._-]` percent-encoded in uppercase. The encoding
is injective and no component can contain a path separator, so a storage path cannot escape its
scope directory or collide with another path or scope. Non-normal paths and the root path have no
cache file (`cachePath?` returns `none`).
-/

namespace WritableProjection

open Fuse
open Fuse.Provider

/-- Service configuration: the cache root and the width of the blocking pool. -/
structure Config where
  /-- Root directory holding the per-user cache trees. Must be non-empty. -/
  cacheRoot : System.FilePath
  /-- Number of blocking pool workers used for file work, downloads, and metadata loads. Must be
  positive. -/
  blockingWorkers : Nat := 2
  deriving Repr, BEq, Inhabited

/-- Whether the configuration has a positive blocking width and a non-empty cache root. -/
def Config.valid (config : Config) : Bool :=
  config.blockingWorkers > 0 && !config.cacheRoot.toString.isEmpty

/-- The directory under the cache root holding every user scope tree. -/
def Config.usersDir (config : Config) : System.FilePath :=
  config.cacheRoot / "users"

/-- The persistent cache directory for one user scope:
`<cacheRoot>/users/<decimal uid>/<decimal gid>/`. -/
def scopeDir (config : Config) (scope : UserScope) : System.FilePath :=
  config.usersDir / toString scope.uid / toString scope.gid

/-- Percent-encode every UTF-8 byte of a path component outside `[A-Za-z0-9._-]` as `%XX` with
uppercase hexadecimal digits. Safe bytes are copied literally, so `.metadata.json` is unchanged and
the mapping is injective. -/
def percentEncodeComponent (component : String) : String :=
  let hexDigit (n : Nat) : Char :=
    if n < 10 then Char.ofNat (48 + n) else Char.ofNat (55 + n)
  String.ofList (component.toUTF8.toList.flatMap fun byte =>
    let n := byte.toNat
    let safe :=
      (n >= 0x41 && n <= 0x5A) ||
      (n >= 0x61 && n <= 0x7A) ||
      (n >= 0x30 && n <= 0x39) ||
      n == 0x2E || n == 0x5F || n == 0x2D
    if safe then
      [Char.ofNat n]
    else
      ['%', hexDigit (n / 16), hexDigit (n % 16)])

/-- Percent-encoded storage path components, or `none` when the path is not normal or is the root
path (which has no cache file). -/
def encodeStoragePath? (path : Provider.Path) : Option (List String) :=
  if !Provider.Path.isNormal path || path.isEmpty then
    none
  else
    some (path.map percentEncodeComponent)

/-- The persistent cache file path for a storage path in a user scope, if that path has one. A
non-normal path or the root path yields `none`. -/
def cachePath? (config : Config) (scope : UserScope) (path : Provider.Path) :
    Option System.FilePath :=
  match encodeStoragePath? path with
  | none => none
  | some components =>
    some (components.foldl
      (fun dir component => System.FilePath.join dir (System.FilePath.mk component))
      (scopeDir config scope))

/-- The storage path of a directory's synthetic metadata cache file. -/
def metadataStoragePath (dir : Provider.Path) : Provider.Path :=
  dir ++ [Provider.metadataFileName]

/-- An injected remote storage keyed by `(UserScope, storage path)`. The methods are the only
remote operations the service performs: a backing miss fetches bytes, a changed content-bearing
virtual path (regular file bytes or raw symlink target bytes) is written through to `put`, a
removed file is deleted by `delete`, and a rename moves the key by `move`. Metadata-only changes
such as xattrs, `nlink`, `ctime`, or a `linkGroup` update do not call `put`. Implementations
perform no external I/O in the deterministic checks; an implementation may return a typed
`Fuse.Errno` failure or throw an `IO` error. -/
structure RemoteStorage where
  /-- Fetch the bytes for a backing path and its declared size. -/
  fetch : UserScope → Provider.Path → UInt64 → IO (Except Fuse.Errno ByteArray)
  /-- Write bytes to a path. -/
  put : UserScope → Provider.Path → ByteArray → IO (Except Fuse.Errno Unit)
  /-- Delete a path. -/
  delete : UserScope → Provider.Path → IO (Except Fuse.Errno Unit)
  /-- Move a path to a new path. -/
  move : UserScope → Provider.Path → Provider.Path → IO (Except Fuse.Errno Unit)

/-- A metadata source: loads the metadata record for a storage directory in a user scope. `none`
leaves the installed metadata unchanged; `some metadata` replaces it when it differs. -/
structure MetadataSource where
  load : UserScope → Provider.Path → IO (Except Fuse.Errno (Option Provider.Metadata))

/-- Observable service counters. Each counter is a `Nat` incremented under the service state
mutex.

* `fetches` counts calls made to `RemoteStorage.fetch`, including failed attempts.
* `cacheHits` counts backing opens and metadata hits satisfied without invoking the fetch or
  rewriting a metadata file: same-service backing opens served from an existing model cache
  marker, coalesced same-key opens, fresh-service backing-file size hits, and metadata-file hits
  whose bytes already match.
* `fetchFailures` counts fetch attempts that did not produce valid bytes (remote error, block
  failure, or declared-size mismatch).
* `writeThroughs` counts successful content write-through operations to the remote/cache pair for
  an added or content-changed regular virtual file or symlink, each changed hard-link path, an
  added empty `MKNOD` file, a `FALLOCATE` or `COPY_FILE_RANGE` destination, and removed or moved
  files. Metadata-only changes (xattrs, `linkGroup`, `nlink`, `ctime`, timestamps) do not
  increment it.
* `writeThroughFailures` counts write-through attempts that failed at the remote or the persistent
  cache, leaving the typed error for the caller.
* `metadataLoads` counts calls made to `MetadataSource.load`, including failed attempts.
* `metadataPersists` counts successful atomic writes of metadata cache files.
* `invalidations` counts cache invalidations that cleared model or persistent cache state
  (explicit `invalidate`/`invalidateScope` and model-driven setup replacements).
* `permissionRefusals` counts open, write, namespace, metadata, or extended-operation requests
  refused by policy or mode authorization, including delegated `.acces`, `.perm`, and `.rofs`
  refusals.
* `metadataRefusals` counts write-intent opens of a `.metadata.json` target refused with `EROFS`
  before metadata work (this counter does not include other metadata request refusals). -/
structure Stats where
  fetches : Nat := 0
  cacheHits : Nat := 0
  fetchFailures : Nat := 0
  writeThroughs : Nat := 0
  writeThroughFailures : Nat := 0
  metadataLoads : Nat := 0
  metadataPersists : Nat := 0
  invalidations : Nat := 0
  permissionRefusals : Nat := 0
  metadataRefusals : Nat := 0
  deriving Repr, BEq, Inhabited

/-- Typed service setup and lifecycle failures surfaced as `IO.Error.userError`. -/
inductive ServiceError where
  | invalidConfig (detail : String)
  | closed
  deriving Repr, BEq, Inhabited

/-- Human-readable description of a service error. -/
def ServiceError.message : ServiceError → String
  | .invalidConfig detail => s!"invalid configuration: {detail}"
  | .closed => "service is closed"

/-- Convert a service error into the typed `IO.Error` thrown by service entry points. -/
def ServiceError.toIOError (error : ServiceError) : IO.Error :=
  IO.userError s!"WritableProjection: {error.message}"

/-- Map an outer `IO.Error` from a blocking-pool action or cache operation to the protocol error
`EIO`. -/
def mapIOError (_ : IO.Error) : Fuse.Errno := .io

end WritableProjection
