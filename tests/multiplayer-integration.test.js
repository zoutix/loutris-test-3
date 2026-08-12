"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const crypto = require("node:crypto");

const enabled = process.env.LOUTRIS_RUN_INTEGRATION === "1";
const baseUrl = process.env.SUPABASE_URL;
const publishableKey = process.env.SUPABASE_PUBLISHABLE_KEY;
const accounts = [
  { email: process.env.LOUTRIS_TEST_EMAIL_A, password: process.env.LOUTRIS_TEST_PASSWORD_A },
  { email: process.env.LOUTRIS_TEST_EMAIL_B, password: process.env.LOUTRIS_TEST_PASSWORD_B }
];
const ready = enabled && baseUrl && publishableKey && accounts.every((account) => account.email && account.password);
const skipReason = "requires LOUTRIS_RUN_INTEGRATION=1, a disposable Supabase project, and two test accounts";

async function signIn(account) {
  const response = await fetch(`${baseUrl.replace(/\/$/, "")}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers: { apikey: publishableKey, "Content-Type": "application/json" },
    body: JSON.stringify({ email: account.email, password: account.password })
  });
  const body = await response.json();
  assert.equal(response.ok, true, `sign-in failed: ${body.error_description || body.msg || response.status}`);
  assert.ok(body.access_token);
  assert.ok(body.user && body.user.id);
  return { token: body.access_token, userId: body.user.id };
}

async function rpc(token, name, args) {
  const response = await fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { apikey: publishableKey, Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify(args || {})
  });
  const body = await response.json();
  assert.equal(response.ok, true, `${name} failed: ${JSON.stringify(body)}`);
  return body;
}

function matchFrom(result) {
  return result && result.match && result.match.id ? result.match : null;
}

test("disposable Supabase concurrent multiplayer adversarial flow", { skip: !ready ? skipReason : false }, async () => {
  const [sessionA, sessionB] = await Promise.all(accounts.map(signIn));
  const tokenA = sessionA.token;
  const tokenB = sessionB.token;
  const profilesBefore = await Promise.all([
    fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/profiles?id=eq.${sessionA.userId}&select=elo`, { headers: { apikey: publishableKey, Authorization: `Bearer ${tokenA}` } }).then((response) => response.json()),
    fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/profiles?id=eq.${sessionB.userId}&select=elo`, { headers: { apikey: publishableKey, Authorization: `Bearer ${tokenB}` } }).then((response) => response.json())
  ]);
  const requestA = crypto.randomUUID();
  const requestB = crypto.randomUUID();
  const [joinA, joinB] = await Promise.all([
    rpc(tokenA, "join_matchmaking", { p_mode: "casual", p_length: 5, p_request_id: requestA }),
    rpc(tokenB, "join_matchmaking", { p_mode: "casual", p_length: 5, p_request_id: requestB })
  ]);
  const matchA = matchFrom(joinA);
  const matchB = matchFrom(joinB);
  assert.ok(matchA || matchB, "concurrent joins must eventually produce or expose a match");

  const stateA = matchA || await rpc(tokenA, "get_queue_status", { p_request_id: requestA });
  const stateB = matchB || await rpc(tokenB, "get_queue_status", { p_request_id: requestB });
  const authoritativeA = matchFrom(stateA);
  const authoritativeB = matchFrom(stateB);
  assert.ok(authoritativeA && authoritativeB, "both sessions must recover the same match");
  assert.equal(authoritativeA.id, authoritativeB.id);
  assert.equal(authoritativeA.max_attempts, 7);
  const limits = authoritativeA.players.map((player) => player.attempt_limit).sort((a, b) => a - b);
  assert.deepEqual(limits, [3, 4]);
  assert.equal(authoritativeA.answer, null, "active answer must remain secret");

  const starter = authoritativeA.starter_id;
  const firstPlayer = authoritativeA.players.find((player) => player.user_id === starter);
  assert.ok(firstPlayer);
  const firstToken = firstPlayer.user_id === sessionA.userId ? tokenA : tokenB;
  const secondToken = firstToken === tokenA ? tokenB : tokenA;
  const wrongTurn = await rpc(secondToken, "submit_guess", {
    p_match_id: authoritativeA.id,
    p_action_id: crypto.randomUUID(),
    p_expected_round: authoritativeA.current_round,
    p_expected_row: authoritativeA.current_row,
    p_guess: "arise"
  });
  assert.equal(wrongTurn.ok, false);
  assert.equal(wrongTurn.error, "NOT_YOUR_TURN");
  const actionId = crypto.randomUUID();
  const moveArgs = {
    p_match_id: authoritativeA.id,
    p_action_id: actionId,
    p_expected_round: authoritativeA.current_round,
    p_expected_row: authoritativeA.current_row,
    p_guess: "arise"
  };
  const [firstMove, secondMove] = await Promise.all([rpc(firstToken, "submit_guess", moveArgs), rpc(firstToken, "submit_guess", { ...moveArgs, p_action_id: crypto.randomUUID() })]);
  const successfulMoves = [firstMove, secondMove].filter((result) => result && result.ok === true && result.replayed !== true);
  assert.equal(successfulMoves.length, 1, "simultaneous submissions from one player must commit one move");

  const replay = await rpc(firstToken, "submit_guess", moveArgs);
  assert.equal(replay.ok, true);
  assert.equal(replay.replayed, true);

  const latest = matchFrom(await rpc(tokenA, "get_match_state", { p_match_id: authoritativeA.id }));
  assert.ok(latest);
  assert.equal(latest.moves.length, 1);
  assert.equal(latest.answer, null);

  const staleConnection = await rpc(firstToken, "heartbeat_match", { p_match_id: authoritativeA.id, p_connection_id: "integration-new", p_connection_generation: null });
  assert.equal(staleConnection.ok, true);
  const staleDisconnect = await rpc(firstToken, "mark_match_disconnected", { p_match_id: authoritativeA.id, p_connection_id: "integration-old", p_connection_generation: 0 });
  assert.equal(staleDisconnect.ok, true);
  assert.equal(staleDisconnect.stale, true);

  const forbidden = await fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/matches?select=answer&id=eq.${authoritativeA.id}`, {
    headers: { apikey: publishableKey, Authorization: `Bearer ${tokenA}` }
  });
  const forbiddenBody = await forbidden.text();
  assert.ok(!forbidden.ok || forbiddenBody === "[]", "direct match reads must not expose authoritative rows");

  await rpc(secondToken, "forfeit_match", { p_match_id: authoritativeA.id, p_action_id: crypto.randomUUID() });
  const finalA = matchFrom(await rpc(tokenA, "get_match_state", { p_match_id: authoritativeA.id }));
  assert.ok(finalA.answer, "terminal state may reveal the answer");
  assert.equal(finalA.results.length, 2);
  assert.equal(new Set(finalA.results.map((result) => result.user_id)).size, 2);
  const profilesAfter = await Promise.all([
    fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/profiles?id=eq.${sessionA.userId}&select=elo`, { headers: { apikey: publishableKey, Authorization: `Bearer ${tokenA}` } }).then((response) => response.json()),
    fetch(`${baseUrl.replace(/\/$/, "")}/rest/v1/profiles?id=eq.${sessionB.userId}&select=elo`, { headers: { apikey: publishableKey, Authorization: `Bearer ${tokenB}` } }).then((response) => response.json())
  ]);
  assert.deepEqual(profilesAfter.map((rows) => rows[0] && rows[0].elo), profilesBefore.map((rows) => rows[0] && rows[0].elo), "Casual settlement must not change Elo");
});
