# Loutris Supabase deployment

## Canonical installation

Apply the migrations in this order:

1. `migrations/0001_core_profiles_words.sql`
2. `migrations/0002_multiplayer_tables.sql`
3. `migrations/0003_rls_grants_views.sql`
4. `migrations/0004_matchmaking_rpc.sql`
5. `migrations/0005_match_lifecycle_rpc.sql`
6. `migrations/0006_social_history_cleanup.sql`
7. Apply `seed.sql` generated from `js/data.js`.

For a clean project, `supabase/schema.sql` contains the same ordered chain. The files in `supabase/legacy/` are obsolete historical SQL for an older schema and must not be applied.

## Auth and Realtime dashboard steps

- Enable Email authentication and configure production/local site URLs and redirect URLs.
- Verify `match_events` and `match_challenges` are in the `supabase_realtime` publication under **Database → Replication**. Raw `player_presence` rows are intentionally not published; use `player_presence_public` for redacted online counts.
- Configure the deployed frontend with only `SUPABASE_URL` and `SUPABASE_PUBLISHABLE_KEY`.
- Never expose a service-role/private key in browser code or static-host environment variables.
- Enable the `pg_cron` extension under **Database → Extensions**. Verify the idempotent job `loutris-expire-matches` runs every minute. If the migration could not create it, run this once in the SQL Editor:

  ```sql
  select cron.schedule('loutris-expire-matches', '* * * * *', 'select public.expire_due_matches()');
  ```

  Do not create a duplicate job if `cron.job` already contains `loutris-expire-matches`. Gameplay RPCs also perform defensive expiry, but scheduled execution is required for matches with no further browser requests.

## Ranked/Casual launch gates

Run these checks against a disposable/local Supabase project before enabling public online play:

- Two simultaneous `join_matchmaking` calls do not create duplicate active matches.
- A player cannot have two active queue rows or active matches.
- Ranked and Casual only match authenticated human accounts with the same mode/length.
- Each match has seven shared rows: the server assigns four attempts to the starter and three to the other player.
- Ranked search widens from ±200 to ±300, ±400, and ±600 Elo based on server queue age.
- Two simultaneous `submit_guess` calls cannot both advance the same turn.
- Forged match ids, opponent submissions, stale round/row values, invalid words, duplicate words, and expired deadlines are rejected.
- Replaying an `action_id` is idempotent.
- The active answer is absent from `get_match_state`; it is returned only after finalization.
- Disconnect enters grace; reconnect claims the current connection generation and clears grace; a stale tab cannot disconnect a newer owner; only expired grace can abandon a match.
- Repeated finalization creates exactly two `match_results` rows and applies Elo/progression once under the settlement marker.
- Casual results do not change Elo.
- Direct browser writes to authoritative tables are rejected by grants/RLS.
- History rows cannot be edited or deleted by browser roles.
- Friend challenges require an accepted normalized friend link and recipient authorization.

## Database tests

The repository includes `supabase/tests/multiplayer.sql` with grant/RLS assertions and adversarial scenarios. Run it with the Supabase CLI/test setup available in your environment:

```powershell
supabase db reset
supabase test db
```

If the CLI or a disposable project is unavailable, report these database checks as unrun. Passing browser unit tests is not evidence that PostgreSQL RLS or concurrency behavior passed.

## Security model

The browser is untrusted. It can request matchmaking, send a proposed word with an action id, heartbeat, disconnect, forfeit, or accept a challenge. PostgreSQL owns the answer, turn, row, timers, legal move decision, winner, result, Elo, XP/progression, and history. Realtime publishes committed events; it does not accept client-authored game state.
