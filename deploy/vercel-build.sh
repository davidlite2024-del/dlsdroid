#!/usr/bin/env bash
# Builds the DLS Droid site on Vercel: bash deploy/vercel-build.sh
#
# site/build-site.sh builds the page from ./unkernel, but it takes its inputs from the environment
# (WASMDROID_ANDROID_KERNEL, WASMDROID_IMAGE_DIR, KW_KERNEL, KW_DISTROS, KW_GL, RELAY_BIN_DIR) and Vercel has
# none of them. This wrapper creates them:
#   1. git submodule update --init --recursive (the unkernel fork at wasmdroid/v12);
#   2. the Android kernel bundle and the facts of the original build (android-release.json: GL hashes, image
#      id) out of wasmdroid-page.zip of the wasmdroid release (local/release.json's tag, v0.0.1), checked
#      against site/android-kernel.sha256;
#   3. the Android image (android.erofs, about 1 GB): the one full image that must come down, because the
#      build embeds its SHA-256 and the SHA-256 of every 8 MiB piece of it in android-release.json -
#      no index or metadata substitutes for those bytes. Preset WASMDROID_IMAGE_DIR to skip it;
#   4. from the unkernel release (the newest one whose page.json matches this checkout's ABI and the GL
#      hashes above; else the pinned v0.3.0-261211-8c60aa6, contemporary with the wasmdroid release): the
#      base kernel bundle, virgl.mjs + virgl.wasm, and only the smallest distro image page.json lists
#      (alpine.erofs, a few MB) - the base page's other images and the phone snapshot sets are never
#      downloaded, and nothing but the Android page's files reaches site/dist;
#   5. the relay programs + SHA256SUMS from the newest relay-* wasmdroid release, checked against the pins
#      in relay/relay.sh (a mismatch falls back to relay/build.sh when Go is available);
#   6. a fresh pnpm 10 in /tmp/pnpm10 at the front of PATH (a preinstalled pnpm - Vercel's image ships the
#      ancient /pnpm6 6.35.1, which crashes on Node 24 - is never trusted), pnpm install in unkernel/
#      (build-site.sh runs pnpm build:web there), then exec site/build-site.sh.
# Downloads land in ${WASMDROID_ARTIFACTS_DIR:-/tmp/wasmdroid-artifacts} and are reused when already present
# with the right SHA-256. Every artifact can instead be preset with the variable build-site.sh reads
# (WASMDROID_ANDROID_KERNEL, WASMDROID_IMAGE_DIR, KW_KERNEL, KW_DISTROS, KW_GL, RELAY_BIN_DIR); a preset
# piece is used as it is and not downloaded. Release tags: WASMDROID_RELEASE_TAG (default: local/release.json),
# WASMDROID_UNKERNEL_RELEASE_TAG (default: newest compatible, see 4), WASMDROID_RELAY_RELEASE (default: newest
# relay-*). The build needs Node >= 24 (unkernel's engines; .nvmrc pins it for Vercel), git, curl and python3.
set -euo pipefail

R=$(cd "$(dirname "$0")/.." && pwd)
cd "$R"
ART=${WASMDROID_ARTIFACTS_DIR:-/tmp/wasmdroid-artifacts}
mkdir -p "$ART/dl" "$ART/android-kernel" "$ART/image" "$ART/base-kernel" "$ART/distros" "$ART/gl" "$ART/relay"
T=$R/unkernel
PINNED_UNKERNEL_TAG=v0.3.0-261211-8c60aa6 # contemporary with wasmdroid v0.0.1; the fallback in step 4

log() { echo "[vercel-build] $*"; }
warn() { echo "[vercel-build] warning: $*" >&2; }
die() { echo "[vercel-build] error: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

file_sha() {
	if have sha256sum; then sha256sum "$1" | awk '{print $1}';
	else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# dl <url> <dest> [sha256] [size] - download unless already there whole; verify what is known, then rename.
dl() {
	local url=$1 dest=$2 sha=${3:-} size=${4:-} tmp
	if [ -f "$dest" ]; then
		if [ -n "$sha" ] && [ "$(file_sha "$dest")" != "$sha" ]; then
			warn "$dest does not have sha256 $sha; downloading again"
			rm -f "$dest"
		else
			log "have $dest"
			return 0
		fi
	fi
	mkdir -p "$(dirname "$dest")"
	tmp=$dest.part
	log "download $url"
	curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 -o "$tmp" "$url" || return 1
	if [ -n "$size" ]; then
		local got
		got=$(stat -c%s "$tmp" 2>/dev/null || stat -f%z "$tmp")
		[ "$got" = "$size" ] || { warn "$dest: $got bytes, the release says $size"; rm -f "$tmp"; return 1; }
	fi
	if [ -n "$sha" ] && [ "$(file_sha "$tmp")" != "$sha" ]; then
		warn "$dest: sha256 $(file_sha "$tmp"), the release says $sha"
		rm -f "$tmp"
		return 1
	fi
	mv "$tmp" "$dest"
}

# Small JSON/zip extractions (python3 is in Vercel's build image; every use is best-effort or checked).
py() {
	python3 - "$@" <<'PYEOF'
import json, re, sys, zipfile
from pathlib import Path
mode = sys.argv[1]
def load(p):
    return json.load(open(p))
def get(obj, path):
    for k in path.split("."):
        if obj is None: return None
        obj = obj[int(k)] if k.isdigit() else obj.get(k)
    return obj
if mode == "get":            # get <json> <dotted.path>
    v = get(load(sys.argv[2]), sys.argv[3])
    print("" if v is None else v)
elif mode == "apitag":       # apitag <release.json>: the tag
    print(load(sys.argv[2]).get("tag_name", ""))
elif mode == "relaytag":     # relaytag <releases.json>: the first relay-* tag
    for r in load(sys.argv[2]):
        t = r.get("tag_name", "")
        if t.startswith("relay-"):
            print(t); break
elif mode == "asset":        # asset <regex> <release.json> -> name size digest
    rx = re.compile(sys.argv[2])
    for a in load(sys.argv[3]).get("assets", []):
        if rx.search(a["name"]):
            print(a["name"], a["size"], (a.get("digest") or "").removeprefix("sha256:")); break
elif mode == "glshas":       # glshas <page.json> -> virgl.wasm sha256, virgl.mjs sha256
    m = {e.get("file"): e.get("sha256", "") for e in (load(sys.argv[2]).get("gl") or [])}
    print(m.get("virgl.wasm", "")); print(m.get("virgl.mjs", ""))
elif mode == "mindistro":    # mindistro <page.json> -> file size sha256 of the smallest distro
    ds = [d for d in load(sys.argv[2]).get("distros", []) if d.get("file")]
    if ds:
        d = min(ds, key=lambda d: d.get("size", 0))
        print(d["file"], d["size"], d["sha256"])
elif mode == "zipfind":      # zipfind <zip> <suffix> <dest>: extract the first entry matching suffix, at the zip's root or in a folder
    z = zipfile.ZipFile(sys.argv[2])
    suf = sys.argv[3].lstrip("/")
    ms = [n for n in z.namelist() if (n == suf or n.endswith("/" + suf)) and not n.endswith("/")]
    if not ms:
        print("zipfind: no entry matching " + suf, file=sys.stderr); sys.exit(3)
    dest = Path(sys.argv[4]); dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(z.read(ms[0])); print(ms[0])
elif mode == "kpins":        # kpins <relay.sh>: the SUMS block the script pins
    t = Path(sys.argv[2]).read_text()
    m = re.search(r"SUMS='\n([^']*?)\n'", t) or re.search(r"\$Sums = @'\r?\n([^]*?)\r?\n'@", t)
    print(m.group(1) if m else "")
else:
    sys.exit(2)
PYEOF
}

api_get() { # api_get <path>: a GitHub API reply on stdout, or failure (rate limits: callers fall back)
	curl -fsSL --connect-timeout 20 -H "Accept: application/vnd.github+json" \
		-H "User-Agent: dlsdroid-vercel-build" "https://api.github.com/$1"
}

for tool in git curl python3 node; do
	have "$tool" || die "$tool is missing from the build environment (Vercel's image has it; preset the artifacts and provide it otherwise)"
done

# A preset of 0 disables the piece instead of naming it: KW_GL=0 makes withGl return no renderer and
# androidSource() then returns null silently (the vite build succeeds but emits no android-release.json,
# and assemble-site fails downstream with no android-release.json). The Android page needs all three
# pieces, so a preset of 0 is treated as unset and the piece is downloaded.
for kv in KW_KERNEL KW_DISTROS KW_GL; do
	if [ "${!kv:-}" = "0" ]; then
		warn "$kv=0 preset ignored: 0 disables it and the Android page then has no build (no android-release.json); downloading it instead"
		unset "$kv"
	fi
done

# --- 1. the submodule ------------------------------------------------------------------------------
log "initializing submodule unkernel"
GIT_TERMINAL_PROMPT=0 git submodule update --init --recursive
[ -f "$T/web/scripts/kernel.ts" ] || die "unkernel/web/scripts/kernel.ts is missing: the unkernel submodule did not initialize (git submodule update --init --recursive)"

# --- 1a. the DLS incremental patch on the pinned unkernel --------------------------------------------
# The fork's wasmdroid/v12 branch (the pinned gitlink) does not yet carry every DLS fix: the WebUSB
# `pm path` Android 11 parsing, the screencap PNG trim and the setup/WebUSB pane CSS ride as a patch
# this build applies onto the clean checkout (patches/unkernel-webadb-ui.patch). A patch that no
# longer applies fails the build loudly instead of shipping without the fix. When the fork carries
# these changes, bump the gitlink and delete the patch (and this step) together.
PATCH="$R/patches/unkernel-webadb-ui.patch"
if [ -f "$PATCH" ]; then
	git -C "$T" apply --check "$PATCH" || die "patches/unkernel-webadb-ui.patch does not apply to unkernel $(git -C "$T" rev-parse --short HEAD): refresh the patch or bump the gitlink past it"
	git -C "$T" apply "$PATCH" || die "applying patches/unkernel-webadb-ui.patch failed"
	log "applied patches/unkernel-webadb-ui.patch onto unkernel $(git -C "$T" rev-parse --short HEAD)"
fi

# The saved-phone sets (/lineage/v12/**: sets.json, the per-look manifests and the full/data/diff files)
# are not copied into this build: vercel.json rewrites /lineage/v12/:path* to the upstream wasmdroid
# site (https://wasmdroid.dev), which serves the same tree this page was built for. A fresh build
# otherwise ships no /lineage at all (assemble-site logs "0 set files at /lineage/") and every
# restore 404s at /lineage/v12/<ver>/<res>/set.json before falling back to a fresh boot.

# --- 2. the Android kernel (and the original build's facts) from the wasmdroid release -------------
WD_TAG=${WASMDROID_RELEASE_TAG:-}
[ -n "$WD_TAG" ] || WD_TAG=$(py get "$R/local/release.json" tag 2>/dev/null || true)
[ -n "$WD_TAG" ] || WD_TAG=v0.0.1
WD_BASE=https://github.com/Aditya1404Sal/wasmdroid/releases/download/$WD_TAG
PAGE_ZIP_NAME=wasmdroid-page.zip PAGE_ZIP_SHA= PAGE_ZIP_SIZE=
IMG_NAME= IMG_SHA= IMG_SIZE=
if [ "$WD_TAG" = "$(py get "$R/local/release.json" tag 2>/dev/null || true)" ]; then
	# the tag local/release.json pins: its facts (names, sizes, SHA-256s) are the expected values
	PAGE_ZIP_SHA=$(py get "$R/local/release.json" page.sha256)
	PAGE_ZIP_SIZE=$(py get "$R/local/release.json" page.size)
	IMG_NAME=$(py get "$R/local/release.json" image.name)
	IMG_SHA=$(py get "$R/local/release.json" image.sha256)
	IMG_SIZE=$(py get "$R/local/release.json" image.size)
else
	rel_file=$ART/dl/wd-release-$WD_TAG.json
	if api_get "repos/Aditya1404Sal/wasmdroid/releases/tags/$WD_TAG" >"$rel_file" 2>/dev/null; then
		read -r _n _s _d <<<"$(py asset '^wasmdroid-page.*\.zip$' "$rel_file" 2>/dev/null || true)"
		[ -n "${_n:-}" ] && { PAGE_ZIP_NAME=$_n PAGE_ZIP_SIZE=${_s:-} PAGE_ZIP_SHA=${_d:-}; }
		read -r _n _s _d <<<"$(py asset '^android-[0-9a-f]+\.erofs$' "$rel_file" 2>/dev/null || true)"
		[ -n "${_n:-}" ] && { IMG_NAME=$_n IMG_SIZE=${_s:-} IMG_SHA=${_d:-}; }
	fi
fi

EXPECT_VIRGL= EXPECT_GLUE= IMAGE_ID=
if [ -z "${WASMDROID_ANDROID_KERNEL:-}" ]; then
	dl "$WD_BASE/$PAGE_ZIP_NAME" "$ART/dl/$PAGE_ZIP_NAME" "$PAGE_ZIP_SHA" "$PAGE_ZIP_SIZE" \
		|| die "cannot download $WD_BASE/$PAGE_ZIP_NAME (preset WASMDROID_ANDROID_KERNEL to a built android kernel bundle instead)"
	py zipfind "$ART/dl/$PAGE_ZIP_NAME" "/_android/unkernel.wasm" "$ART/android-kernel/android-wasmdroid.wasm" >/dev/null \
		|| die "$PAGE_ZIP_NAME has no */_android/unkernel.wasm (preset WASMDROID_ANDROID_KERNEL)"
	export WASMDROID_ANDROID_KERNEL=$ART/android-kernel/android-wasmdroid.wasm
	WANT_KERNEL_SHA=${WASMDROID_ANDROID_KERNEL_SHA256:-$(tr -d '[:space:]' <"$R/site/android-kernel.sha256")}
	if [ "$(file_sha "$WASMDROID_ANDROID_KERNEL")" != "$WANT_KERNEL_SHA" ]; then
		die "the android kernel out of $PAGE_ZIP_NAME is not $WANT_KERNEL_SHA (site/android-kernel.sha256): \
preset WASMDROID_ANDROID_KERNEL, or WASMDROID_ANDROID_KERNEL_SHA256, or pick the release it was built for (WASMDROID_RELEASE_TAG)"
	fi
	log "android kernel $WASMDROID_ANDROID_KERNEL (sha256 ok)"
	# the original build's facts: the GL renderer it recorded, the image's id - for the checks in step 4
	if py zipfind "$ART/dl/$PAGE_ZIP_NAME" "/android-release.json" "$ART/android-kernel/android-release.orig.json" >/dev/null 2>&1; then
		EXPECT_VIRGL=$(py get "$ART/android-kernel/android-release.orig.json" build.virgl 2>/dev/null || true)
		EXPECT_GLUE=$(py get "$ART/android-kernel/android-release.orig.json" build.glue 2>/dev/null || true)
		IMAGE_ID=$(py get "$ART/android-kernel/android-release.orig.json" distro.imageId 2>/dev/null || true)
	fi
fi

# --- 3. the Android image ---------------------------------------------------------------------------
if [ -z "${WASMDROID_IMAGE_DIR:-}" ]; then
	[ -n "$IMG_NAME" ] || die "no android image asset known for wasmdroid release $WD_TAG (preset WASMDROID_IMAGE_DIR to a folder with android.erofs and android.id)"
	dl "$WD_BASE/$IMG_NAME" "$ART/image/android.erofs" "$IMG_SHA" "$IMG_SIZE" \
		|| die "cannot download $WD_BASE/$IMG_NAME (preset WASMDROID_IMAGE_DIR to a folder with android.erofs and android.id)"
	export WASMDROID_IMAGE_DIR=$ART/image
fi
if [ ! -f "$WASMDROID_IMAGE_DIR/android.id" ]; then
	id=${IMAGE_ID:-${IMG_NAME%.erofs}}
	if [ "$WASMDROID_IMAGE_DIR" = "$ART/image" ] && [ -n "$id" ]; then
		printf %s "$id" >"$WASMDROID_IMAGE_DIR/android.id"
		log "image id $id"
	elif [ -n "$id" ]; then
		warn "$WASMDROID_IMAGE_DIR/android.id is missing (the image id is $id); build-site.sh tolerates it, the page then names no image id"
	fi
fi

# --- 4. the base kernel, the GL renderer and the smallest distro, from the unkernel release ---------
UK_BASE=https://github.com/pithings/unkernel/releases/download
if [ -z "${KW_KERNEL:-}" ] || [ -z "${KW_DISTROS:-}" ] || [ -z "${KW_GL:-}" ]; then
	WANT_ABI=
	if [ -f "$T/include/kw_emu.h" ]; then
		WANT_ABI=$(grep -oE '#define[[:space:]]+KW_ABI_VERSION[[:space:]]+[0-9]+' "$T/include/kw_emu.h" | grep -oE '[0-9]+$' || true)
	fi
	UK_TAG= UK_PAGE=
	if [ -n "${WASMDROID_UNKERNEL_RELEASE_TAG:-}" ]; then
		UK_TAG=$WASMDROID_UNKERNEL_RELEASE_TAG
		UK_PAGE=$ART/dl/page-$UK_TAG.json
		dl "$UK_BASE/$UK_TAG/page.json" "$UK_PAGE" || die "cannot download page.json of unkernel release $UK_TAG"
	else
		LATEST=
		if api_get "repos/pithings/unkernel/releases/latest" >"$ART/dl/uk-latest.json" 2>/dev/null; then
			LATEST=$(py apitag "$ART/dl/uk-latest.json" 2>/dev/null || true)
		fi
		for cand in "$LATEST" "$PINNED_UNKERNEL_TAG"; do
			[ -n "$cand" ] || continue
			page=$ART/dl/page-$cand.json
			dl "$UK_BASE/$cand/page.json" "$page" || { warn "page.json of $cand does not download"; continue; }
			abi=$(py get "$page" abi 2>/dev/null || true)
			if [ -n "$WANT_ABI" ] && [ "$abi" != "$WANT_ABI" ]; then
				warn "unkernel release $cand has kwemu ABI $abi, this checkout wants $WANT_ABI; trying the next"
				continue
			fi
			if [[ $EXPECT_VIRGL =~ ^[0-9a-f]{64}$ && $EXPECT_GLUE =~ ^[0-9a-f]{64}$ ]]; then
				gl_wasm_sha= gl_mjs_sha=
				{ read -r gl_wasm_sha; read -r gl_mjs_sha; } <<<"$(py glshas "$page" 2>/dev/null || true)" || true
				if [ "${gl_wasm_sha:-}" != "$EXPECT_VIRGL" ] || [ "${gl_mjs_sha:-}" != "$EXPECT_GLUE" ]; then
					warn "unkernel release $cand's GL renderer is not the one the wasmdroid release was built with; trying the next"
					continue
				fi
			fi
			UK_TAG=$cand UK_PAGE=$page
			break
		done
		if [ -z "$UK_TAG" ]; then
			UK_TAG=$PINNED_UNKERNEL_TAG UK_PAGE=$ART/dl/page-$PINNED_UNKERNEL_TAG.json
			[ -f "$UK_PAGE" ] || die "cannot download page.json of unkernel release $UK_TAG (preset KW_KERNEL, KW_DISTROS and KW_GL)"
			warn "no release passed the ABI/GL checks; using the pinned $UK_TAG anyway (its files are self-consistent - a build records their hashes)"
		fi
	fi
	log "unkernel release $UK_TAG (page.json: $UK_PAGE)"

	if [ -z "${KW_KERNEL:-}" ]; then
		read -r k_file k_size k_sha <<<"$(py get "$UK_PAGE" kernel.file) $(py get "$UK_PAGE" kernel.size) $(py get "$UK_PAGE" kernel.sha256)"
		[ -n "$k_file" ] || die "page.json of $UK_TAG names no base kernel"
		dest=$ART/base-kernel/$k_file
		dl "$UK_BASE/$UK_TAG/$k_file" "$dest" "$k_sha" "$k_size" || die "cannot download $k_file of unkernel release $UK_TAG"
		if [ "${k_file%.gz}" != "$k_file" ]; then # a gzipped bundle: the build reads the bundle itself
			gzip -dc "$dest" >"$dest.raw" && mv "$dest.raw" "${dest%.gz}"
			dest=${dest%.gz}
		fi
		export KW_KERNEL=$dest
	fi

	if [ -z "${KW_DISTROS:-}" ]; then
		read -r d_file d_size d_sha <<<"$(py mindistro "$UK_PAGE")"
		[ -n "$d_file" ] || die "page.json of $UK_TAG lists no distro image"
		dl "$UK_BASE/$UK_TAG/$d_file" "$ART/distros/$d_file" "$d_sha" "$d_size" \
			|| die "cannot download $d_file of unkernel release $UK_TAG"
		# distros.json only names the image ids scanImages() attaches; absent is fine
		dl "$UK_BASE/$UK_TAG/distros.json" "$ART/distros/distros.json" \
			|| warn "distros.json of $UK_TAG does not download; the distro goes unnamed"
		export KW_DISTROS=$ART/distros
	fi

	if [ -z "${KW_GL:-}" ]; then
		_w= _m=
		{ read -r _w; read -r _m; } <<<"$(py glshas "$UK_PAGE" 2>/dev/null || true)" || true
		[ -n "${_w:-}" ] && [ -n "${_m:-}" ] || die "unkernel release $UK_TAG has no GL renderer in page.json (the Android page needs virgl.mjs + virgl.wasm; preset KW_GL)"
		for f in virgl.mjs virgl.wasm; do
			sha=$([ "$f" = virgl.wasm ] && echo "$_w" || echo "$_m")
			dl "$UK_BASE/$UK_TAG/$f" "$ART/gl/$f" "$sha" || die "cannot download $f of unkernel release $UK_TAG"
		done
		export KW_GL=$ART/gl
	fi
fi

# --- 5. the relay programs --------------------------------------------------------------------------
if [ -z "${RELAY_BIN_DIR:-}" ]; then
	RELAY_TAG=${WASMDROID_RELAY_RELEASE:-}
	if [ -z "$RELAY_TAG" ]; then
		if api_get "repos/Aditya1404Sal/wasmdroid/releases?per_page=20" >"$ART/dl/wd-releases.json" 2>/dev/null; then
			RELAY_TAG=$(py relaytag "$ART/dl/wd-releases.json" 2>/dev/null || true)
		fi
	fi
	[ -n "$RELAY_TAG" ] || RELAY_TAG=relay-v0.0.3
	RB=$ART/relay
	dl "https://github.com/Aditya1404Sal/wasmdroid/releases/download/$RELAY_TAG/SHA256SUMS" "$RB/SHA256SUMS" \
		|| die "cannot download SHA256SUMS of wasmdroid release $RELAY_TAG (preset RELAY_BIN_DIR, e.g. from relay/build.sh OUT)"
	for prog in wasmdroid-relay-darwin-amd64 wasmdroid-relay-darwin-arm64 wasmdroid-relay-linux-amd64 \
		wasmdroid-relay-linux-arm64 wasmdroid-relay-windows-amd64.exe wasmdroid-relay-windows-arm64.exe; do
		dl "https://github.com/Aditya1404Sal/wasmdroid/releases/download/$RELAY_TAG/$prog" "$RB/$prog" \
			|| die "cannot download $prog of wasmdroid release $RELAY_TAG"
	done
	(cd "$RB" && sha256sum -c SHA256SUMS >/dev/null) || die "the relay programs of $RELAY_TAG do not match their SHA256SUMS"
	# both relay scripts pin the sums; a release whose sums are not the pins would be refused by them
	PINS=$(py kpins "$R/relay/relay.sh" 2>/dev/null || true)
	if [ -n "$PINS" ] && [ "$PINS" != "$(cat "$RB/SHA256SUMS")" ]; then
		warn "the relay programs of $RELAY_TAG are not the ones relay/relay.sh pins; building them from this tree"
		have go || die "no Go in the build environment to rebuild the relay (preset RELAY_BIN_DIR from relay/build.sh OUT)"
		bash "$R/relay/build.sh" "$ART/relay-built"
		if [ "$PINS" = "$(cat "$ART/relay-built/SHA256SUMS")" ]; then
			RB=$ART/relay-built
		else
			die "the relay built from this tree does not match relay/relay.sh's pins either; update the pins or preset RELAY_BIN_DIR"
		fi
	fi
	export RELAY_BIN_DIR=$RB
	log "relay programs from wasmdroid release $RELAY_TAG"
fi

# --- 6. pnpm (build-site.sh runs pnpm build:web in unkernel/) -----------------------------------------
node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
[ "$node_major" -ge 24 ] 2>/dev/null || warn "node $(node -v) is older than unkernel's engines (>=24); Vercel selects Node from .nvmrc - set the project's Node.js version to 24"
# A stale global pnpm must never be picked up: Vercel's image finds /pnpm6/node_modules/.bin/pnpm
# (6.35.1) first, and that crashes on Node 24 (ERR_PNPM_META_FETCH_FAIL ... URLSearchParams).
# Always install a fresh pnpm 10 into /tmp/pnpm10 and put it first on PATH, so `command -v pnpm`
# inside site/build-site.sh resolves there and never to /pnpm6.
log "installing pnpm@10 into /tmp/pnpm10 (a preinstalled pnpm such as /pnpm6 6.35.1 is not used)"
npm install -g pnpm@10 --prefix /tmp/pnpm10 || die "cannot install pnpm@10 into /tmp/pnpm10"
export PATH="/tmp/pnpm10/bin:$PATH"
hash -r 2>/dev/null || true
have pnpm || die "pnpm is unavailable after installing pnpm@10 into /tmp/pnpm10"
PNPM_MAJOR=$(pnpm --version 2>/dev/null | cut -d. -f1)
[ "$PNPM_MAJOR" = "10" ] || die "pnpm on PATH is $(pnpm --version 2>/dev/null) at $(command -v pnpm); expected the fresh pnpm 10 in /tmp/pnpm10/bin"
log "pnpm $(pnpm --version) at $(command -v pnpm)"
(cd "$T" && pnpm install --frozen-lockfile) || (cd "$T" && pnpm install --no-frozen-lockfile)

# --- hand over ---------------------------------------------------------------------------------------
log "WASMDROID_ANDROID_KERNEL=$WASMDROID_ANDROID_KERNEL"
log "WASMDROID_IMAGE_DIR=$WASMDROID_IMAGE_DIR"
log "KW_KERNEL=$KW_KERNEL KW_DISTROS=$KW_DISTROS KW_GL=$KW_GL"
log "RELAY_BIN_DIR=$RELAY_BIN_DIR"
# site/build-site.sh passes KW_BASE, KW_ANDROID_KERNEL_URL and KW_ANDROID_DISTRO_URL to the vite build
# itself, so android-release.json is written when its inputs are whole. The image is never copied into
# site/dist (the build only reads its hashes); the page loads it later from DISTRO_URL. The default is the
# same-origin /files/distros/android.erofs, which vercel.json rewrites to api/distro.mjs - a Range-
# forwarding proxy to the wasmdroid release asset (github.com/Aditya1404Sal/wasmdroid v0.0.1). A plain
# external rewrite does not reliably forward Range to github.com's redirecting asset store (the kernel
# worker's first range fetch dies with "Failed to fetch"), and a direct cross-origin URL would need CORS
# and Cross-Origin-Resource-Policy from that store, which it does not send.
export DISTRO_URL=${DISTRO_URL:-/files/distros/android.erofs}
log "DISTRO_URL=$DISTRO_URL (the android page's KW_ANDROID_DISTRO_URL; KW_BASE and KW_ANDROID_KERNEL_URL are set by site/build-site.sh)"
# Fail here, loudly, instead of downstream: with an input missing (or KW_GL off) androidSource() returns
# null silently, the vite build still succeeds, and only assemble-site notices the missing release file.
for f in "$WASMDROID_ANDROID_KERNEL" "$WASMDROID_IMAGE_DIR/android.erofs" "$KW_KERNEL" "$KW_GL/virgl.mjs" "$KW_GL/virgl.wasm" "$RELAY_BIN_DIR/SHA256SUMS"; do
	[ -f "$f" ] || die "missing build input: $f (preset it correctly or unset the preset so it can be downloaded)"
done
ls "$KW_DISTROS"/*.erofs >/dev/null 2>&1 || ls "$KW_DISTROS"/*.ext4 >/dev/null 2>&1 \
	|| die "KW_DISTROS=$KW_DISTROS holds no distro image (.erofs/.ext4)"
set +e
bash "$R/site/build-site.sh"
rc=$?
set -e
[ "$rc" -eq 0 ] && exit 0
logtail=${BUILD_LOG:-$R/logs/build-site.log}
echo "[vercel-build] error: site/build-site.sh failed (exit $rc); the vite build log's kernel/android lines:" >&2
[ -f "$logtail" ] && grep -E "\[kernel\]|Error|error" "$logtail" | tail -n 40 >&2
exit $rc

