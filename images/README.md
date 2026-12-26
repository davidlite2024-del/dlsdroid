# Android images: 11, 12, Lite, and custom builds

What the page serves today, and how to bring an image of your own (Android 11 / 12, a debloated
LineageOS, …) to it.

## Served versions

The setup wizard lists versions from the build's `versions.json` (`unkernel/web/src/dls-versions.ts`,
emitted by `unkernel/web/vite.config.ts`):

| Version   | LineageOS | Image                    | Saved-phone sets | Recommended fresh boot |
|-----------|-----------|--------------------------|------------------|------------------------|
| Android 17 | 24       | served (the pinned demo) | yes (`480-4-lite` included) | 4 CPUs, 2048 MiB |
| Android 16 | 23.2     | only when the build provisions one | `/lineage/v12/16/**` | 4 CPUs, 2048 MiB |
| Android 15 | 22.2     | only when the build provisions one | `/lineage/v12/15/**` | 4 CPUs, 2048 MiB |
| Android 12 | 19.1     | **none built yet** (listed unavailable) | none | **2 CPUs, 1536 MiB** |
| Android 11 | 18.1     | **none built yet** (listed unavailable) | none | **2 CPUs, 1024 MiB** |

Fresh boots take the wizard's CPU pick (2 / 4 / 8) and RAM pick (1024 / 1536 / 2048 MiB);
restored phones always keep the counts and memory their snapshot recorded. Android 11 and 12 have
no served image because nobody has built and published one for this kernel yet — the entries are
honest placeholders with the picks above, not broken links. The supported way to run them today
is a custom image URL (below); the supported way to *build* one is the guest recipe.

**Lite.** A full phone is not the only shape: the lite phone (480p, 1536 MiB fixed) restores from
the `480-4-lite` set on Android 17 — the fastest cold start the site offers, no heavy services
beyond what the lite snapshot already trimmed. A debloated/MicroG build of your own reaches the
same place through a custom image URL and a fresh boot at 2 CPUs / 1024–1536 MiB.

## Building an image (the supported route)

The guest boots **one** read-only erofs root: Android's partitions merged system-as-root
(`system` at `/`, `vendor`, `product`, …), the kw-init layer on top, trimmed apps, opened APEXes,
all packed by the pinned `mkfs.erofs` (`unkernel/guest/lib/image.sh`,
`KW_EROFS_COMPRESS=zstd,level=15`, `-C131072 -Efragments`). The recipe is
`unkernel/guest/distro/android/build.sh`; it takes the UTM zip of a LineageOS build for QEMU's
virt machine and a version directory (`versions/<release>/`: `version.sh` pins the input and the
trim list, `apk-edits`, per-version rootfs).

To add Android 11 (LineageOS 18.1) or 12 (19.1):

1. Copy `unkernel/guest/distro/android/versions/17/` to `versions/11/` (or `versions/12/`) and
   adapt `version.sh`: the 18.1 / 19.1 QEMU input zip, the trim list (18.1/19.1 APEX and app sets
   differ — drop what the recipe's `tools/` cannot open), and the family's `TRIM_ADD`/`TRIM_DROP`.
2. Build as root on Linux: `guest/build.sh distro android` with `ANDROID_RELEASE=11` (or `12`).
   It ends with `fsck.erofs` and a read-back diff, so a green build is a valid image.
3. Host the `.erofs` see "Hosting requirements" below, paste the URL into the setup wizard's
   **custom image** field, pick 2 CPUs and 1024 MiB (11) or 1536 MiB (12), and start. A custom
   image always boots fresh (it has no snapshot to restore) and ignores the version pick.

Expect the first 18.1/19.1 boots to need iteration: their `init`/fstab and APEX payloads predate
some of what the 22.x-based recipe assumes (the recipe header lists the patched binaries it
expects). That is a recipe-data problem, not a page problem — the page boots any erofs/ext4 the
guest kernel can mount.

## Repacking a tree (the last step, scripted)

`images/repack-erofs.sh <rootfs-dir> <out.erofs>` runs the recipe's final step on a tree you
already assembled (merged partitions + overlays) with a stock `mkfs.erofs` and the recipe's
compression flags. It exists for the experimental route: unpack a LineageOS ARM64 GSI
`system.img`, overlay the kw layer files from `guest/distro/android/rootfs/` yourself, add the
vendor/product trees the GSI lacks, then repack. A bare GSI system partition alone (no vendor,
no kw-init) is expected **not** to reach the home screen — the script warns when the tree shape
is missing partition directories.

## Hosting requirements for a custom image

The page is cross-origin isolated (COOP `same-origin`, COEP `require-corp`), and the guest reads
the image lazily over HTTP ranges, so the server must provide:

- `HEAD` with an exact `Content-Length`,
- `Range` answered with `206` and `Content-Range` (never the whole file under a range request),
- `Access-Control-Allow-Origin: *` (plus `Access-Control-Expose-Headers` for the range headers),
- `Cross-Origin-Resource-Policy: cross-origin`.

The site's own demo image is served exactly this way (`api/distro.mjs` proxies the pinned release
asset; `vercel.json` rewrites `/files/distros/android.erofs` to it). GitHub release assets do
**not** satisfy this on their own (the download redirect drops `Range`/CORS), which is why the
proxy exists — point a custom URL at a host that does, or at a same-origin `/files/...` path you
add to your own deployment.
