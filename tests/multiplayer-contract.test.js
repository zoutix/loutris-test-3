"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");

const root = path.join(__dirname, "..");
const migrations = fs.readdirSync(path.join(root, "supabase", "migrations"))
  .filter((file) => /^\d+_.*\.sql$/.test(file))
  .sort()
  .map((file) => fs.readFileSync(path.join(root, "supabase", "migrations", file), "utf8"))
  .join("\n");
const frontend = ["net.js", "supabase.js", "screens/play.js", "screens/match.js", "screens/meta2.js"]
  .map((file) => fs.readFileSync(path.join(root, "js", file), "utf8"))
  .join("\n");

test("online client has one Supabase transport and no bot fallback", () => {
  assert.doesNotMatch(frontend, /BroadcastChannel/);
  assert.doesNotMatch(frontend, /Data\.botForElo|START VS BOT|Net\.createRoom|Net\.matchMsg|Net\.onMatchMsg/);
  assert.doesNotMatch(frontend, /SUPABASE_SERVICE_ROLE|service_role|private_key/i);
  assert.match(frontend, /joinMatchmaking/);
  assert.match(frontend, /submitGuess/);
  assert.match(frontend, /subscribeMatch/);
});

test("database contract owns state, timers, RLS, and idempotency", () => {
  for (const name of ["matchmaking_queue", "matches", "match_players", "match_moves", "match_events", "match_results", "player_presence", "match_challenges"]) {
    assert.match(migrations, new RegExp(`create table if not exists public\\.${name}`));
  }
  assert.match(migrations, /status in \('waiting','starting','active','completed','abandoned','cancelled'\)/);
  assert.match(migrations, /turn_started_at timestamptz/);
  assert.match(migrations, /turn_deadline timestamptz/);
  assert.match(migrations, /max_attempts smallint not null default 7/);
  assert.match(migrations, /duel_attempt_limit/);
  assert.match(migrations, /unique \(match_id, action_id\)/);
  assert.match(migrations, /for update/);
  assert.match(migrations, /for update skip locked/);
  assert.match(migrations, /hashtextextended\(p_mode \|\| ':' \|\| p_length::text/);
  assert.match(migrations, /alter table public\.matches enable row level security/);
  assert.match(migrations, /revoke (?:all|insert, update, delete) on [^;]*public\.matches/);
  assert.match(migrations, /revoke select on public\.player_presence from anon, authenticated/);
  assert.match(migrations, /grant select \(match_id, user_id, player_no/);
  assert.match(migrations, /case when v_match\.status in \('completed','abandoned'\) then v_match\.answer else null end/);
  assert.match(migrations, /create or replace function public\.finalize_match/);
  assert.match(migrations, /settlement_key is null/);
  assert.match(migrations, /connection_generation bigint not null default 0/);
  assert.match(migrations, /connection_generation = p_connection_generation/);
  assert.match(migrations, /connection_state = 'grace'/);
  assert.match(migrations, /last_heartbeat_at < v_now - interval '45 seconds'/);
  assert.match(migrations, /public\.remove_friend/);
});

test("legacy SQL is isolated from the production path", () => {
  const legacy = path.join(root, "supabase", "legacy");
  assert.ok(fs.existsSync(path.join(legacy, "README.md")));
  assert.equal(fs.readdirSync(path.join(root, "supabase")).filter((file) => file.endsWith(".sql") && file !== "schema.sql").length, 1, "only seed.sql remains outside migrations/schema");
  assert.match(fs.readFileSync(path.join(legacy, "README.md"), "utf8"), /not part of the production deployment path/i);
});

test("canonical bootstrap contains the migration chain", () => {
  const schema = fs.readFileSync(path.join(root, "supabase", "schema.sql"), "utf8");
  assert.match(schema, /0001_core_profiles_words\.sql/);
  assert.match(schema, /0006_social_history_cleanup\.sql/);
  assert.match(schema, /public\.join_matchmaking/);
  assert.match(schema, /public\.submit_guess/);
});
