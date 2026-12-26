// GET/HEAD /files/distros/android.erofs (rewritten here in vercel.json): the served Android image, proxied
// from the wasmdroid release asset. The page's kernel worker opens the image with Range requests and needs
// 206 + Content-Range (unkernel/js/core/block.ts HttpBase.open); a plain external rewrite to github.com
// does not reliably forward Range to the redirecting release asset, so the fetch dies with "Failed to
// fetch" before any response. This handler forwards Range (and If-Range) upstream, follows github.com's
// redirect to its asset store server-side, and streams the 200/206 answer back same-origin - so no CORS
// or Cross-Origin-Resource-Policy from github.com is needed under the page's COEP: require-corp.
const DISTRO_URL =
	"https://github.com/Aditya1404Sal/wasmdroid/releases/download/v0.0.1/android-25b3694716302df8.erofs";

export const config = { maxDuration: 60 };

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
		for await (const chunk of upstream.body) {
			if (!res.write(chunk)) await new Promise((resolve) => res.once("drain", resolve));
		}
	} catch {
		// The client went away mid-range; nothing useful can be sent on this response anymore.
	}
	return res.end();
}
