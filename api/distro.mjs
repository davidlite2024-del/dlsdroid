// GET/HEAD /files/distros/android.erofs (rewritten here in vercel.json): the served Android image, proxied
// from the wasmdroid release asset. The page's kernel worker opens the image with Range requests and needs
// 206 + Content-Range (unkernel/js/core/block.ts HttpBase.open); a plain external rewrite to github.com
// does not reliably forward Range to the redirecting release asset, so the fetch dies with "Failed to
// fetch" before any response. This handler forwards Range (and If-Range) upstream, follows github.com's
// redirect to its asset store server-side, and streams the 200/206 answer back same-origin - so no CORS
// or Cross-Origin-Resource-Policy from github.com is needed under the page's COEP: require-corp.
//
// ?probe=1 answers a small JSON diagnostic instead of the image (upstream HEAD and a 256-byte Range, for
// the pinned asset and for wasmdroid.dev's own copy): it exists so a broken delivery path can be told
// apart from a broken page without a browser. It serves no guest bytes.
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

const DISTRO_URL =
	"https://github.com/Aditya1404Sal/wasmdroid/releases/download/v0.0.1/android-25b3694716302df8.erofs";
const UPSTREAMS = {
	githubAsset: DISTRO_URL,
	wasmdroidDev: "https://wasmdroid.dev/files/distros/android.erofs",
	wasmdroidDevSha16: "https://wasmdroid.dev/files/distros/android-25b3694716302df8.erofs",
};
// The wasmdroid.dev probes wear a browser UA: its edge answers a bare datacenter client with 403, and a
// rewrite-proxied browser request would carry one - the probe should tell the two apart.
const PROBE_UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36";

export const config = { maxDuration: 60 };

const headOf = async (url) => {
	const r = await fetch(url, { method: "HEAD", redirect: "follow", headers: { "user-agent": PROBE_UA } });
	return {
		status: r.status,
		contentLength: r.headers.get("content-length"),
		contentType: r.headers.get("content-type"),
		acceptRanges: r.headers.get("accept-ranges"),
		etag: r.headers.get("etag"),
	};
};

const rangeOf = async (url) => {
	const r = await fetch(url, { headers: { range: "bytes=0-255", "user-agent": PROBE_UA }, redirect: "follow" });
	const buf = new Uint8Array(await r.arrayBuffer());
	return {
		status: r.status,
		contentRange: r.headers.get("content-range"),
		contentLength: r.headers.get("content-length"),
		bytes: buf.length,
		headHex: [...buf.slice(0, 8)].map((b) => b.toString(16).padStart(2, "0")).join(""),
	};
};

async function probe() {
	const out = {};
	for (const [name, url] of Object.entries(UPSTREAMS)) {
		const one = {};
		try {
			one.head = await headOf(url);
		} catch (e) {
			one.head = { error: String(e?.message ?? e) };
		}
		try {
			one.range = await rangeOf(url);
		} catch (e) {
			one.range = { error: String(e?.message ?? e) };
		}
		out[name] = one;
	}
	return out;
}

export default async function handler(req, res) {
	res.setHeader("access-control-allow-origin", "*");
	res.setHeader("access-control-allow-headers", "Range, If-Range");
	res.setHeader("access-control-allow-methods", "GET, HEAD, OPTIONS");
	res.setHeader("access-control-expose-headers", "Content-Range, Content-Length, Accept-Ranges, ETag, Last-Modified");
	res.setHeader("cross-origin-resource-policy", "cross-origin");
	res.setHeader("accept-ranges", "bytes");
	res.setHeader("cache-control", "no-store");

	if (req.method === "OPTIONS") {
		res.statusCode = 204;
		return res.end();
	}
	if (req.method !== "GET" && req.method !== "HEAD") {
		res.setHeader("allow", "GET, HEAD, OPTIONS");
		res.statusCode = 405;
		return res.end();
	}

	const url = new URL(req.url ?? "/", "http://distro.invalid");
	if (url.searchParams.has("probe")) {
		res.statusCode = 200;
		res.setHeader("content-type", "application/json; charset=utf-8");
		return res.end(JSON.stringify(await probe()));
	}

	const headers = {};
	if (req.headers.range) headers.range = req.headers.range;
	if (req.headers["if-range"]) headers["if-range"] = req.headers["if-range"];

	let upstream;
	try {
		upstream = await fetch(DISTRO_URL, { method: req.method, headers, redirect: "follow" });
	} catch (e) {
		res.statusCode = 502;
		res.setHeader("content-type", "text/plain; charset=utf-8");
		return res.end(`distro proxy: upstream fetch failed (${e?.message ?? e})`);
	}

	res.statusCode = upstream.status;
	for (const name of ["content-type", "content-length", "content-range", "etag", "last-modified"]) {
		const value = upstream.headers.get(name);
		if (value) res.setHeader(name, value);
	}
	if (req.method === "HEAD" || !upstream.body) return res.end();

	try {
		await pipeline(Readable.fromWeb(upstream.body), res);
	} catch {
		// The client went away mid-range (or the upstream stream broke): if no headers went out yet the
		// 502 below still can; after them, only destroying the response is left.
		if (!res.headersSent) {
			res.statusCode = 502;
			res.setHeader("content-type", "text/plain; charset=utf-8");
			res.end("distro proxy: upstream stream failed");
		} else {
			res.destroy();
		}
	}
}
