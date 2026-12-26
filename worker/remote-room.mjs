// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Aditya Salunkhe
// A Remote Play room (PC -> phone): the Durable Object where a PC page (side=host) and a phone (side=guest)
// swap WebRTC signaling — one offer, one answer, ICE candidates, and bye. Nothing else passes: the video and the
// touches travel peer to peer once the host accepts. The room lives 10 minutes from the host's join, keeps
// nothing in storage, and holds at most one host and one guest. A guest's offer that arrives before the host
// waits for it. Node runs Remote for the tests and serve-local; RemoteRoom needs the Workers runtime.
// (A static deploy without Durable Objects — for example on Vercel — points the page at an external signaling
// server speaking this same /remote/<token>?side= protocol; see remote-link.ts.)

import { MSG_MAX, PING, PONG, sdpRefusal } from "./share-room.mjs";

export const REMOTE_MS = 600000;
export const NO_ROOM = 4404;
export const TAKEN = 4409;
export const TOO_MANY = 4429;
const JOINS_PER_MIN = 20;
const JOIN_WINDOW_MS = 60000;
const enc = new TextEncoder();

function say(sock, text) {
	try {
		sock.send(text);
	} catch {}
}
const put = (sock, msg) => say(sock, JSON.stringify(msg));
function shut(sock, code, reason) {
	try {
		sock.close(code, reason);
	} catch {}
}

function parse(text) {
	if (typeof text !== "string" || text.length > MSG_MAX || enc.encode(text).length > MSG_MAX) return null;
	try {
		const msg = JSON.parse(text);
		return msg !== null && typeof msg === "object" && !Array.isArray(msg) ? msg : null;
	} catch {
		return null;
	}
}

/** One remote room over plain sockets and injected time, so Node can test it and serve-local can run it. */
export class Remote {
	#now;
	#setTimer;
	#clearTimer;
	#host = null;
	#guest = null;
	#pendingOffer = null;
	#timer = null;
	#joins = [];

	constructor({ now, setTimer, clearTimer }) {
		this.#now = now;
		this.#setTimer = setTimer;
		this.#clearTimer = clearTimer;
	}

	connect(sock, side) {
		if (side !== "host" && side !== "guest") return shut(sock, 4400, "bad side");
		if (side === "host" && this.#host) return shut(sock, TAKEN, "taken");
		if (side === "guest" && this.#guest) return shut(sock, TAKEN, "taken");
		const now = this.#now();
		this.#joins = this.#joins.filter((t) => now - t < JOIN_WINDOW_MS);
		if (this.#joins.length >= JOINS_PER_MIN) return shut(sock, TOO_MANY, "too many");
		this.#joins.push(now);
		sock.__remoteSide = side;
		if (side === "host") {
			this.#host = sock;
			// The room's life runs from the host's join; a guest-first timer (if any) is replaced.
			if (this.#timer) this.#clearTimer(this.#timer);
			this.#timer = this.#setTimer(() => this.#expire(), REMOTE_MS);
			if (this.#pendingOffer && this.#guest) {
				put(sock, this.#pendingOffer);
				this.#pendingOffer = null;
			}
		} else {
			this.#guest = sock;
			if (!this.#host) {
				// A guest before its host: it waits (its offer follows and is held), up to the room's life.
				if (!this.#timer) this.#timer = this.#setTimer(() => this.#expire(), REMOTE_MS);
			}
		}
	}

	#expire() {
		this.#timer = null;
		const host = this.#host;
		const guest = this.#guest;
		this.#host = this.#guest = null;
		this.#pendingOffer = null;
		if (guest && host) put(guest, { t: "bye" });
		if (guest && !host) shut(guest, NO_ROOM, "no room");
		if (host) shut(host, 1000, "expired");
		if (guest && host) shut(guest, 1000, "expired");
	}

	message(sock, text) {
		const side = sock.__remoteSide;
		if (side !== "host" && side !== "guest") return;
		const m = parse(text);
		if (!m || typeof m.t !== "string") return;
		if (m.t === "ping") return say(sock, PONG);
		if (m.t === "bye") {
			if (side === "guest") {
				this.#pendingOffer = null;
				this.#guest = null;
				if (this.#host) put(this.#host, { t: "bye" });
			} else {
				const guest = this.#guest;
				this.#guest = null;
				this.#pendingOffer = null;
				if (guest) put(guest, { t: "bye" });
			}
			return;
		}
		if ((m.t === "offer" || m.t === "answer") && typeof m.sdp === "string" && !sdpRefusal(m.sdp)) {
			const msg = { t: m.t, sdp: m.sdp };
			if (side === "guest" && m.t === "offer") {
				this.#pendingOffer = msg;
				if (this.#host) {
					put(this.#host, msg);
					this.#pendingOffer = null;
				}
			} else if (side === "host" && m.t === "answer") {
				if (this.#guest) put(this.#guest, msg);
			}
			return;
		}
		const cand = typeof m.candidate === "object" && m.candidate !== null ? m.candidate : m.c;
		if (m.t === "ice" && typeof cand === "object" && cand !== null) {
			const to = side === "guest" ? this.#host : this.#guest;
			if (to) put(to, { t: "ice", candidate: cand });
		}
	}

	closed(sock) {
		const side = sock.__remoteSide;
		if (side === "host" && this.#host === sock) {
			this.#host = null;
			if (this.#timer) {
				this.#clearTimer(this.#timer);
				this.#timer = null;
			}
			if (this.#guest) put(this.#guest, { t: "bye" });
			this.#pendingOffer = null;
		} else if (side === "guest" && this.#guest === sock) {
			this.#guest = null;
			this.#pendingOffer = null;
			if (this.#host) put(this.#host, { t: "bye" });
		}
	}
}

/** What the room holds for one connecting socket: its frames and close wait until fetch knows the runtime socket. */
class Sock {
	#ws = null;
	#early = [];
	closed = null;

	send(text) {
		if (this.#ws) this.#ws.send(text);
		else this.#early.push(text);
	}

	close(code, reason) {
		if (this.#ws) this.#ws.close(code, reason);
		else this.closed ??= [code, reason];
	}

	bind(ws) {
		this.#ws = ws;
		for (const text of this.#early.splice(0)) say(ws, text);
		if (this.closed) shut(ws, ...this.closed);
	}
}

/** The Durable Object: one Remote per instance, made at its first fetch; nothing is written to storage. */
export class RemoteRoom {
	#ctx;
	#room = null;
	#socks = new Map();

	constructor(ctx) {
		this.#ctx = ctx;
		ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair(PING, PONG));
	}

	async fetch(request) {
		const url = new URL(request.url);
		if (!/^\/remote\/([0-9a-f]{8}|[0-9a-f]{32})$/.test(url.pathname)) return new Response("not found\n", { status: 404 });
		if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("websocket only\n", { status: 426 });
		this.#room ??= new Remote({
			now: () => Date.now(),
			setTimer: (fn, ms) => setTimeout(fn, ms),
			clearTimer: (h) => clearTimeout(h),
		});
		const sock = new Sock();
		this.#room.connect(sock, url.searchParams.get("side") ?? "");
		const [client, server] = Object.values(new WebSocketPair());
		if (sock.closed) server.accept();
		else {
			this.#ctx.acceptWebSocket(server);
			this.#socks.set(server, sock);
		}
		sock.bind(server);
		return new Response(null, { status: 101, webSocket: client });
	}

	webSocketMessage(ws, message) {
		const sock = this.#socks.get(ws);
		if (this.#room && sock) return this.#room.message(sock, message);
		shut(ws, NO_ROOM, "no room");
	}

	webSocketClose(ws) {
		this.#gone(ws);
		shut(ws, 1000, "");
	}

	webSocketError(ws) {
		this.#gone(ws);
	}

	#gone(ws) {
		const sock = this.#socks.get(ws);
		this.#socks.delete(ws);
		if (sock) this.#room?.closed(sock);
	}
}
