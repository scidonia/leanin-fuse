import Fuse.Projection

open Fuse.Projection

/-!
# `Fuse.Provider`

The pure projection provider model. Logical paths are lists of path components: prefix remap
rules rewrite a logical path to a storage path, entries are resolved with shadow precedence over
base entries, and each user scope keeps its own metadata for a storage directory. A directory's
metadata is rendered deterministically into the synthetic virtual file `.metadata.json`, which
takes precedence over a stored entry of the same name at the directory. Entries and resolved
targets carry an explicit `writable` designation (off by default); resolution propagates it from
the stored entry, and the synthetic `.metadata.json` target is always non-writable. Entries and
resolved targets also carry an optional symbolic-link target (`symlinkTarget`, absent by default),
which resolution propagates from the stored entry; a directory listing reports a stored entry with
a symlink target as `EntryKind.symlink`, while the synthetic `.metadata.json` target has no
symlink target. Entries and resolved targets also carry an optional hard-link group identifier
(`linkGroup`, absent by default): entries in the same link group share node content, attributes,
policy, and writability updates, and resolution propagates the group identifier from the stored
entry while the synthetic `.metadata.json` target has no link group. Entries and resolved targets
also carry per-node extended attributes (`xattrs`, empty by default) as raw byte name/value pairs
kept sorted ascending by byte-lexicographic name with unique names; resolution propagates the
stored entry's extended attributes, `updateLinkGroup` keeps link-group members synchronized, and
the synthetic `.metadata.json` target has no extended attributes. `xattrLookup?`, `xattrSet`,
`xattrRemove`, and `normalizeXattrs` provide the pure sorted extended-attribute list operations,
and `isMetadataTarget`/`Snapshot.isMetadataTarget` report whether a logical path names a stored
directory's synthetic metadata target. `setAliasGroup` declaratively sets or replaces a hard-link
group's membership from logical member paths: every member is validated before any mutation
(non-normal paths are `.inval`, synthetic `.metadata.json` targets `.rofs`, missing effective
entries `.noent`, and directories `.isdir`), resolved through remaps with shadow precedence,
deduplicated by storage path, and synchronized to the first member's canonical kind, attributes,
open policy, content version, writability, symlink target, and extended attributes with
`linkGroup` assigned and `attr.nlink` equal to the effective member count, while stale prior
effective members of the group are cleared to no link group and nlink one; affected caches are
invalidated. Effective grouped non-directory entries derive `attr.nlink` from the count of
effective (shadow-over-base) non-directory stored members of their group when that count is at
least two, while a sole member retains its authored nlink; directories are never members, never
count toward a group, and have their link group suppressed in resolution and snapshots.
`updateLinkGroup` applies a pure entry update to every effective non-directory stored entry in
one link group across the base and shadow lists (directories are excluded) and drops the cache
entries at every affected storage path.

Resolution reports the target node kind, attributes, effective open policy, and writable flag
together with the cache-miss action the caller must satisfy: fetching a backing file, generating
a directory's metadata, or nothing when a matching cache entry is already present. Setup and
removal operations maintain the entry, remap, metadata, policy, and cache lists and drop the
cache entries they invalidate. Public effective-entry and mutation helpers observe and update
state at exact storage paths: `findEntry?` reads the effective entry with shadow-over-base
precedence; `updateEntry` replaces the effective entry, preferring the shadow list when it holds
one, and invalidates that path's cache across every scope; `createEntry` adds or replaces a base
entry and invalidates caches at or under that path; `removeEntry` removes the exact path from
both base and shadow lists and invalidates that path's cache; `removeSubtree` removes entries and
metadata at or below a path and invalidates caches under it; `movePath` rewrites entry and
metadata paths under an old prefix to a new prefix and invalidates caches at or under either
prefix.

An immutable per-scope `Snapshot` indexes the effective stored entries in sorted per-directory
child arrays, so indexed lookup, resolution, and listing binary-search one directory at a time
and observe their traversal work as plain counters; its indexed semantics match the static
resolution and listing operations for the same state and scope. Refreshing a snapshot against a
desired provider state is atomic: it returns a new snapshot with a monotone generation and a
report of added, changed, and removed paths (including each directory's synthetic
`.metadata.json` path when its metadata changed), rebuilt directories and copied entry slots, and
invalidated cache paths in the snapshot's scope. An unchanged refresh returns the same snapshot
value and generation with zero rebuilt directories and copied entries, a changed path rebuilds
only its ancestor directory chain while sharing untouched subtrees, and cache entries are dropped
only for changed or removed paths. Cache fills are generation-checked: a fill whose observed
generation differs from the snapshot's generation is rejected unchanged, and an accepted fill
records that generation for later version- and generation-checked cache hits.

The module is pure: it imports only `Fuse.Projection`, performs no `IO`, reads no clock, and
touches no backend, device, or mount.
-/

namespace Fuse

namespace Provider

/-- A logical path as a list of path components; the root path is the empty list. -/
abbrev Path := List String

namespace Path

/-- A path is normal when every component is non-empty and is neither `.` nor `..`. The root
path is normal. -/
def isNormal (p : Path) : Bool :=
  p.all (fun component => component != "" && component != "." && component != "..")

/-- Component-wise prefix: `pre` is a prefix of `path` when every component of `pre` matches
the corresponding leading component of `path`. An empty `pre` is a prefix of every path. -/
def isPrefix (pre path : Path) : Bool :=
  match pre, path with
  | [], _ => true
  | _ :: _, [] => false
  | a :: preRest, b :: pathRest => a == b && isPrefix preRest pathRest

end Path

/-- The caller's user scope, read from a request header. User-scoped metadata and the synthetic
`.metadata.json` virtual file are keyed and owned by this scope. -/
structure UserScope where
  uid : UInt32
  gid : UInt32
  deriving Repr, BEq, Inhabited

/-- Project a request header's user identity into a `UserScope`. -/
def UserScope.ofHeader (h : Fuse.InHeader) : UserScope :=
  { uid := h.uid, gid := h.gid }

/-- The name of the synthetic per-directory metadata virtual file. -/
def metadataFileName : String := ".metadata.json"

/-- Versioned metadata entries for one user scope and storage directory. -/
structure Metadata where
  version : UInt64
  entries : List (String × String)
  deriving Repr, BEq, Inhabited

private def insertJsonEntry (entry : String × String) :
    List (String × String) → List (String × String)
  | [] => [entry]
  | existing :: rest =>
    match String.compare entry.1 existing.1 with
    | .lt => entry :: existing :: rest
    | _ => existing :: insertJsonEntry entry rest

private def sortJsonEntries (entries : List (String × String)) :
    List (String × String) :=
  entries.foldl (fun acc entry => insertJsonEntry entry acc) []

private def escapeJson (s : String) : String :=
  String.ofList (s.toList.flatMap fun c =>
    if c == '\\' then ['\\', '\\']
    else if c == '"' then ['\\', '"']
    else [c])

/-- Render metadata as compact UTF-8 JSON of the form
`{"version":<decimal>,"entries":[["<key>","<value>"],...]}`. Entries are sorted ascending by
key (`String.compare`), and backslashes and double quotes are escaped in keys and values. Equal
metadata values always render to byte-identical arrays. -/
def Metadata.renderJson (m : Metadata) : ByteArray :=
  let sorted := sortJsonEntries m.entries
  let renderedEntries := String.intercalate "," (sorted.map fun pair =>
    "[\"" ++ escapeJson pair.1 ++ "\",\"" ++ escapeJson pair.2 ++ "\"]")
  let rendered :=
    "{\"version\":" ++ toString m.version ++
    ",\"entries\":[" ++ renderedEntries ++ "]}"
  rendered.toUTF8

/-- Metadata bound to a user scope and a storage directory path. -/
structure MetadataRecord where
  scope : UserScope
  path : Path
  metadata : Metadata
  deriving Repr, BEq, Inhabited

/-- A prefix remap rule: a logical path component-wise beginning with `source` rewrites to
`target` followed by the remaining components. -/
structure RemapRule where
  source : Path
  target : Path
  deriving Repr, BEq, Inhabited

/-- Apply the first rule whose `source` is a component-wise prefix of `path`, yielding
`target ++ remaining`. Rules are never chained; a path matching no rule is returned
unchanged. -/
def applyRemap (rules : List RemapRule) (path : Path) : Path :=
  match rules with
  | [] => path
  | rule :: rest =>
    if Path.isPrefix rule.source path then
      rule.target ++ path.drop rule.source.length
    else
      applyRemap rest path

private def reprBytes (b : ByteArray) : String :=
  "[" ++ String.intercalate ", " (b.toList.map (fun x => toString x.toNat)) ++ "]"

private def reprSymlinkTarget (target : Option ByteArray) : String :=
  match target with
  | none => "none"
  | some bytes => "some " ++ reprBytes bytes

private def reprXattrs (xattrs : List (ByteArray × ByteArray)) : String :=
  "[" ++ String.intercalate ", " (xattrs.map (fun pair =>
    "(" ++ reprBytes pair.1 ++ ", " ++ reprBytes pair.2 ++ ")")) ++ "]"

private def compareByteList : List UInt8 → List UInt8 → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | a :: as, b :: bs =>
    if a < b then .lt
    else if a > b then .gt
    else compareByteList as bs

/-- Byte-lexicographic comparison of two raw byte strings: a proper prefix sorts before the
longer string, and equal bytes compare `.eq`. -/
def compareByteArrays (a b : ByteArray) : Ordering :=
  compareByteList a.toList b.toList

private def insertXattrSorted (pair : ByteArray × ByteArray) :
    List (ByteArray × ByteArray) → List (ByteArray × ByteArray)
  | [] => [pair]
  | existing :: rest =>
    match compareByteArrays pair.1 existing.1 with
    | .lt => pair :: existing :: rest
    | .eq => pair :: rest
    | .gt => existing :: insertXattrSorted pair rest

/-- Sort extended-attribute pairs ascending by byte-lexicographic name and keep one value per
name (the last occurrence in the input), yielding the canonical stored form. -/
def normalizeXattrs (xattrs : List (ByteArray × ByteArray)) :
    List (ByteArray × ByteArray) :=
  xattrs.foldl (fun acc pair => insertXattrSorted pair acc) []

/-- Look up the value stored for an extended-attribute name, if present. -/
def xattrLookup? (xattrs : List (ByteArray × ByteArray)) (name : ByteArray) :
    Option ByteArray :=
  (xattrs.find? (fun pair => pair.1 == name)).map (fun pair => pair.2)

/-- Store `value` under `name`, replacing any prior value and keeping the list sorted by
byte-lexicographic name with unique names. -/
def xattrSet (xattrs : List (ByteArray × ByteArray)) (name value : ByteArray) :
    List (ByteArray × ByteArray) :=
  insertXattrSorted (name, value) (normalizeXattrs xattrs)

/-- Remove any extended attribute stored under `name`, keeping the remaining list sorted by
byte-lexicographic name with unique names. -/
def xattrRemove (xattrs : List (ByteArray × ByteArray)) (name : ByteArray) :
    List (ByteArray × ByteArray) :=
  (normalizeXattrs xattrs).filter (fun pair => pair.1 != name)

/-- A stored entry at a storage path: its kind, attributes, its default open policy, its
per-path content version, opt-in writability (default off; only writable entries accept
write-intent opens or content mutation), its optional symbolic-link target (absent by default; a
stored entry whose target is present is reported as `EntryKind.symlink`), its per-node extended
attributes (raw byte name/value pairs sorted by byte-lexicographic name with unique names; empty
by default), and its optional hard-link group identifier (absent by default; entries sharing a
group are updated together). The content version defaults to `0` so existing entry constructions
remain valid. -/
structure Entry where
  path : Path
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy := .mode
  contentVersion : UInt64 := 0
  writable : Bool := false
  symlinkTarget : Option ByteArray := none
  xattrs : List (ByteArray × ByteArray) := []
  linkGroup : Option UInt64 := none
  deriving BEq, Inhabited

instance : Repr Entry where
  reprPrec entry _ :=
    "Entry.mk " ++ repr entry.path ++ " " ++ repr entry.kind ++ " " ++ repr entry.attr ++
      " " ++ repr entry.openPolicy ++ " " ++ repr entry.contentVersion ++ " " ++
      repr entry.writable ++ " " ++ reprSymlinkTarget entry.symlinkTarget ++ " " ++
      reprXattrs entry.xattrs ++ " " ++ repr entry.linkGroup

/-- The effective content version of a stored entry: a virtual entry carrying content reports
the content's version when its explicit `contentVersion` is the default `0`; every other entry
reports its explicit content version. -/
def Entry.effectiveVersion (entry : Entry) : UInt64 :=
  match entry.kind with
  | .virtual content =>
    if entry.contentVersion == 0 then content.version else entry.contentVersion
  | _ => entry.contentVersion

/-- A per-path open-policy override, keyed by exact storage path. -/
structure PolicyRecord where
  path : Path
  policy : OpenPolicy
  deriving Repr, BEq, Inhabited

/-- A cache entry for one user scope and storage path, carrying the version the caller cached
when a version applies and the snapshot generation at which the fill was accepted. The generation
defaults to `0` so existing static constructions and checks remain valid. -/
structure CacheEntry where
  scope : UserScope
  path : Path
  version : UInt64
  generation : UInt64 := 0
  deriving Repr, BEq, Inhabited

/-- The action a caller must take for a resolved target when its content is not cached. -/
inductive CacheMissAction where
  | none
  | fetchBacking (path : Path) (backingId : Int32) (size : UInt64)
  | generateMetadata (scope : UserScope) (dir : Path)
  deriving Repr, BEq, Inhabited

/-- A resolved target: node kind, attributes, effective open policy, writability, optional
symbolic-link target, extended attributes, and optional hard-link group identifier propagated
from the stored entry (writability is always false, the symlink target absent, the extended
attributes empty, and the link group absent for the synthetic `.metadata.json` target). -/
structure ResolvedTarget where
  kind : NodeKind
  attr : NodeAttr
  openPolicy : OpenPolicy
  writable : Bool := false
  symlinkTarget : Option ByteArray := none
  xattrs : List (ByteArray × ByteArray) := []
  linkGroup : Option UInt64 := none
  deriving BEq, Inhabited

instance : Repr ResolvedTarget where
  reprPrec target _ :=
    "ResolvedTarget.mk " ++ repr target.kind ++ " " ++ repr target.attr ++ " " ++
      repr target.openPolicy ++ " " ++ repr target.writable ++ " " ++
      reprSymlinkTarget target.symlinkTarget ++ " " ++ reprXattrs target.xattrs ++ " " ++
      repr target.linkGroup

/-- The outcome of resolving a logical path for a user scope. -/
inductive Resolution where
  | found (target : ResolvedTarget) (miss : CacheMissAction)
  | pending (miss : CacheMissAction)
  | notFound
  deriving Repr, BEq, Inhabited

/-- The kind reported for a directory listing entry. A stored entry carrying a symbolic-link
target is reported as `symlink`. -/
inductive EntryKind where
  | directory
  | backing
  | virtual
  | symlink
  deriving Repr, BEq, Inhabited

/-- One directory listing entry: its child name and kind. -/
structure DirEntry where
  name : String
  kind : EntryKind
  deriving Repr, BEq, Inhabited

/-- Pure provider state: base and shadow entries, remap rules, user-scoped metadata, policy
overrides, and cache entries. -/
structure State where
  baseEntries : List Entry := []
  shadowEntries : List Entry := []
  remaps : List RemapRule := []
  metadata : List MetadataRecord := []
  policies : List PolicyRecord := []
  cache : List CacheEntry := []
  deriving Repr, BEq, Inhabited

private def isDirectoryKind : NodeKind → Bool
  | .directory => true
  | _ => false

private def findStoredEntry (state : State) (storagePath : Path) : Option Entry :=
  match state.shadowEntries.find? (fun entry => entry.path == storagePath) with
  | some entry => some entry
  | none => state.baseEntries.find? (fun entry => entry.path == storagePath)

/-- The effective stored entries: shadow entries take precedence over base entries at the same
storage path. -/
private def effectiveStoredEntries (state : State) : List Entry :=
  if state.shadowEntries.isEmpty then
    state.baseEntries
  else
    let shadowPaths := state.shadowEntries.map (fun entry => entry.path)
    state.shadowEntries ++
      state.baseEntries.filter (fun entry =>
        !shadowPaths.any (fun path => path == entry.path))

/-- Build the sorted `linkGroup → effective member count` table for the effective stored entries
in one pass over a sorted group list, so snapshot construction does not rescan all entries per
grouped entry. Only effective non-directory entries contribute. -/
private def buildGroupCounts (entries : List Entry) : Array (UInt64 × Nat) :=
  let groups :=
    entries.filterMap fun entry =>
      if isDirectoryKind entry.kind then none else entry.linkGroup
  let sorted := groups.mergeSort (fun a b => a ≤ b)
  let rec go (remaining : List UInt64) (current : Option (UInt64 × Nat))
      (acc : Array (UInt64 × Nat)) : Array (UInt64 × Nat) :=
    match remaining with
    | [] =>
      match current with
      | none => acc
      | some pair => acc.push pair
    | group :: rest =>
      match current with
      | none => go rest (some (group, 1)) acc
      | some (currentGroup, count) =>
        if currentGroup == group then
          go rest (some (currentGroup, count + 1)) acc
        else
          go rest (some (group, 1)) (acc.push (currentGroup, count))
  go sorted none #[]

/-- Binary search the sorted group count table. -/
private def groupCountLookup (counts : Array (UInt64 × Nat)) (linkGroup : UInt64) : Nat :=
  let rec go (lo hi : Nat) : Nat :=
    if lo < hi then
      let mid := lo + (hi - lo) / 2
      match counts[mid]? with
      | none => 0
      | some (group, count) =>
        if group == linkGroup then count
        else if linkGroup < group then go lo mid
        else go (mid + 1) hi
    else 0
  go 0 counts.size

/-- Normalize an effective entry given the precomputed group count table: directory entries
suppress any raw link group and keep their authored attributes, while grouped non-directory
entries derive their nlink from the effective member count. -/
private def normalizeEntryWith (counts : Array (UInt64 × Nat)) (entry : Entry) : Entry :=
  if isDirectoryKind entry.kind then
    { entry with linkGroup := none }
  else
    match entry.linkGroup with
    | none => entry
    | some linkGroup =>
      let count := groupCountLookup counts linkGroup
      if count ≥ 2 then
        { entry with attr := { entry.attr with nlink := UInt32.ofNat count } }
      else
        entry

/-- The effective stored entries in normalized form (shadow precedence, directory link-group
suppression, and derived grouped nlink), with a single grouping pass. -/
private def normalizedEffectiveEntries (state : State) : List Entry :=
  let effective := effectiveStoredEntries state
  let counts := buildGroupCounts effective
  effective.map (normalizeEntryWith counts)

/-- Count effective non-directory stored entries in `linkGroup` without materializing the
normalized effective list; used by single-entry resolution so a state without a snapshot does not
pay a whole-state grouping pass for an ungrouped or directory entry, and pays one linear pass
rather than a per-group rescan for a grouped entry. -/
private def groupMemberCountInState (state : State) (linkGroup : UInt64) : Nat :=
  let isMember (entry : Entry) : Bool :=
    entry.linkGroup == some linkGroup && !isDirectoryKind entry.kind
  let shadowMatches :=
    state.shadowEntries.foldl (fun count entry => if isMember entry then count + 1 else count) 0
  let baseMatches :=
    if state.shadowEntries.isEmpty then
      state.baseEntries.foldl (fun count entry => if isMember entry then count + 1 else count) 0
    else
      let shadowPaths := state.shadowEntries.map (fun entry => entry.path)
      state.baseEntries.foldl (fun count entry =>
        if isMember entry && !shadowPaths.any (fun path => path == entry.path) then
          count + 1
        else count) 0
  shadowMatches + baseMatches

/-- Normalize one effective stored entry against the whole state, using the targeted group count
for a grouped leaf entry and no scan for ungrouped or directory entries. -/
private def normalizeEntryInState (state : State) (entry : Entry) : Entry :=
  if isDirectoryKind entry.kind then
    { entry with linkGroup := none }
  else
    match entry.linkGroup with
    | none => entry
    | some linkGroup =>
      let count := groupMemberCountInState state linkGroup
      if count ≥ 2 then
        { entry with attr := { entry.attr with nlink := UInt32.ofNat count } }
      else
        entry

private def findMetadata? (state : State) (scope : UserScope) (dir : Path) :
    Option Metadata :=
  match state.metadata.find? (fun record => record.scope == scope && record.path == dir) with
  | some record => some record.metadata
  | none => none

private def findPolicy? (state : State) (storagePath : Path) : Option OpenPolicy :=
  match state.policies.find? (fun record => record.path == storagePath) with
  | some record => some record.policy
  | none => none

private def findCache? (state : State) (scope : UserScope) (storagePath : Path) :
    Option CacheEntry :=
  state.cache.find? (fun entry => entry.scope == scope && entry.path == storagePath)

private def metadataParent? (storagePath : Path) : Option Path :=
  match storagePath.reverse with
  | [] => none
  | name :: revRest =>
    if name == metadataFileName then
      some revRest.reverse
    else
      none

/-- Whether `logicalPath` maps to the synthetic `.metadata.json` namespace of a stored directory:
its remapped storage path is a direct `.metadata.json` child of a stored directory entry. Such a
path resolves to the generated metadata file (or awaits generation when that metadata is absent),
never to a stored entry at the same storage path. -/
def isMetadataTarget (state : State) (logicalPath : Path) : Bool :=
  if !Path.isNormal logicalPath then
    false
  else
    let storagePath := applyRemap state.remaps logicalPath
    match metadataParent? storagePath with
    | some parent =>
      match findStoredEntry state parent with
      | some parentEntry => isDirectoryKind parentEntry.kind
      | none => false
    | none => false

private def resolveStored (state : State) (scope : UserScope)
    (storagePath : Path) : Resolution :=
  match findStoredEntry state storagePath with
  | none => .notFound
  | some rawEntry =>
    let entry := normalizeEntryInState state rawEntry
    let effectivePolicy :=
      match findPolicy? state storagePath with
      | some policy => policy
      | none => entry.openPolicy
    let target : ResolvedTarget :=
      { kind := entry.kind
        attr := entry.attr
        openPolicy := effectivePolicy
        writable := entry.writable
        symlinkTarget := entry.symlinkTarget
        xattrs := entry.xattrs
        linkGroup := entry.linkGroup }
    let miss : CacheMissAction :=
      match entry.kind with
      | .backing backingId =>
        match findCache? state scope storagePath with
        | some _ => .none
        | none => .fetchBacking storagePath backingId entry.attr.size
      | .directory => .none
      | .virtual _ => .none
    .found target miss

/-- Resolve a logical path for a user scope. Non-normal paths resolve to `.notFound`. A
remapped storage path in a directory whose synthetic `.metadata.json` applies resolves to the
synthetic virtual file when metadata exists (`.pending (.generateMetadata ...)` when absent),
shadowing any stored entry of that name. Otherwise the shadow entry list is searched before the
base entry list, and the effective open policy is the policy record for the exact storage path
if present, else the entry's own policy. -/
def resolve (state : State) (scope : UserScope) (path : Path) : Resolution :=
  if !Path.isNormal path then
    .notFound
  else
    let storagePath := applyRemap state.remaps path
    match metadataParent? storagePath with
    | some parent =>
      match findStoredEntry state parent with
      | some parentEntry =>
        if isDirectoryKind parentEntry.kind then
          match findMetadata? state scope parent with
          | none => .pending (.generateMetadata scope parent)
          | some metadata =>
            let content : VirtualContent :=
              { version := metadata.version, data := Metadata.renderJson metadata }
            let attr : NodeAttr :=
              { ino := 0
                size := content.size
                mode := 0x124
                nlink := 1
                uid := scope.uid
                gid := scope.gid
                mtime := metadata.version
                mtimeNsec := 0 }
            let effectivePolicy :=
              match findPolicy? state storagePath with
              | some policy => policy
              | none => .mode
            let miss : CacheMissAction :=
              match findCache? state scope storagePath with
              | some cached =>
                if cached.version == metadata.version then
                  .none
                else
                  .generateMetadata scope parent
              | none => .generateMetadata scope parent
            let target : ResolvedTarget :=
              { kind := .virtual content
                attr := attr
                openPolicy := effectivePolicy
                writable := false }
            .found target miss
        else
          resolveStored state scope storagePath
      | none => resolveStored state scope storagePath
    | none => resolveStored state scope storagePath

private def entryKindOf (entry : Entry) : EntryKind :=
  match entry.symlinkTarget with
  | some _ => .symlink
  | none =>
    match entry.kind with
    | .directory => .directory
    | .backing _ => .backing
    | .virtual _ => .virtual

private def directChildName? (storageDir : Path) (entryPath : Path) : Option String :=
  if Path.isPrefix storageDir entryPath then
    match entryPath.drop storageDir.length with
    | [name] => some name
    | _ => none
  else
    none

private def collectChildren (storageDir : Path) (entries : List Entry)
    (acc : List DirEntry) : List DirEntry :=
  match entries with
  | [] => acc
  | entry :: rest =>
    match directChildName? storageDir entry.path with
    | some name =>
      if acc.any (fun child => child.name == name) then
        collectChildren storageDir rest acc
      else
        collectChildren storageDir rest
          (acc ++ [{ name := name, kind := entryKindOf entry }])
    | none => collectChildren storageDir rest acc

private def insertDirEntry (entry : DirEntry) (entries : List DirEntry) : List DirEntry :=
  match entries with
  | [] => [entry]
  | existing :: rest =>
    match String.compare entry.name existing.name with
    | .gt => existing :: insertDirEntry entry rest
    | _ => entry :: existing :: rest

private def sortDirEntries (entries : List DirEntry) : List DirEntry :=
  entries.foldl (fun acc entry => insertDirEntry entry acc) []

/-- List the direct children of a logical directory path. A non-normal path is `.error .noent`;
a missing remapped storage directory is `.error .noent` and a non-directory is
`.error .notdir`. Children are the union of shadow and base entries directly under the storage
directory with shadow winning for the same child name, plus the synthetic `.metadata.json`
virtual entry (shadowing any stored child of that name), sorted ascending by name
(`String.compare`). -/
def list (state : State) (logicalDir : Path) : Except Errno (List DirEntry) :=
  if !Path.isNormal logicalDir then
    .error .noent
  else
    let storageDir := applyRemap state.remaps logicalDir
    match findStoredEntry state storageDir with
    | none => .error .noent
    | some dirEntry =>
      if !isDirectoryKind dirEntry.kind then
        .error .notdir
      else
        let shadowChildren := collectChildren storageDir state.shadowEntries []
        let allChildren := collectChildren storageDir state.baseEntries shadowChildren
        let withoutMetadata := allChildren.filter (fun child => child.name != metadataFileName)
        let entries :=
          withoutMetadata ++ [{ name := metadataFileName, kind := EntryKind.virtual }]
        .ok (sortDirEntries entries)

/-- Observe the effective stored entry at an exact storage path, with shadow entries taking
precedence over base entries. -/
def findEntry? (state : State) (storagePath : Path) : Option Entry :=
  findStoredEntry state storagePath

private def replaceEntryAt (path : Path) (entry : Entry) : List Entry → List Entry
  | [] => []
  | existing :: rest =>
    if existing.path == path then entry :: rest else existing :: replaceEntryAt path entry rest

/-- Replace the effective stored entry at `entry.path` in place, preferring the shadow list when
it holds an entry there and the base list otherwise, and drop all cache entries at that path
across every scope. -/
def updateEntry (state : State) (entry : Entry) : State :=
  let path := entry.path
  let hasShadow := state.shadowEntries.any (fun existing => existing.path == path)
  let shadowEntries :=
    if hasShadow then replaceEntryAt path entry state.shadowEntries
    else state.shadowEntries
  let baseEntries :=
    if hasShadow then
      state.baseEntries
    else if state.baseEntries.any (fun existing => existing.path == path) then
      replaceEntryAt path entry state.baseEntries
    else
      state.baseEntries ++ [entry]
  { state with
    shadowEntries := shadowEntries
    baseEntries := baseEntries
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Apply `f` to every effective non-directory stored entry whose `linkGroup` is `some linkGroup`,
preserving shadow-over-base precedence: an entry is effective when no shadow entry at the same
path hides it, and directories never participate even when a raw entry carries a group. Cache
entries at every affected storage path are dropped across every scope. -/
def updateLinkGroup (state : State) (linkGroup : UInt64) (f : Entry → Entry) : State :=
  let hasGroup (entry : Entry) : Bool :=
    entry.linkGroup == some linkGroup && !isDirectoryKind entry.kind
  let shadowPaths := state.shadowEntries.map (fun entry => entry.path)
  let effectiveBase (entry : Entry) : Bool :=
    hasGroup entry && !shadowPaths.any (fun path => path == entry.path)
  let affected :=
    (state.shadowEntries.filter hasGroup).map (fun entry => entry.path) ++
      (state.baseEntries.filter effectiveBase).map (fun entry => entry.path)
  let shadowEntries := state.shadowEntries.map (fun entry =>
    if hasGroup entry then f entry else entry)
  let baseEntries := state.baseEntries.map (fun entry =>
    if effectiveBase entry then f entry else entry)
  { state with
    shadowEntries := shadowEntries
    baseEntries := baseEntries
    cache := state.cache.filter (fun cached =>
      !affected.any (fun path => path == cached.path)) }

/-- Validate one logical alias member: non-normal paths are `.inval`, synthetic `.metadata.json`
targets `.rofs`, missing effective entries `.noent`, and directories `.isdir`; otherwise return
its remapped storage path and effective stored entry. -/
private def resolveAliasMember (state : State) (logicalPath : Path) :
    Except Errno (Path × Entry) :=
  if !Path.isNormal logicalPath then
    .error .inval
  else if isMetadataTarget state logicalPath then
    .error .rofs
  else
    let storagePath := applyRemap state.remaps logicalPath
    match findStoredEntry state storagePath with
    | none => .error .noent
    | some entry =>
      if isDirectoryKind entry.kind then
        .error .isdir
      else
        .ok (storagePath, entry)

/-- Validate and resolve every member in declaration order, deduplicating storage paths while
preserving the first occurrence. -/
private def collectAliasMembers (state : State) (members : List Path) :
    Except Errno (List (Path × Entry)) :=
  let rec go (remaining : List Path) (acc : List (Path × Entry)) :
      Except Errno (List (Path × Entry)) :=
    match remaining with
    | [] => .ok acc.reverse
    | member :: rest =>
      match resolveAliasMember state member with
      | .error errno => .error errno
      | .ok found =>
        if acc.any (fun item => item.1 == found.1) then
          go rest acc
        else
          go rest (found :: acc)
  go members []

/-- Declaratively set or replace the members of hard-link group `linkGroup` from logical member
paths. Every member is validated before any mutation (non-normal `.inval`, synthetic
`.metadata.json` `.rofs`, missing `.noent`, directory `.isdir`); duplicate logical names mapping
to the same storage path deduplicate in declaration order, and the first effective member is
canonical. Each effective member's stored entry keeps its own path and receives the canonical
kind, attributes (with `attr.nlink` equal to the effective member count), open policy, content
version, writability, symlink target, and extended attributes together with `linkGroup`, while
stale prior effective non-directory members of the group not in the new list are cleared to
`linkGroup := none` and `attr.nlink := 1`. An empty member list clears all effective members of
the group. Every affected storage path's cache entries are dropped across all scopes. -/
def setAliasGroup (state : State) (linkGroup : UInt64) (members : List Path) :
    Except Errno State :=
  match collectAliasMembers state members with
  | .error errno => .error errno
  | .ok selected =>
    match selected with
    | [] =>
      let stale :=
        (effectiveStoredEntries state).filter (fun entry =>
          entry.linkGroup == some linkGroup && !isDirectoryKind entry.kind)
      let cleared := stale.foldl (fun current entry =>
        updateEntry current
          { entry with
            attr := { entry.attr with nlink := 1 }
            linkGroup := none })
        state
      .ok cleared
    | (_, canonical) :: _ =>
      let count : UInt32 := UInt32.ofNat selected.length
      let memberPaths := selected.map (fun item => item.1)
      let updated := selected.foldl (fun current item =>
        let synced : Entry :=
          { canonical with
            path := item.1
            attr := { canonical.attr with nlink := count }
            linkGroup := some linkGroup }
        updateEntry current synced) state
      let stale :=
        (effectiveStoredEntries updated).filter (fun entry =>
          entry.linkGroup == some linkGroup && !isDirectoryKind entry.kind &&
            !memberPaths.any (fun path => path == entry.path))
      let cleared := stale.foldl (fun current entry =>
        updateEntry current
          { entry with
            attr := { entry.attr with nlink := 1 }
            linkGroup := none })
        updated
      .ok cleared

/-- A path is at or below a prefix when the prefix is component-wise a prefix of the path. -/
private def atOrBelow (pre path : Path) : Bool :=
  Path.isPrefix pre path

/-- Add a base entry at `entry.path`, replacing any base entry at that exact path, and drop all
cache entries at or under that path across every scope. -/
def createEntry (state : State) (entry : Entry) : State :=
  { state with
    baseEntries :=
      state.baseEntries.filter (fun existing => existing.path != entry.path) ++ [entry]
    cache := state.cache.filter (fun cached => !atOrBelow entry.path cached.path) }

/-- Remove any base and shadow entries at the exact `path` and drop all cache entries at that
path across every scope. -/
def removeEntry (state : State) (path : Path) : State :=
  { state with
    baseEntries := state.baseEntries.filter (fun entry => entry.path != path)
    shadowEntries := state.shadowEntries.filter (fun entry => entry.path != path)
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Remove every base and shadow entry at `pre` or below, every metadata record for that path
or below, and every cache entry at or under that path across all scopes. -/
def removeSubtree (state : State) (pre : Path) : State :=
  { state with
    baseEntries := state.baseEntries.filter (fun entry => !atOrBelow pre entry.path)
    shadowEntries := state.shadowEntries.filter (fun entry => !atOrBelow pre entry.path)
    metadata := state.metadata.filter (fun record => !atOrBelow pre record.path)
    cache := state.cache.filter (fun cached => !atOrBelow pre cached.path) }

private def rewritePrefix (oldPrefix newPrefix path : Path) : Path :=
  if atOrBelow oldPrefix path then
    newPrefix ++ path.drop oldPrefix.length
  else
    path

/-- Move every base and shadow entry at `oldPrefix` or below to the corresponding path under
`newPrefix`, preserving list order and precedence, rewrite metadata record paths under
`oldPrefix` the same way, and drop every cache entry at or under either prefix across all
scopes. Policy records stay keyed to their existing storage paths. -/
def movePath (state : State) (oldPrefix newPrefix : Path) : State :=
  let moveEntry (entry : Entry) : Entry :=
    { entry with path := rewritePrefix oldPrefix newPrefix entry.path }
  let moveMetadata (record : MetadataRecord) : MetadataRecord :=
    { record with path := rewritePrefix oldPrefix newPrefix record.path }
  let keepCache (cached : CacheEntry) : Bool :=
    !(atOrBelow oldPrefix cached.path || atOrBelow newPrefix cached.path)
  { state with
    baseEntries := state.baseEntries.map moveEntry
    shadowEntries := state.shadowEntries.map moveEntry
    metadata := state.metadata.map moveMetadata
    cache := state.cache.filter keepCache }

/-- Replace any base entry at `entry.path` with `entry` appended at the end of the base list,
and drop all cache entries at that path. -/
def putBaseEntry (state : State) (entry : Entry) : State :=
  { state with
    baseEntries :=
      state.baseEntries.filter (fun existing => existing.path != entry.path) ++ [entry]
    cache := state.cache.filter (fun cached => cached.path != entry.path) }

/-- Replace any shadow entry at `entry.path` with `entry` at the head of the shadow list, and
drop all cache entries at that path. -/
def putShadowEntry (state : State) (entry : Entry) : State :=
  { state with
    shadowEntries :=
      entry :: state.shadowEntries.filter (fun existing => existing.path != entry.path)
    cache := state.cache.filter (fun cached => cached.path != entry.path) }

/-- Append a remap rule and clear every cache entry, since logical-to-storage mapping changed. -/
def addRemap (state : State) (rule : RemapRule) : State :=
  { state with
    remaps := state.remaps ++ [rule]
    cache := [] }

/-- Remove every remap rule equal in value to `rule`, preserving the order of the remaining
rules, and clear every cache entry since logical-to-storage mapping may have changed. -/
def removeRemap (state : State) (rule : RemapRule) : State :=
  { state with
    remaps := state.remaps.filter (fun existing => existing != rule)
    cache := [] }

/-- Replace any metadata record for `(scope, dir)` with the supplied metadata appended to the
metadata list, and drop the cache entry for `(scope, dir ++ [metadataFileName])`. -/
def putMetadata (state : State) (scope : UserScope) (dir : Path) (metadata : Metadata) :
    State :=
  let record : MetadataRecord := { scope := scope, path := dir, metadata := metadata }
  { state with
    metadata :=
      state.metadata.filter (fun existing =>
        !(existing.scope == scope && existing.path == dir)) ++ [record]
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == dir ++ [metadataFileName])) }

/-- Remove every metadata record for `(scope, dir)` and drop only the cache entry for
`(scope, dir ++ [metadataFileName])`. -/
def removeMetadata (state : State) (scope : UserScope) (dir : Path) : State :=
  { state with
    metadata :=
      state.metadata.filter (fun existing =>
        !(existing.scope == scope && existing.path == dir))
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == dir ++ [metadataFileName])) }

/-- Replace any policy record for `path` with the supplied policy appended to the policy list,
and drop all cache entries at that path for every scope. -/
def putPolicy (state : State) (path : Path) (policy : OpenPolicy) : State :=
  let record : PolicyRecord := { path := path, policy := policy }
  { state with
    policies :=
      state.policies.filter (fun existing => existing.path != path) ++ [record]
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Remove every policy record for `path` and drop all cache entries at that path for every
scope. -/
def removePolicy (state : State) (path : Path) : State :=
  { state with
    policies := state.policies.filter (fun existing => existing.path != path)
    cache := state.cache.filter (fun cached => cached.path != path) }

/-- Record that `(scope, path)` is cached at `version`, replacing any existing cache entry for
that scope and path. -/
def markCached (state : State) (scope : UserScope) (path : Path) (version : UInt64) :
    State :=
  let entry : CacheEntry := { scope := scope, path := path, version := version }
  { state with
    cache :=
      entry :: state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == path)) }

/-- Remove the cache entry for `(scope, path)`. -/
def invalidate (state : State) (scope : UserScope) (path : Path) : State :=
  { state with
    cache :=
      state.cache.filter (fun cached =>
        !(cached.scope == scope && cached.path == path)) }

/-- Remove every cache entry for `scope`, leaving other scopes' cache entries untouched. -/
def invalidateScope (state : State) (scope : UserScope) : State :=
  { state with
    cache := state.cache.filter (fun cached => cached.scope != scope) }

/-! ## Immutable per-scope snapshots and the per-directory index -/

/-- Work counters observed from an actual indexed traversal: the number of directory child
arrays probed and the number of stored child entries examined by binary search and direct
listing reads. -/
structure WorkStats where
  directoriesVisited : Nat := 0
  entriesExamined : Nat := 0
  deriving Repr, BEq, Inhabited

mutual
/-- A directory node of the sorted per-directory storage index. Its children are sorted ascending
by component name (`String.compare`), so a lookup binary-searches one directory's children at a
time rather than scanning every entry. -/
inductive DirIndex where
  | node (children : Array DirChild)
  deriving Repr, BEq, Inhabited

/-- One sorted direct child of a directory index node: its component name, the effective stored
entry at that exact path when one exists, and the subtree of deeper entries below it. -/
structure DirChild where
  name : String
  entry? : Option Entry := none
  subtree : DirIndex
  deriving Repr, BEq, Inhabited
end

private def emptyDirIndex : DirIndex := .node #[]

private def comparePath : Path → Path → Ordering
  | [], [] => .eq
  | [], _ => .lt
  | _, [] => .gt
  | a :: as, b :: bs =>
    match String.compare a b with
    | .eq => comparePath as bs
    | other => other

private partial def mergeSortedAux {α : Type} (cmp : α → α → Ordering) (acc : List α) :
    List α → List α → List α
  | [], [] => acc.reverse
  | [], y :: ys => mergeSortedAux cmp (y :: acc) [] ys
  | x :: xs, [] => mergeSortedAux cmp (x :: acc) xs []
  | x :: xs, y :: ys =>
    match cmp x y with
    | .gt => mergeSortedAux cmp (y :: acc) (x :: xs) ys
    | _ => mergeSortedAux cmp (x :: acc) xs (y :: ys)

private partial def mergeSorted {α : Type} (cmp : α → α → Ordering) (a b : List α) :
    List α :=
  mergeSortedAux cmp [] a b

private partial def sortWith {α : Type} (cmp : α → α → Ordering) (items : List α) :
    List α :=
  match items with
  | [] => []
  | [item] => [item]
  | _ =>
    let half := items.length / 2
    mergeSorted cmp (sortWith cmp (items.take half)) (sortWith cmp (items.drop half))

private partial def dedupeSortedByAux {α : Type} (cmp : α → α → Ordering)
    (acc : List α) (prev : Option α) : List α → List α
  | [] => acc.reverse
  | x :: xs =>
    match prev with
    | none => dedupeSortedByAux cmp (x :: acc) (some x) xs
    | some p =>
      match cmp p x with
      | .eq => dedupeSortedByAux cmp acc (some p) xs
      | _ => dedupeSortedByAux cmp (x :: acc) (some x) xs

private def dedupeSortedBy {α : Type} (cmp : α → α → Ordering) (items : List α) :
    List α :=
  dedupeSortedByAux cmp [] none items

private def sortByPath (items : List (Path × Entry)) : List (Path × Entry) :=
  sortWith (fun a b => comparePath a.1 b.1) items

private def sortMetaByPath (items : List (Path × Metadata)) : List (Path × Metadata) :=
  sortWith (fun a b => comparePath a.1 b.1) items

private def sortPathsByPath (paths : List Path) : List Path :=
  sortWith comparePath paths

private partial def groupByHeadSorted :
    List (Path × Entry) → List (String × List (Path × Entry))
  | [] => []
  | (path, entry) :: rest =>
    match path with
    | [] => groupByHeadSorted rest
    | name :: tail =>
      let rec takeSame : List (Path × Entry) →
          List (Path × Entry) × List (Path × Entry)
        | [] => ([], [])
        | (p, e) :: ys =>
          match p with
          | h :: t =>
            if h == name then
              let (same, remaining) := takeSame ys
              ((t, e) :: same, remaining)
            else ([], (p, e) :: ys)
          | [] => ([], (p, e) :: ys)
      let (same, remaining) := takeSame rest
      (name, (tail, entry) :: same) :: groupByHeadSorted remaining

private partial def buildNode (items : List (Path × Entry)) : DirIndex :=
  let groups := groupByHeadSorted items
  let children := groups.map fun group =>
    let name := group.1
    let entries := group.2
    let direct? := entries.find? (fun item => item.1.isEmpty)
    let nested := entries.filter fun item => !item.1.isEmpty
    let subtree :=
      if nested.isEmpty then emptyDirIndex else buildNode nested
    ({ name := name
       entry? := direct?.map (fun item => item.2)
       subtree := subtree } : DirChild)
  DirIndex.node children.toArray

private def buildSnapshotIndex (entries : List Entry) : Option Entry × DirIndex :=
  let rootEntry? := entries.find? (fun entry => entry.path.isEmpty)
  let nested := entries.filterMap fun entry =>
    match entry.path with
    | [] => none
    | path => some (path, entry)
  (rootEntry?, buildNode (sortByPath nested))

private def dirChildren : DirIndex → Array DirChild
  | DirIndex.node children => children

private partial def binarySearchChild (children : Array DirChild) (name : String)
    (lo hi : Nat) (stats : WorkStats) : Option Nat × WorkStats :=
  if lo >= hi then
    (none, stats)
  else
    let mid := lo + (hi - lo) / 2
    let stats := { stats with entriesExamined := stats.entriesExamined + 1 }
    match children[mid]? with
    | none => (none, stats)
    | some child =>
      match String.compare name child.name with
      | .eq => (some mid, stats)
      | .lt => binarySearchChild children name lo mid stats
      | .gt => binarySearchChild children name (mid + 1) hi stats

private partial def locateFrom (node : DirIndex) (path : Path) (stats : WorkStats) :
    Option DirIndex × Option Entry × WorkStats :=
  match path with
  | [] => (some node, none, stats)
  | name :: rest =>
    let stats := { stats with directoriesVisited := stats.directoriesVisited + 1 }
    let children := dirChildren node
    let (idx?, stats) := binarySearchChild children name 0 children.size stats
    match idx? with
    | none => (none, none, stats)
    | some i =>
      match children[i]? with
      | none => (none, none, stats)
      | some child =>
        match rest with
        | [] => (some child.subtree, child.entry?, stats)
        | _ => locateFrom child.subtree rest stats

private def locateNode (root : DirIndex) (rootEntry? : Option Entry) (path : Path)
    (stats : WorkStats) : Option DirIndex × Option Entry × WorkStats :=
  match path with
  | [] => (some root, rootEntry?, stats)
  | _ => locateFrom root path stats

/-- An immutable per-scope snapshot of the provider model: the scope it belongs to, a monotone
generation, an immutable per-directory sorted index of effective stored entries with their
content versions, and the scope's remap, metadata, policy, and cache views. The value is never
mutated; a later refresh installs a new snapshot value atomically. -/
structure Snapshot where
  scope : UserScope
  generation : UInt64 := 0
  root : DirIndex := emptyDirIndex
  rootEntry? : Option Entry := none
  remaps : List RemapRule := []
  metadata : List MetadataRecord := []
  policies : List PolicyRecord := []
  cache : List CacheEntry := []
  deriving Repr, BEq, Inhabited

/-- Build the immutable snapshot for `scope` from a provider state, preserving shadow precedence
over base entries, scope-keyed metadata and cache, remap rules, and policy overrides. Effective
grouped non-directory entries carry derived nlink and directories suppress raw link groups. -/
def Snapshot.ofState (state : State) (scope : UserScope) (generation : UInt64 := 0) :
    Snapshot :=
  let entries := normalizedEffectiveEntries state
  let (rootEntry?, root) := buildSnapshotIndex entries
  { scope := scope
    generation := generation
    root := root
    rootEntry? := rootEntry?
    remaps := state.remaps
    metadata := state.metadata.filter (fun record => record.scope == scope)
    policies := state.policies
    cache := state.cache.filter (fun cached => cached.scope == scope) }

private def snapshotLookupStorageFrom (snap : Snapshot) (storagePath : Path)
    (stats : WorkStats) : Option Entry × WorkStats :=
  let (_, entry?, stats) := locateNode snap.root snap.rootEntry? storagePath stats
  (entry?, stats)

private def snapshotLookupStorage (snap : Snapshot) (storagePath : Path) :
    Option Entry × WorkStats :=
  snapshotLookupStorageFrom snap storagePath {}

private def snapshotFindMetadata? (snap : Snapshot) (dir : Path) : Option Metadata :=
  (snap.metadata.find? (fun record =>
    record.scope == snap.scope && record.path == dir)).map (fun record => record.metadata)

/-- Whether `logicalPath` maps to the synthetic `.metadata.json` namespace of a stored directory
in the snapshot's indexed view, with the same semantics as `isMetadataTarget` for the snapshot's
storage entries. -/
def Snapshot.isMetadataTarget (snap : Snapshot) (logicalPath : Path) : Bool :=
  if !Path.isNormal logicalPath then
    false
  else
    let storagePath := applyRemap snap.remaps logicalPath
    match metadataParent? storagePath with
    | some parent =>
      match (snapshotLookupStorage snap parent).1 with
      | some parentEntry => isDirectoryKind parentEntry.kind
      | none => false
    | none => false

private def snapshotFindPolicy? (snap : Snapshot) (storagePath : Path) : Option OpenPolicy :=
  (snap.policies.find? (fun record => record.path == storagePath)).map
    (fun record => record.policy)

private def snapshotFindCache? (snap : Snapshot) (storagePath : Path)
    (version : UInt64) : Option CacheEntry :=
  snap.cache.find? (fun entry =>
    entry.scope == snap.scope && entry.path == storagePath && entry.version == version &&
      entry.generation <= snap.generation)

/-- Look up the effective stored entry at a logical path in the snapshot's indexed storage view.
The logical path is remapped to its storage path and looked up component-wise by binary search
in each directory's sorted child array. Non-normal and missing paths return `none`. -/
def Snapshot.lookup (snap : Snapshot) (logicalPath : Path) :
    Option Entry × WorkStats :=
  if !Path.isNormal logicalPath then
    (none, {})
  else
    snapshotLookupStorage snap (applyRemap snap.remaps logicalPath)

/-- The effective content version observed at a logical path: synthetic `.metadata.json` reports
its metadata version, and a stored entry reports its effective content version. A non-normal or
missing path, or a metadata path whose directory has no metadata, reports `none`. -/
def Snapshot.contentVersion? (snap : Snapshot) (logicalPath : Path) :
    Option UInt64 × WorkStats :=
  if !Path.isNormal logicalPath then
    (none, {})
  else
    let storagePath := applyRemap snap.remaps logicalPath
    match metadataParent? storagePath with
    | some parent =>
      let (parentEntry?, stats) := snapshotLookupStorage snap parent
      match parentEntry? with
      | some parentEntry =>
        if isDirectoryKind parentEntry.kind then
          match snapshotFindMetadata? snap parent with
          | some metadata => (some metadata.version, stats)
          | none => (none, stats)
        else
          let (entry?, stats) := snapshotLookupStorageFrom snap storagePath stats
          (entry?.map Entry.effectiveVersion, stats)
      | none =>
        let (entry?, stats) := snapshotLookupStorageFrom snap storagePath stats
        (entry?.map Entry.effectiveVersion, stats)
    | none =>
      let (entry?, stats) := snapshotLookupStorage snap storagePath
      (entry?.map Entry.effectiveVersion, stats)

private def snapshotResolveStored (snap : Snapshot) (storagePath : Path)
    (entry : Entry) : Resolution :=
  let effectivePolicy :=
    match snapshotFindPolicy? snap storagePath with
    | some policy => policy
    | none => entry.openPolicy
  let target : ResolvedTarget :=
    { kind := entry.kind
      attr := entry.attr
      openPolicy := effectivePolicy
      writable := entry.writable
      symlinkTarget := entry.symlinkTarget
      xattrs := entry.xattrs
      linkGroup := entry.linkGroup }
    let miss : CacheMissAction :=
      match entry.kind with
      | .backing backingId =>
        match snapshotFindCache? snap storagePath entry.effectiveVersion with
        | some _ => .none
        | none => .fetchBacking storagePath backingId entry.attr.size
      | .directory => .none
      | .virtual _ => .none
    .found target miss

/-- Resolve a logical path in a snapshot with the same semantics as `resolve` for the snapshot's
scope: non-normal paths are `.notFound`; a remapped synthetic `.metadata.json` path resolves to
the versioned virtual file when its parent is a stored directory with metadata, or `.pending`
when that metadata is absent; otherwise shadow entries take precedence over base entries, policy
overrides apply to the exact storage path, and cache-miss actions follow the stored entry. Reports
the indexed traversal work. -/
def Snapshot.resolve (snap : Snapshot) (logicalPath : Path) :
    Resolution × WorkStats :=
  if !Path.isNormal logicalPath then
    (.notFound, {})
  else
    let storagePath := applyRemap snap.remaps logicalPath
    let resolveStoredPath (stats : WorkStats) : Resolution × WorkStats :=
      let (entry?, stats) := snapshotLookupStorageFrom snap storagePath stats
      match entry? with
      | some entry => (snapshotResolveStored snap storagePath entry, stats)
      | none => (.notFound, stats)
    match metadataParent? storagePath with
    | some parent =>
      let (parentEntry?, stats) := snapshotLookupStorage snap parent
      match parentEntry? with
      | some parentEntry =>
        if isDirectoryKind parentEntry.kind then
          match snapshotFindMetadata? snap parent with
          | none => (.pending (.generateMetadata snap.scope parent), stats)
          | some metadata =>
            let content : VirtualContent :=
              { version := metadata.version, data := Metadata.renderJson metadata }
            let attr : NodeAttr :=
              { ino := 0
                size := content.size
                mode := 0x124
                nlink := 1
                uid := snap.scope.uid
                gid := snap.scope.gid
                mtime := metadata.version
                mtimeNsec := 0 }
            let effectivePolicy :=
              match snapshotFindPolicy? snap storagePath with
              | some policy => policy
              | none => .mode
            let miss : CacheMissAction :=
              match snapshotFindCache? snap storagePath metadata.version with
              | some _ => .none
              | none => .generateMetadata snap.scope parent
            let target : ResolvedTarget :=
              { kind := .virtual content
                attr := attr
                openPolicy := effectivePolicy
                writable := false }
            (.found target miss, stats)
        else
          resolveStoredPath stats
      | none => resolveStoredPath stats
    | none => resolveStoredPath {}

private def insertSortedDirEntry (entry : DirEntry) (entries : List DirEntry) :
    List DirEntry :=
  match entries with
  | [] => [entry]
  | existing :: rest =>
    match String.compare entry.name existing.name with
    | .gt => existing :: insertSortedDirEntry entry rest
    | _ => entry :: existing :: rest

/-- List the direct children of a logical directory in a snapshot. Semantics match `list` for the
snapshot's scope: non-normal or missing directories are `.error .noent`, non-directories are
`.error .notdir`, children come from the directory's indexed direct-children array with shadow
precedence, and the synthetic `.metadata.json` virtual entry shadows a stored child of that name
and sorts ascending with the rest (`String.compare`). Reports the indexed traversal and direct
listing work. -/
def Snapshot.list (snap : Snapshot) (logicalDir : Path) :
    Except Errno (List DirEntry) × WorkStats :=
  if !Path.isNormal logicalDir then
    (.error .noent, {})
  else
    let storageDir := applyRemap snap.remaps logicalDir
    let (node?, dirEntry?, stats) := locateNode snap.root snap.rootEntry? storageDir {}
    match node?, dirEntry? with
    | none, _ => (.error .noent, stats)
    | some _, none => (.error .noent, stats)
    | some node, some dirEntry =>
      if !isDirectoryKind dirEntry.kind then
        (.error .notdir, stats)
      else
        let indexChildren := dirChildren node
        let stats :=
          { stats with entriesExamined := stats.entriesExamined + indexChildren.size }
        let children := indexChildren.toList.filterMap fun child =>
          match child.entry? with
          | some entry => some { name := child.name, kind := entryKindOf entry }
          | none => none
        let withoutMetadata := children.filter (fun child => child.name != metadataFileName)
        let entries :=
          insertSortedDirEntry { name := metadataFileName, kind := .virtual }
            withoutMetadata
        (.ok entries, stats)

/-! ## Atomic refresh, structural sharing, and generation-checked cache fills -/

/-- The result of an atomic snapshot refresh: the next generation, the changed and removed paths
(storage paths, plus each directory's synthetic `.metadata.json` path when its metadata changed),
the directory index nodes rebuilt and existing directory slots copied while updating the index,
and the changed or removed paths whose cache entries were invalidated in the snapshot's scope. -/
structure RefreshReport where
  generation : UInt64 := 0
  changed : List Path := []
  removed : List Path := []
  rebuiltDirectories : Nat := 0
  copiedEntries : Nat := 0
  invalidatedCache : List Path := []
  deriving Repr, BEq, Inhabited

private partial def collectIndexEntries (basePath : Path) (node : DirIndex)
    (acc : List (Path × Entry)) : List (Path × Entry) :=
  (dirChildren node).toList.foldl (fun acc child =>
    let path := basePath ++ [child.name]
    let acc :=
      match child.entry? with
      | some entry => (path, entry) :: acc
      | none => acc
    collectIndexEntries path child.subtree acc) acc

private def snapshotEffectiveEntries (snap : Snapshot) : List (Path × Entry) :=
  let nested := collectIndexEntries [] snap.root []
  let all :=
    match snap.rootEntry? with
    | some entry => ([], entry) :: nested
    | none => nested
  sortByPath all

private def dedupeSorted (items : List (Path × Entry)) :
    List (Path × Entry) :=
  dedupeSortedBy (fun a b => comparePath a.1 b.1) items

private def stateEffectiveEntries (state : State) : List (Path × Entry) :=
  dedupeSorted
    (sortByPath ((normalizedEffectiveEntries state).map (fun entry => (entry.path, entry))))

private partial def diffEntriesSorted :
    List (Path × Entry) → List (Path × Entry) →
    List (Path × Option Entry) → List Path → List Path →
    List (Path × Option Entry) × List Path × List Path
  | [], [], changes, changed, removed => (changes.reverse, changed.reverse, removed.reverse)
  | [], (pn, en) :: nrest, changes, changed, removed =>
    diffEntriesSorted [] nrest ((pn, some en) :: changes) (pn :: changed) removed
  | (po, _) :: orest, [], changes, changed, removed =>
    diffEntriesSorted orest [] ((po, none) :: changes) changed (po :: removed)
  | (po, eo) :: orest, (pn, en) :: nrest, changes, changed, removed =>
    match comparePath po pn with
    | .lt =>
      diffEntriesSorted orest ((pn, en) :: nrest) ((po, none) :: changes) changed
        (po :: removed)
    | .gt =>
      diffEntriesSorted ((po, eo) :: orest) nrest ((pn, some en) :: changes)
        (pn :: changed) removed
    | .eq =>
      if eo == en then
        diffEntriesSorted orest nrest changes changed removed
      else
        diffEntriesSorted orest nrest ((pn, some en) :: changes) (pn :: changed)
          removed

private def effectiveMetadata (records : List MetadataRecord) (scope : UserScope) :
    List (Path × Metadata) :=
  let pairs := (records.filter (fun record => record.scope == scope)).map
    (fun record => (record.path, record.metadata))
  dedupeSortedBy (fun a b => comparePath a.1 b.1) (sortMetaByPath pairs)

private partial def diffMetadataSorted :
    List (Path × Metadata) → List (Path × Metadata) →
    List Path → List Path → List Path × List Path
  | [], [], changed, removed => (changed.reverse, removed.reverse)
  | [], (pn, _) :: nrest, changed, removed =>
    diffMetadataSorted [] nrest ((pn ++ [metadataFileName]) :: changed) removed
  | (po, _) :: orest, [], changed, removed =>
    diffMetadataSorted orest [] changed ((po ++ [metadataFileName]) :: removed)
  | (po, mo) :: orest, (pn, mn) :: nrest, changed, removed =>
    match comparePath po pn with
    | .lt =>
      diffMetadataSorted orest ((pn, mn) :: nrest) changed
        ((po ++ [metadataFileName]) :: removed)
    | .gt =>
      diffMetadataSorted ((po, mo) :: orest) nrest
        ((pn ++ [metadataFileName]) :: changed) removed
    | .eq =>
      if mo == mn then
        diffMetadataSorted orest nrest changed removed
      else
        diffMetadataSorted orest nrest ((pn ++ [metadataFileName]) :: changed) removed

private def sortPathsUnique (paths : List Path) : List Path :=
  dedupeSortedBy comparePath (sortPathsByPath paths)

private partial def setAtList (i : Nat) (value : DirChild) :
    List DirChild → List DirChild
  | [] => []
  | existing :: rest =>
    if i == 0 then value :: rest else existing :: setAtList (i - 1) value rest

private partial def removeAtList (i : Nat) : List DirChild → List DirChild
  | [] => []
  | existing :: rest =>
    if i == 0 then rest else existing :: removeAtList (i - 1) rest

private partial def insertChildSortedList (child : DirChild) :
    List DirChild → List DirChild
  | [] => [child]
  | existing :: rest =>
    match String.compare child.name existing.name with
    | .lt => child :: existing :: rest
    | _ => existing :: insertChildSortedList child rest

private partial def buildIndexChain (path : Path) (entry? : Option Entry) :
    DirIndex × Nat :=
  match path with
  | [] => (emptyDirIndex, 0)
  | [name] =>
    (.node #[{ name := name, entry? := entry?, subtree := emptyDirIndex }], 1)
  | name :: rest =>
    let (subtree, count) := buildIndexChain rest entry?
    (.node #[{ name := name, entry? := none, subtree := subtree }], count + 1)

private partial def updateIndexPath (node : DirIndex) (path : Path)
    (entry? : Option Entry) : DirIndex × Nat × Nat :=
  match path with
  | [] => (node, 0, 0)
  | name :: rest =>
    let children := dirChildren node
    let (idx?, _) := binarySearchChild children name 0 children.size {}
    match idx? with
    | some i =>
      match children[i]? with
      | none => (node, 0, 0)
      | some child =>
        match rest with
        | [] =>
          match entry? with
          | none =>
            if (dirChildren child.subtree).isEmpty then
              if child.entry?.isNone then
                (node, 0, 0)
              else
                (.node (removeAtList i children.toList).toArray, 1, children.size)
            else
              match child.entry? with
              | none => (node, 0, 0)
              | some _ =>
                (.node
                  (setAtList i { child with entry? := none } children.toList).toArray,
                  1, children.size)
          | some newEntry =>
            match child.entry? with
            | some oldEntry =>
              if oldEntry == newEntry then
                (node, 0, 0)
              else
                (.node
                  (setAtList i { child with entry? := some newEntry } children.toList).toArray,
                  1, children.size)
            | none =>
              (.node
                (setAtList i { child with entry? := some newEntry } children.toList).toArray,
                1, children.size)
        | _ :: _ =>
          let (newSubtree, rebuilt, copied) := updateIndexPath child.subtree rest entry?
          if rebuilt == 0 then
            (node, 0, 0)
          else
            let newChild := { child with subtree := newSubtree }
            if entry?.isNone && child.entry?.isNone &&
                (dirChildren newSubtree).isEmpty then
              (.node (removeAtList i children.toList).toArray, rebuilt + 1,
                copied + children.size)
            else
              (.node (setAtList i newChild children.toList).toArray, rebuilt + 1,
                copied + children.size)
    | none =>
      match rest with
      | [] =>
        match entry? with
        | none => (node, 0, 0)
        | some newEntry =>
          let newChild : DirChild :=
            { name := name, entry? := some newEntry, subtree := emptyDirIndex }
          (.node (insertChildSortedList newChild children.toList).toArray, 1,
            children.size)
      | _ :: _ =>
        match entry? with
        | none => (node, 0, 0)
        | some newEntry =>
          let (subtree, built) := buildIndexChain rest (some newEntry)
          let newChild : DirChild :=
            { name := name, entry? := none, subtree := subtree }
          (.node (insertChildSortedList newChild children.toList).toArray,
            built + 1, children.size)

private def applyIndexChanges (root : DirIndex) (rootEntry? : Option Entry)
    (changes : List (Path × Option Entry)) :
    DirIndex × Option Entry × Nat × Nat :=
  changes.foldl (fun state change =>
    let (path, entry?) := change
    match path with
    | [] => (state.1, entry?, state.2.2.1, state.2.2.2)
    | _ =>
      let (nextRoot, rebuilt, copied) := updateIndexPath state.1 path entry?
      (nextRoot, state.2.1, state.2.2.1 + rebuilt, state.2.2.2 + copied))
    (root, rootEntry?, 0, 0)

/-- Atomically install a refreshed snapshot for the current snapshot's scope from a desired
provider state. Effective stored entries (shadow precedence over base) are compared with the
snapshot's indexed entries, and per-scope metadata is compared with the snapshot's metadata; an
added, changed, or removed stored path, or a directory's synthetic `.metadata.json` path whose
metadata changed, is reported in the outcome. An unchanged refresh returns the same snapshot value
and generation with empty change lists and zero rebuilt directories and copied entries. A changed
refresh increments the generation once, rebuilds only the directory nodes on each changed path's
ancestors while sharing every untouched subtree, and drops cache entries in the snapshot's scope
only for the changed and removed paths. Metadata version changes therefore produce updated
versioned `.metadata.json` content on resolution and mark the synthetic path changed. -/
def Snapshot.refresh (snap : Snapshot) (desired : State) :
    Snapshot × RefreshReport :=
  let oldEntries := snapshotEffectiveEntries snap
  let newEntries := stateEffectiveEntries desired
  let (entryChanges, entryChanged, entryRemoved) :=
    diffEntriesSorted oldEntries newEntries [] [] []
  let oldMeta := effectiveMetadata snap.metadata snap.scope
  let newMeta := effectiveMetadata desired.metadata snap.scope
  let (metaChanged, metaRemoved) := diffMetadataSorted oldMeta newMeta [] []
  let changed := sortPathsUnique (entryChanged ++ metaChanged)
  let removed := sortPathsUnique (entryRemoved ++ metaRemoved)
  let otherChange :=
    desired.remaps != snap.remaps || desired.policies != snap.policies
  if changed.isEmpty && removed.isEmpty && !otherChange then
    (snap, { generation := snap.generation })
  else
    let nextGeneration := snap.generation + 1
    let (nextRoot, nextRootEntry?, rebuilt, copied) :=
      applyIndexChanges snap.root snap.rootEntry? entryChanges
    let invalidatedPaths := sortPathsUnique (changed ++ removed)
    let invalidatedCache :=
      invalidatedPaths.filter (fun path =>
        snap.cache.any (fun cached =>
          cached.scope == snap.scope && cached.path == path))
    let nextCache :=
      snap.cache.filter (fun cached =>
        !(cached.scope == snap.scope &&
          invalidatedPaths.any (fun path => path == cached.path)))
    let next : Snapshot :=
      { snap with
        generation := nextGeneration
        root := nextRoot
        rootEntry? := nextRootEntry?
        remaps := desired.remaps
        metadata := desired.metadata.filter (fun record => record.scope == snap.scope)
        policies := desired.policies
        cache := nextCache }
    (next,
      { generation := nextGeneration
        changed := changed
        removed := removed
        rebuiltDirectories := rebuilt
        copiedEntries := copied
        invalidatedCache := invalidatedCache })

/-- Observe the cache entry for a path in the snapshot's scope, regardless of version or
generation. -/
def Snapshot.cacheEntry? (snap : Snapshot) (path : Path) : Option CacheEntry :=
  snap.cache.find? (fun entry => entry.scope == snap.scope && entry.path == path)

/-- Generation-checked cache fill: accept the fill only when the caller's observed snapshot
generation equals the snapshot's current generation, recording the scope, path, version, and
accepted generation and replacing any prior entry for that path in the snapshot's scope. A stale
or otherwise mismatched observed generation is rejected, returning the snapshot unchanged and
`false`. -/
def Snapshot.fillCache (snap : Snapshot) (observedGeneration : UInt64)
    (path : Path) (version : UInt64) : Snapshot × Bool :=
  if observedGeneration != snap.generation then
    (snap, false)
  else
    let entry : CacheEntry :=
      { scope := snap.scope
        path := path
        version := version
        generation := observedGeneration }
    let cache :=
      entry :: snap.cache.filter (fun cached =>
        !(cached.scope == snap.scope && cached.path == path))
    ({ snap with cache := cache }, true)

end Provider

end Fuse
