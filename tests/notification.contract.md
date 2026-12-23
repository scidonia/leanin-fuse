# FUSE notification validation, session gating, and staleness behavior scenarios

### NN1 — invalid invalidation requests are rejected with typed errors and produce no frame

- **Actor:** a FUSE adapter validating outbound invalidation requests before framing them.
- **Boundary:** public `Fuse.Op.validateInvalidation`, `Fuse.Op.InvalidationError`, `Fuse.Op.ValidatedInvalidation`, and `Fuse.Op.encodeNotification`.
- **Given:** valid requests `.entry 7 "name"`, `.entry 7 "ab-less"`, `.entry 7` with a 255-byte non-NUL non-slash name, `.inode 9 0 0`, `.inode 9 0x0011223344556677 0x0102030405060708`; and invalid requests `.entry 0 "name"`, `.entry 7` with an empty name, `.entry 7` with name bytes `[97, 0, 98]`, `.entry 7 "a/b"`, `.entry 7` with a 256-byte name, `.inode 0 0 0`, `.inode 9 (-1) 0`, and `.inode 9 0 (-1)`.
- **When:** call `validateInvalidation` and `encodeNotification` on each request.
- **Then:** each valid request yields `.ok validated` whose `validated.invalidation` equals the input, and `encodeNotification` yields `.ok bytes` of length `16 + payload size` (`16 + 16 + name.size + 1` for entries — the 16-byte struct, the raw name bytes, and one trailing NUL terminator added by the encoder — and `16 + 24` for inodes) with a unique-0 header, while validation rules are unchanged (name bytes must not contain NUL or slash, and the trailing NUL is added by the encoder rather than being part of the validated name); each invalid request's `encodeNotification` yields `.error` with the matching typed variant and no bytes — `.zeroParent` for parent `0`, `.emptyName` for empty name, `.nameContainsNul` for the NUL byte, `.nameContainsSlash` for `/`, `.nameTooLong 256` binding the reported size to the actual name length, `.zeroIno` for ino `0`, `.negativeOffset (-1)` binding the reported value to the supplied offset, and `.negativeLength (-1)` binding the reported value to the supplied length — and `validateInvalidation` returns the same variant for each.
- **Why:** so an adapter cannot encode an invalid parent, name, inode, offset, or length into a kernel notification frame.

### NN2 — an initialized session with negotiated minor 45 emits both notification forms without mutating state

- **Actor:** a FUSE adapter obtaining encoded notification frames from an initialized session.
- **Boundary:** public `Fuse.Session.init`, `Fuse.Session.onMessage`, `Fuse.Session.notificationFrame`, `Fuse.Session.phase`, `Fuse.Session.pendingUniques`, `Fuse.Op.encodeNotification`, and `Fuse.Op.decodeNotification`.
- **Given:** a session state produced by `Session.init {}` then one encoded `INIT` request with kernel major `7`, minor `45`, `maxReadahead = 8192`, and zero flags; a validated entry invalidation `.entry 7 "name"` and a validated inode invalidation `.inode 9 0 0`.
- **When:** call `Session.notificationFrame` on that state for each invalidation twice, and decode each returned frame with `decodeNotification` and `decodeOutHeader`.
- **Then:** each call returns `.ok bytes`; for each request `bytes` equals the bytes `encodeNotification` returns for the same request; the decoded out-header binds `unique = 0`, `error = 3` for the entry form and `error = 2` for the inode form, and `len = 16 + payload size` equal to the actual byte length (the entry frame is `16 + 16 + name.size + 1` bytes with a trailing NUL, the inode frame `16 + 24`); `decodeNotification bytes` equals the original invalidation with parent/name or ino/off/len bound, with the decoded entry name excluding the trailing NUL; after both calls `Session.phase state` is still `.initialized` and `Session.pendingUniques state` is still the empty list; and the repeated calls return identical bytes for identical requests.
- **Why:** so a session can supply ready-to-write notification frames for an initialized protocol minor without changing its phase or pending request correlation.

### NN3 — zero-validity staleness policy overwrites reply validity fields and preserves the rest

- **Actor:** a FUSE adapter applying the kernel-visible staleness policy to entry and attribute replies.
- **Boundary:** public `Fuse.Session.StalenessPolicy`, `Fuse.Session.zeroValidityPolicy`, `Fuse.Session.applyEntryValidity`, `Fuse.Session.applyAttrValidity`, `Fuse.Wire.EntryOut`, and `Fuse.Wire.AttrOut`.
- **Given:** a fixed `Attr` sample with distinct field values; an `EntryOut` with `nodeid = 31`, `generation = 32`, `entryValid = 100`, `attrValid = 200`, `entryValidNsec = 300`, `attrValidNsec = 400`, and that `Attr`; an `AttrOut` with `attrValid = 500`, `attrValidNsec = 600`, `dummy = 43`, and that `Attr`; and `Session.zeroValidityPolicy`.
- **When:** inspect the policy fields and apply the policy with `applyEntryValidity` and `applyAttrValidity` to the respective replies.
- **Then:** `zeroValidityPolicy.entryValid`, `entryValidNsec`, `attrValid`, and `attrValidNsec` all equal `0`; the applied `EntryOut` has `entryValid = 0`, `attrValid = 0`, `entryValidNsec = 0`, and `attrValidNsec = 0` while its `nodeid = 31`, `generation = 32`, and `attr` equal the original reply's fields; the applied `AttrOut` has `attrValid = 0` and `attrValidNsec = 0` while its `dummy = 43` and `attr` equal the original reply's fields.
- **Why:** so replies bound kernel caching by zero validity regardless of notification delivery while leaving identity and file attributes intact.

### NN4 — notification emission is refused before initialization, after destroy, and below negotiated minor 12

- **Actor:** a FUSE adapter attempting notification emission in session states that do not support it.
- **Boundary:** public `Fuse.Session.init`, `Fuse.Session.onMessage`, `Fuse.Session.notificationFrame`, `Fuse.Session.phase`, `Fuse.Session.pendingUniques`, `Fuse.Session.notificationsNegotiated`, and `Fuse.Session.NotificationError`.
- **Given:** a fresh uninitialized `Session.init {}` state; a state initialized by an encoded `INIT` with kernel major `7`, minor `45`, then advanced by an encoded `DESTROY` request; and a state initialized by an encoded `INIT` with kernel major `7`, minor `11`; plus a valid entry invalidation `.entry 7 "name"`.
- **When:** call `Session.notificationFrame` on each state with that invalidation and inspect `notificationsNegotiated`, `phase`, and `pendingUniques` before and after.
- **Then:** `notificationsNegotiated` is `false` for the uninitialized, destroyed, and minor-11 states; the uninitialized call returns `.error .unavailable` with phase still `.uninitialized` and pending uniques `[]`; the destroyed call returns `.error .unavailable` with phase still `.destroyed` and pending uniques `[]`; the minor-11 call returns `.error .protocolUnsupported` with phase still `.initialized` and pending uniques `[]`; every refusal leaves phase and pending uniques equal to their values before the call.
- **Why:** so notification emission never escapes a session whose lifecycle phase or negotiated protocol minor does not permit it.

### NN5 — emitting a notification after a valid INIT leaves request dispatch and reply correlation unchanged

- **Actor:** a FUSE adapter emitting notifications between ordinary request handling on an initialized session.
- **Boundary:** public `Fuse.Session.notificationFrame`, `Fuse.Session.onMessage`, `Fuse.Session.onReply`, `Fuse.Session.phase`, `Fuse.Session.pendingUniques`, `Fuse.Session.Action`, `Fuse.Op.encodeNotification`, `Fuse.Op.decodeNotification`, and `Fuse.Wire.decodeOutHeader`.
- **Given:** a state initialized by an encoded `INIT` with kernel major `7`, minor `45`; an encoded supported `GETATTR` request with unique `10` and an encoded supported `LOOKUP` request with unique `11`; valid entry `.entry 7 "name"` and inode `.inode 9 0 0` invalidations; and a separately prepared initialized state receiving the same requests without any notification emission.
- **When:** call `Session.notificationFrame` for both invalidation forms, call `Session.onMessage` with the `GETATTR` request, call `Session.onReply 10 (.ok .empty)`, call `Session.notificationFrame` again, and call `Session.onMessage` with the `LOOKUP` request; compare actions and state with the same request sequence processed without emission.
- **Then:** each `notificationFrame` call returns `.ok bytes` whose decoded out-header binds `unique = 0`, `error = 2` or `3`, and `len = 16 + payload size` equal to the actual byte length (the entry frame carries the trailing NUL beyond the name and the decoded payload equals the original invalidation with its entry name excluding that NUL), and whose decoded payload equals the original invalidation; after every emission `Session.phase` remains `.initialized` and `Session.pendingUniques` is unchanged; the `GETATTR` step emits exactly one `Action.dispatch` for unique `10`, sets pending to `[10]`; the `onReply` step emits exactly one `Action.reply 10 (.ok .empty)`, clears pending to `[]`; the `LOOKUP` step emits exactly one `Action.dispatch` for unique `11`, sets pending to `[11]`; and the full action stream, phases, and pending-unique sequences equal those of the notification-free sequence exactly.
- **Why:** so notifications are out-of-band emissions that do not disturb ordinary request dispatch or reply correlation.

# References

- `tests/abi/fuse_abi.c` — independent ABI fixture for notification payload sizes, offsets, constants, and sample frames.
- `tests/FuseNotificationCheck.lean` — executable checks for notification wire, validation, framing, session gating, and staleness scenarios.
