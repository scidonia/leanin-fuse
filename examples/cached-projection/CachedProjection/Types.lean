import Std
import Fuse.Provider

/-!
# `CachedProjection.Types`

Configuration, injected dependencies, statistics, failure helpers, and the deterministic per-user
cache path layout for the cached-projection composition.

The cache root contains a `users` directory; each user scope owns
`<cacheRoot>/users/<uid>/<gid>/`, and storage path components are appended below that scope
directory with every UTF-8 byte outside `[A-Za-z0-9._-]` percent-encoded in uppercase. The encoding
is injective and no component can contain a path separator, so a storage path cannot escape its
scope directory or collide with another path or scope. Non-normal paths and the root path have no
cache file (`cachePath?` returns `none`).
-/

namespace CachedProjection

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

/-- A cache-miss download source: maps a request scope, storage path, and declared size to bytes
or a typed error. The scope and storage path are the exact request scope and storage path; the
fetcher is called only after the open is authorized and no valid cache file is present. -/
structure Fetcher where
  fetch : UserScope → Provider.Path → UInt64 → IO (Except Fuse.Errno ByteArray)

/-- A metadata source: loads the metadata record for a storage directory in a user scope. `none`
leaves the installed metadata unchanged; `some metadata` replaces it when it differs. -/
structure MetadataSource where
  load : UserScope → Provider.Path → IO (Except Fuse.Errno (Option Provider.Metadata))

/-- Observable service counters. Each counter is a `Nat` incremented under the service state
mutex.

* `fetches` counts calls made to `Fetcher.fetch`, including failed attempts.
* `cacheHits` counts backing opens and metadata hits satisfied without invoking the fetcher or
  rewriting a metadata file: same-service backing opens served from an existing model cache
  marker, coalesced same-key opens, fresh-service backing-file size hits, and metadata-file hits
  whose bytes already match. Metadata-target requests that still load `MetadataSource` while the
  model cache marker is current do not increment `cacheHits`.
* `fetchFailures` counts fetch attempts that did not produce valid bytes (fetcher error, block
  failure, or declared-size mismatch).
* `metadataLoads` counts calls made to `MetadataSource.load`, including failed attempts.
* `metadataPersists` counts successful atomic writes of metadata cache files.
* `readOnlyRefusals` counts write-intent `.open` and `.opendir` requests refused with `EROFS`
  before resolution or miss work. -/
structure Stats where
  fetches : Nat := 0
  cacheHits : Nat := 0
  fetchFailures : Nat := 0
  metadataLoads : Nat := 0
  metadataPersists : Nat := 0
  readOnlyRefusals : Nat := 0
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
  IO.userError s!"CachedProjection: {error.message}"

/-- Map an outer `IO.Error` from a blocking-pool action or cache operation to the read-only
protocol error `EIO`. -/
def mapIOError (_ : IO.Error) : Fuse.Errno := .io

end CachedProjection
