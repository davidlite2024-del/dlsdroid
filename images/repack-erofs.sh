#!/usr/bin/env bash
# Repack an extracted Android rootfs tree into the single read-only erofs the guest boots.
#
#   images/repack-erofs.sh <rootfs-dir> <out.erofs>
#
# <rootfs-dir> is a system-as-root tree as the guest recipe assembles it (system at /, vendor /
# at /vendor, product at /product, the kw-init layer already overlaid — see
# unkernel/guest/distro/android/build.sh). A bare GSI system.img tree is NOT that: it has no
# vendor/product and no kw layer, and will not boot to Android's home screen on this kernel
# without them (see images/README.md). This script is the last step (tree -> erofs) and the
# experimental GSI route's only step; the supported route builds the tree with the guest recipe.
#
# Flags mirror unkernel/guest/lib/image.sh (KW_EROFS_COMPRESS / KW_EROFS_OPTS defaults):
# zstd level 15, 128 KiB clusters, fragments packed. The recipe's patched mkfs.erofs additionally
# lays file data out in tar-stream order for a faster first boot; a stock mkfs.erofs produces a
# valid image that boots the same, just without the boot-set-first layout and distro prefetch
# header (both are hints, not requirements). Override the tool with MKFS_EROFS=/path/to/mkfs.erofs.
set -euo pipefail

die() { echo "repack-erofs: $*" >&2; exit 1; }

[ $# -eq 2 ] || die "usage: $0 <rootfs-dir> <out.erofs>"
SRC=$1 OUT=$2
[ -d "$SRC" ] || die "$SRC is not a directory"
command -v "${MKFS_EROFS:-mkfs.erofs}" >/dev/null 2>&1 || die "mkfs.erofs not found (install erofs-utils, or set MKFS_EROFS)"

# A merged system-as-root tree has Android's partition dirs at its root; warn (do not refuse)
# when the shape looks like a lone system partition instead.
for d in system vendor product; do
	[ -d "$SRC/$d" ] || echo "repack-erofs: warning: no $d/ in $SRC — a lone system partition will not boot as-is (see images/README.md)" >&2
done

COMPRESS=${KW_EROFS_COMPRESS:-zstd,level=15}
"${MKFS_EROFS:-mkfs.erofs}" -z "$COMPRESS" -C131072 -Efragments "$OUT" "$SRC"

if command -v fsck.erofs >/dev/null 2>&1; then
	fsck.erofs "$OUT" >/dev/null || die "fsck.erofs rejects $OUT"
fi

size=$(stat -c %s "$OUT" 2>/dev/null || stat -f %z "$OUT")
echo "repack-erofs: $OUT ($size bytes, $COMPRESS)"
echo "repack-erofs: host it where Range (206), CORS and Cross-Origin-Resource-Policy: cross-origin are served,"
echo "repack-erofs: then paste its https URL into the setup wizard's custom image field."
