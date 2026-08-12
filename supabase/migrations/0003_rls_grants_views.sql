begin;

alter table public.matchmaking_queue enable row level security;
alter table public.matches enable row level security;
alter table public.match_players enable row level security;
alter table public.match_moves enable row level security;
alter table public.match_events enable row level security;
alter table public.match_results enable row level security;
alter table public.player_presence enable row level security;
alter table public.friend_requests enable row level security;
alter table public.match_challenges enable row level security;
alter table public.friends enable row level security;

create or replace function public.is_match_participant(p_match_id uuid, p_user_id uuid default auth.uid())
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select auth.uid() is not null and p_user_id = auth.uid()
     and exists (select 1 from public.match_players where match_id = p_match_id and user_id = auth.uid());
$$;

revoke all on function public.is_match_participant(uuid,uuid) from public, anon, authenticated;
grant execute on function public.is_match_participant(uuid,uuid) to authenticated;

drop policy if exists friends_select_own on public.friends;
create policy friends_select_own on public.friends for select to authenticated using (auth.uid() = user_id);

revoke all on public.matchmaking_queue, public.matches, public.match_players, public.match_moves, public.match_events, public.match_results, public.player_presence, public.friend_requests, public.match_challenges, public.friends from anon, authenticated;

drop policy if exists matchmaking_queue_select_own on public.matchmaking_queue;
create policy matchmaking_queue_select_own on public.matchmaking_queue for select to authenticated using (auth.uid() = user_id);

drop policy if exists match_players_select_participant on public.match_players;
create policy match_players_select_participant on public.match_players for select to authenticated using (public.is_match_participant(match_id));

drop policy if exists match_moves_select_participant on public.match_moves;
create policy match_moves_select_participant on public.match_moves for select to authenticated using (public.is_match_participant(match_id));

drop policy if exists match_events_select_participant on public.match_events;
create policy match_events_select_participant on public.match_events for select to authenticated using (public.is_match_participant(match_id));

drop policy if exists match_results_select_participant on public.match_results;
create policy match_results_select_participant on public.match_results for select to authenticated using (auth.uid() = user_id or auth.uid() = opponent_id);

drop policy if exists player_presence_select_own on public.player_presence;
drop policy if exists player_presence_select_match on public.player_presence;
create policy player_presence_select_match on public.player_presence for select to authenticated using (auth.uid() = user_id or public.is_match_participant(match_id));

drop policy if exists friend_requests_select_party on public.friend_requests;
create policy friend_requests_select_party on public.friend_requests for select to authenticated using (auth.uid() = from_id or auth.uid() = to_id);

drop policy if exists match_challenges_select_party on public.match_challenges;
create policy match_challenges_select_party on public.match_challenges for select to authenticated using (auth.uid() = from_id or auth.uid() = to_id);

create or replace view public.player_presence_public with (security_invoker = false) as
select user_id, state, updated_at
from public.player_presence
where last_heartbeat_at > now() - interval '30 seconds';
grant select on public.player_presence_public to authenticated;

revoke select on public.match_players, public.player_presence from anon, authenticated;
grant select (match_id, user_id, player_no, elo_before, attempts, attempt_limit, remaining_clock, connection_state, last_heartbeat_at, reconnected_at, active, created_at) on public.match_players to authenticated;
grant select on public.match_moves, public.match_events, public.match_results, public.friend_requests, public.match_challenges, public.friends to authenticated;
revoke select on public.player_presence from anon, authenticated;
revoke insert, update, delete on public.matchmaking_queue, public.matches, public.match_players, public.match_moves, public.match_events, public.match_results, public.player_presence, public.friend_requests, public.match_challenges from anon, authenticated;

-- Realtime only publishes rows already protected by RLS. Duplicate publication
-- entries are ignored so the migration can be safely reapplied.
do $$
begin
  begin execute 'alter publication supabase_realtime add table public.match_events'; exception when duplicate_object then null; when undefined_object then null; end;
  begin execute 'alter publication supabase_realtime add table public.match_challenges'; exception when duplicate_object then null; when undefined_object then null; end;
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'player_presence') then
    execute 'alter publication supabase_realtime drop table public.player_presence';
  end if;
end;
$$;

commit;
