// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Aditya Salunkhe
// Tests for a Remote Play room: fake sockets and a fake clock drive Remote (worker/remote-room.mjs).
//
//   node --test worker/remote-room.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { Remote, REMOTE_MS, TAKEN } from "./remote-room.mjs";

function fakeSock() {
	return {
		got: [],
		closes: [],
		send(text) {
			this.got.push(JSON.parse(text));
		},
		close(code) {
			this.closes.push(code);
		},
	};
}

function makeRoom() {
	let now = 1000000;
	const timers = new Map();
	let seq = 0;
	const room = new Remote({
		now: () => now,
		setTimer: (fn, ms) => {
			const id = ++seq;
			timers.set(id, { at: now + ms, fn });
			return id;
		},
		clearTimer: (id) => timers.delete(id),
	});
	return {
		room,
		advance(ms) {
			const end = now + ms;
			for (;;) {
				let next = null;
				for (const [id, t] of timers) if (t.at <= end && (!next || t.at < next[1].at)) next = [id, t];
				if (!next) break;
				timers.delete(next[0]);
				now = next[1].at;
				next[1].fn();
			}
			now = end;
		},
		connect(side) {
			const sock = fakeSock();
			room.connect(sock, side);
			return sock;
		},
		say: (sock, m) => room.message(sock, typeof m === "string" ? m : JSON.stringify(m)),
	};
}

const SDP = "v=0\r\no=- 1 2 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\na=fingerprint:sha-256 AB:CD\r\n";

test("a guest's offer reaches the host, the host's answer the guest, ICE both ways", () => {
	const h = makeRoom();
	const host = h.connect("host");
	const guest = h.connect("guest");
	h.say(guest, { t: "offer", sdp: SDP });
	assert.deepEqual(host.got, [{ t: "offer", sdp: SDP }]);
	h.say(host, { t: "answer", sdp: SDP });
	assert.deepEqual(guest.got, [{ t: "answer", sdp: SDP }]);
	h.say(guest, { t: "ice", candidate: { candidate: "c1" } });
	assert.deepEqual(host.got.at(-1), { t: "ice", candidate: { candidate: "c1" } });
	h.say(host, { t: "bye" });
	assert.deepEqual(guest.got.at(-1), { t: "bye" });
});

test("an offer before the host waits for it; a second guest is refused", () => {
	const h = makeRoom();
	const guest = h.connect("guest");
	h.say(guest, { t: "offer", sdp: SDP });
	const host = h.connect("host");
	assert.deepEqual(host.got, [{ t: "offer", sdp: SDP }]);
	const second = h.connect("guest");
	assert.deepEqual(second.closes, [TAKEN]);
});

test("the room expires: seats are let go and the guest is told", () => {
	const h = makeRoom();
	const host = h.connect("host");
	const guest = h.connect("guest");
	h.advance(REMOTE_MS);
	assert.deepEqual(host.closes, [1000]);
	assert.deepEqual(guest.got.at(-1), { t: "bye" });
	assert.deepEqual(guest.closes, [1000]);
});

test("a bad side and a bad message are refused or dropped, nothing crashes", () => {
	const h = makeRoom();
	const bad = h.connect("peer");
	assert.deepEqual(bad.closes, [4400]);
	const host = h.connect("host");
	h.say(host, "not json");
	h.say(host, { t: "offer", sdp: SDP }); // a host's offer goes nowhere
	assert.deepEqual(host.got, []);
});
