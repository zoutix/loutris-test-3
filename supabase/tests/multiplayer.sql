-- Run against a disposable Supabase project with pgTAP installed.
-- The privilege contract runs without fixtures. The authenticated scenarios
-- require two pre-created users and a trusted test harness to set auth.uid().

begin;

select plan(26);

select ok(not has_table_privilege('authenticated', 'public.matches', 'INSERT'), 'authenticated cannot insert matches');
select ok(not has_table_privilege('authenticated', 'public.matches', 'UPDATE'), 'authenticated cannot update matches');
select ok(not has_table_privilege('authenticated', 'public.matches', 'DELETE'), 'authenticated cannot delete matches');
select ok(not has_table_privilege('authenticated', 'public.match_moves', 'INSERT'), 'authenticated cannot insert moves');
select ok(not has_table_privilege('authenticated', 'public.match_moves', 'UPDATE'), 'authenticated cannot update moves');
select ok(not has_table_privilege('authenticated', 'public.match_moves', 'DELETE'), 'authenticated cannot delete moves');
select ok(not has_table_privilege('authenticated', 'public.match_results', 'INSERT'), 'authenticated cannot insert results');
select ok(not has_table_privilege('authenticated', 'public.match_results', 'UPDATE'), 'authenticated cannot update results');
select ok(not has_table_privilege('authenticated', 'public.match_results', 'DELETE'), 'authenticated cannot delete results');
select ok(not has_table_privilege('authenticated', 'public.profiles', 'UPDATE'), 'authenticated cannot update profiles');
select ok(not has_table_privilege('authenticated', 'public.player_presence', 'UPDATE'), 'authenticated cannot update presence');
select ok(not has_table_privilege('authenticated', 'public.matchmaking_queue', 'INSERT'), 'authenticated cannot insert queue rows');
select ok(has_function_privilege('authenticated', 'public.join_matchmaking(text,smallint,uuid)', 'EXECUTE'), 'queue RPC is exposed');
select ok(has_function_privilege('authenticated', 'public.submit_guess(uuid,uuid,integer,integer,text)', 'EXECUTE'), 'move RPC is exposed');
select ok(has_function_privilege('authenticated', 'public.heartbeat_match(uuid,text,bigint)', 'EXECUTE'), 'generation-aware heartbeat RPC is exposed');
select ok(has_function_privilege('authenticated', 'public.mark_match_disconnected(uuid,text,bigint)', 'EXECUTE'), 'generation-aware disconnect RPC is exposed');
select ok(not has_function_privilege('authenticated', 'public.finalize_match(uuid)', 'EXECUTE'), 'finalization is not exposed');
select ok(not has_function_privilege('authenticated', 'public.expire_due_matches()', 'EXECUTE'), 'expiry worker is not exposed');
select ok(has_function_privilege('authenticated', 'public.get_match_state(uuid)', 'EXECUTE'), 'state recovery RPC is exposed');
select ok(has_column_privilege('authenticated', 'public.matches', 'answer', 'SELECT') = false, 'authenticated cannot read the active answer column');
select ok(has_table_privilege('authenticated', 'public.match_results', 'SELECT'), 'participants can read result history through RLS');
select ok(has_table_privilege('authenticated', 'public.match_events', 'SELECT'), 'participants can read event notifications through RLS');
select ok(not has_table_privilege('authenticated', 'public.player_presence', 'SELECT'), 'raw presence rows are not directly readable');
select ok(has_table_privilege('authenticated', 'public.player_presence_public', 'SELECT'), 'redacted presence view is readable');
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'match_players_one_active'), 'one active match index exists');
select ok(exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'matchmaking_queue_one_active'), 'one active queue index exists');
select * from finish();

rollback;

-- Authenticated adversarial scenarios are executed by
-- tests/multiplayer-integration.test.js when LOUTRIS_RUN_INTEGRATION=1:
-- duplicate matchmaking; simultaneous matchmaking; same-user multi-device joins;
-- cancel-vs-join; 4/3 budgets for either starter; simultaneous guesses;
-- wrong turn; stale round/row; duplicate action replay; expired turn;
-- heartbeat silence; disconnect grace; reconnect; stale connection heartbeat;
-- stale connection disconnect; duplicate/concurrent finalization;
-- timeout-vs-guess; forfeit-vs-timeout; exactly two result rows;
-- one settlement/Elo/progression update; Casual Elo isolation;
-- RLS write denial; answer secrecy; opponent impersonation; private match access.
