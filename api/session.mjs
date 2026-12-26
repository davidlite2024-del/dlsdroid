// POST /session for the android page (unkernel/web/src/wasmdroid-session.ts): upstream this is the site
// Worker's endpoint - it verifies the Turnstile token and sets the `wd` cookie (12 h) that the big files
// need, answering with the x-wasmdroid: 1 marker the page's answerKind reads. On Vercel there is no Worker
// and nothing gates the files (the distro image is a public rewrite, the sets are static), so this function
// only has to speak the same protocol: 200 + x-wasmdroid: 1 + the cookie. When TURNSTILE_SECRET_KEY is
// preset it also verifies the token with Cloudflare first (with the build's test key, the matching test
// secret accepts any token); without it the token is accepted as a local run accepts its dummy one.
export default async function handler(req, res) {
	res.setHeader("x-wasmdroid", "1");
	res.setHeader("cache-control", "no-store");
	const reply = (status, body) => {
		res.statusCode = status;
		res.setHeader("content-type", "application/json");
		res.end(JSON.stringify(body));
	};
	if (req.method !== "POST") return reply(405, { error: "method not allowed" });
	let token = "";
	try {
		const chunks = [];
		for await (const chunk of req) chunks.push(chunk);
		token = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}")?.token ?? "";
	} catch {
		return reply(400, { error: "bad json" });
	}
	const secret = process.env.TURNSTILE_SECRET_KEY;
	if (secret) {
		try {
			const r = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
				method: "POST",
				headers: { "content-type": "application/x-www-form-urlencoded" },
				body: new URLSearchParams({ secret, response: token }),
			});
			const v = await r.json();
			if (!v.success) return reply(403, { error: "turnstile" });
		} catch {
			return reply(502, { error: "turnstile unreachable" });
		}
	}
	res.setHeader("set-cookie", "wd=1; Path=/; Max-Age=43200; Secure; HttpOnly; SameSite=Lax");
	return reply(200, { ok: true });
}
