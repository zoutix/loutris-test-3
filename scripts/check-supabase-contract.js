"use strict";

const fs = require("node:fs");
const path = require("node:path");

const root = path.join(__dirname, "..");
const migrationDir = path.join(root, "supabase", "migrations");
const migrations = fs.readdirSync(migrationDir).filter((file) => /^\d+_.*\.sql$/.test(file)).sort();
const schema = fs.readFileSync(path.join(root, "supabase", "schema.sql"), "utf8");
const chain = migrations.map((file) => fs.readFileSync(path.join(migrationDir, file), "utf8")).join("\n");
const generated = ["-- LOUTRIS canonical Supabase bootstrap.", "-- Generated from supabase/migrations in lexical order.", "-- Apply this file once to a clean project, or apply the migration files in order.", "", ...migrations.flatMap((file) => ["-- ===== " + file + " =====", "", fs.readFileSync(path.join(migrationDir, file), "utf8").trim(), ""])]
  .join("\n").replace(/^commit;\n-- ===== /gm, "commit;\n\n-- ===== ").replace(/\n+$/, "\n");
if (schema !== generated) {
  console.error("supabase/schema.sql is out of sync with the canonical migration chain");
  process.exit(1);
}
const required = [
  "profiles",
  "game_words",
  "matchmaking_queue",
  "matches",
  "match_players",
  "match_moves",
  "match_events",
  "match_results",
  "player_presence",
  "friends",
  "friend_requests",
  "match_challenges",
  "leaderboard_global",
  "handle_new_user",
  "save_profile_settings",
  "evaluate_word",
  "join_matchmaking",
  "cancel_matchmaking",
  "get_queue_status",
  "get_match_state",
  "submit_guess",
  "heartbeat_match",
  "mark_match_disconnected",
  "expire_due_matches",
  "finalize_match",
  "send_friend_request",
  "respond_friend_request",
  "remove_friend",
  "send_match_challenge",
  "respond_match_challenge",
  "request_rematch"
];
const missing = required.filter((name) => !chain.includes(name) || !schema.includes(name));
if (missing.length) {
  console.error(`Missing Supabase contract objects: ${missing.join(", ")}`);
  process.exit(1);
}
if (migrations.length < 6 || !migrations.every((file, index) => file.startsWith(String(index + 1).padStart(4, "0") + "_"))) {
  console.error("Supabase migrations are missing or not ordered");
  process.exit(1);
}
if (!/status text not null default 'waiting' check \(status in \('waiting','starting','active','completed','abandoned','cancelled'\)\)/.test(chain)) {
  console.error("Match lifecycle state machine is incomplete");
  process.exit(1);
}
if (!/turn_started_at timestamptz/.test(chain) || !/turn_deadline timestamptz/.test(chain)) {
  console.error("Server-authoritative timer columns are missing");
  process.exit(1);
}
if (!/unique \(match_id, action_id\)/.test(chain) || !/unique \(match_id, move_no\)/.test(chain)) {
  console.error("Move idempotency/order constraints are missing");
  process.exit(1);
}
console.log("Supabase contract checks OK");
