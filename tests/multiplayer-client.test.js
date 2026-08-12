"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

function loadNet(supabase) {
  const timers = [];
  const listeners = {};
  const context = {
    window: {
      addEventListener(type, fn) { (listeners[type] ||= []).push(fn); }
    },
    Math,
    navigator: { onLine: true },
    setInterval(fn) { timers.push(fn); return timers.length; },
    clearInterval() {},
    setTimeout(fn) { timers.push(fn); return timers.length; },
    clearTimeout() {},
    crypto: { randomUUID: () => "00000000-0000-4000-8000-000000000001" },
    Supabase: supabase,
    Store: { get: () => ({ authed: true }) }
  };
  context.window.window = context.window;
  context.window.Supabase = supabase;
  context.window.crypto = context.crypto;
  context.window.navigator = context.navigator;
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "..", "js", "net.js"), "utf8"), context);
  return { Net: context.window.Net, timers, listeners };
}

function liveSupabase(overrides = {}) {
  return Object.assign({
    configured: true,
    isReady: () => true,
    isAuthed: () => true,
    userId: () => "me",
    setPresence(status, matchId, connectionId, generation, cb) { if (cb) cb({ ok: true, connection_generation: generation || 1 }, null); },
    heartbeatMatch(matchId, connectionId, generation, cb) { if (cb) cb({ ok: true, connection_generation: generation || 4 }, null); },
    markMatchDisconnected(matchId, connectionId, generation, cb) { if (cb) cb({ ok: true, stale: true, connection_generation: generation }, null); },
    onlineCount(cb) { cb(1); },
    subscribeChallenges() { return () => {}; },
    subscribeMatch() { return () => {}; }
  }, overrides);
}

test("unconfigured Supabase never starts a fake opponent", () => {
  let status = null;
  const { Net } = loadNet({ configured: false, isReady: () => false, isAuthed: () => false });
  Net.findMatch({ ranked: true, length: 5 }, () => assert.fail("must not create a match"), (value) => { status = value; });
  assert.equal(status.state, "offline");
  assert.equal(status.error, "AUTH_REQUIRED");
});

test("matchmaking delegates to server queue and reports a real match", () => {
  const calls = [];
  const supabase = liveSupabase({
    joinMatchmaking(mode, length, requestId, cb) {
      calls.push([mode, length, requestId]);
      cb({ match: { id: "match-1", ranked: true, players: [{ user_id: "me", player_no: 1 }, { user_id: "other", player_no: 2 }] } }, null);
    }
  });
  const { Net } = loadNet(supabase);
  let found = null;
  Net.findMatch({ ranked: true, length: 5 }, (match) => { found = match; });
  assert.deepEqual(calls[0].slice(0, 2), ["ranked", 5]);
  assert.equal(found.matchId, "match-1");
  assert.equal(found.type, "pvp");
  assert.equal(found.opponent.user_id, "other");
});

test("cancel invalidates a delayed matchmaking result", () => {
  let joinCallback;
  let cancelledRequest;
  let found = false;
  const supabase = liveSupabase({
    joinMatchmaking(mode, length, requestId, cb) { joinCallback = cb; },
    cancelMatchmaking(requestId, cb) { cancelledRequest = requestId; cb({ ok: true }, null); }
  });
  const { Net } = loadNet(supabase);
  Net.findMatch({ ranked: false, length: 5 }, () => { found = true; });
  Net.cancelMatchmaking();
  joinCallback({ match: { id: "late", players: [{ user_id: "me" }, { user_id: "other" }] } }, null);
  assert.equal(found, false);
  assert.match(cancelledRequest, /^[0-9a-f-]+$/);
});

test("reconnect stores the server connection generation and disconnect uses it", () => {
  const heartbeatCalls = [];
  const disconnectCalls = [];
  const supabase = liveSupabase({
    heartbeatMatch(matchId, connectionId, generation, cb) {
      heartbeatCalls.push([matchId, connectionId, generation]);
      cb({ ok: true, connection_generation: 9 }, null);
    },
    markMatchDisconnected(matchId, connectionId, generation, cb) {
      disconnectCalls.push([matchId, connectionId, generation]);
      cb({ ok: true }, null);
    }
  });
  const { Net } = loadNet(supabase);
  Net.reconnectMatch("m1", () => {});
  Net.disconnectMatch("m1");
  assert.equal(heartbeatCalls[0][0], "m1");
  assert.equal(heartbeatCalls[0][2], null);
  assert.equal(disconnectCalls[0][0], "m1");
  assert.equal(disconnectCalls[0][2], 9);
});

test("match channel events are de-duplicated by server sequence", () => {
  let eventHandler;
  const supabase = liveSupabase({
    subscribeMatch(id, onEvent) { eventHandler = onEvent; return () => {}; }
  });
  const { Net } = loadNet(supabase);
  const events = [];
  Net.subscribeMatch("m1", (event) => events.push(event));
  eventHandler({ sequence_no: 2, event_type: "turn_changed" });
  eventHandler({ sequence_no: 2, event_type: "turn_changed" });
  eventHandler({ sequence_no: 3, event_type: "match_completed" });
  assert.equal(events.length, 2);
  assert.equal(events[1].sequence_no, 3);
});
