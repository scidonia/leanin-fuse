import LeanInFuseDevice.Shim

/-!
# `LeanInFuseDevice`

The root module of the `leanin-fuse-device` package: the native Linux FUSE mount and device shim
bindings. The C shim owns the `fusermount3` mount handshake, unmount helper, stop eventfd, signal
handler, raw fuse descriptor accessor, and ioctl hook; the LeanIn `IoSource` pump is added on top
of this boundary.
-/
