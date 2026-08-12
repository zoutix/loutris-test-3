-- LOUTRIS canonical Supabase bootstrap.
-- Generated from supabase/migrations in lexical order.
-- Apply this file once to a clean project, or apply the migration files in order.

-- ===== 0001_core_profiles_words.sql =====

begin;

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique,
  display_name text,
  avatar text not null default 'LX',
  country text,
  team text check (team in ('blue','red')),
  elo integer not null default 300 check (elo >= 0),
  peak_elo integer not null default 300 check (peak_elo >= 0),
  season_elo integer not null default 300 check (season_elo >= 0),
  season integer not null default 1 check (season >= 1),
  wins integer not null default 0 check (wins >= 0),
  losses integer not null default 0 check (losses >= 0),
  draws integer not null default 0 check (draws >= 0),
  streak integer not null default 0 check (streak >= 0),
  best_streak integer not null default 0 check (best_streak >= 0),
  placement_done boolean not null default false,
  xp integer not null default 0 check (xp >= 0),
  level integer not null default 1 check (level >= 1),
  team_contribution integer not null default 0 check (team_contribution >= 0),
  games_played integer not null default 0 check (games_played >= 0),
  settings jsonb not null default '{}'::jsonb check (jsonb_typeof(settings) = 'object'),
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  last_online timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles(id) values (new.id) on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_profiles_updated on public.profiles;
create trigger trg_profiles_updated
before update on public.profiles
for each row execute function public.set_updated_at();

create index if not exists profiles_elo_idx on public.profiles(elo desc);
create index if not exists profiles_wins_idx on public.profiles(wins desc);
create index if not exists profiles_season_elo_idx on public.profiles(season_elo desc);
create index if not exists profiles_team_idx on public.profiles(team);
create index if not exists profiles_last_online_idx on public.profiles(last_online desc);

create table if not exists public.game_words (
  length smallint not null check (length between 4 and 6),
  word text not null,
  is_answer boolean not null default false,
  primary key (length, word),
  check (word = lower(word)),
  check (word ~ '^[a-z]+$'),
  check (char_length(word) = length)
);
create index if not exists game_words_answers_idx on public.game_words(length) where is_answer;

create or replace view public.leaderboard_global with (security_invoker = false) as
select id, username as name, display_name, avatar, country, elo, peak_elo, wins, xp, season_elo
from public.profiles where username is not null;
create or replace view public.leaderboard_peak with (security_invoker = false) as
select id, username as name, display_name, avatar, country, elo, peak_elo, wins, xp, season_elo
from public.profiles where username is not null;
create or replace view public.leaderboard_wins with (security_invoker = false) as
select id, username as name, display_name, avatar, country, elo, peak_elo, wins, xp, season_elo
from public.profiles where username is not null;
create or replace view public.leaderboard_xp with (security_invoker = false) as
select id, username as name, display_name, avatar, country, elo, peak_elo, wins, xp, season_elo
from public.profiles where username is not null;
create or replace view public.leaderboard_season with (security_invoker = false) as
select id, username as name, display_name, avatar, country, elo, peak_elo, wins, xp, season_elo
from public.profiles where username is not null;
create or replace view public.leaderboard_country with (security_invoker = false) as
select country, count(*) as players, sum(elo) as total_elo, max(elo) as top_elo, round(avg(elo)) as avg_elo
from public.profiles where username is not null and country is not null group by country;
create or replace view public.usernames with (security_invoker = false) as
select id, username, display_name, avatar, country, elo, wins, peak_elo, team
from public.profiles where username is not null;
create or replace view public.team_stats with (security_invoker = false) as
select team, count(*) as players, sum(elo) as total_elo, sum(team_contribution) as contribution
from public.profiles where team is not null group by team;

create or replace function public.save_profile_settings(
  p_username text,
  p_display_name text,
  p_avatar text,
  p_country text,
  p_settings jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_username text := nullif(upper(trim(p_username)), '');
  v_country text := nullif(upper(trim(p_country)), '');
  v_profile public.profiles;
begin
  if v_user is null then raise exception using errcode = '28000', message = 'AUTH_REQUIRED'; end if;
  if v_username is not null and (char_length(v_username) > 14 or v_username !~ '^[A-Z0-9_]+$') then
    raise exception using errcode = '22023', message = 'INVALID_USERNAME';
  end if;
  if v_country is not null and v_country !~ '^[A-Z]{2}$' then
    raise exception using errcode = '22023', message = 'INVALID_COUNTRY';
  end if;
  if p_settings is not null and (jsonb_typeof(p_settings) <> 'object' or octet_length(p_settings::text) > 16384) then
    raise exception using errcode = '22023', message = 'INVALID_SETTINGS';
  end if;
  update public.profiles
     set username = v_username,
         display_name = nullif(trim(p_display_name), ''),
         avatar = coalesce(nullif(trim(p_avatar), ''), avatar),
         country = v_country,
         team = coalesce(team, case when mod(get_byte(decode(md5(coalesce(v_username, v_user::text)), 'hex'), 0), 2) = 0 then 'blue' else 'red' end),
         settings = coalesce(p_settings, settings),
         last_online = now()
   where id = v_user
   returning * into v_profile;
  if not found then raise exception using errcode = 'P0002', message = 'PROFILE_NOT_FOUND'; end if;
  return jsonb_build_object('id', v_profile.id, 'username', v_profile.username, 'display_name', v_profile.display_name, 'avatar', v_profile.avatar, 'country', v_profile.country, 'team', v_profile.team, 'settings', v_profile.settings);
exception when unique_violation then
  raise exception using errcode = '23505', message = 'USERNAME_TAKEN';
end;
$$;

alter table public.profiles enable row level security;
revoke all on public.profiles from anon, authenticated;
revoke all on public.game_words from anon, authenticated;
grant select on public.profiles to authenticated;
grant select on public.leaderboard_global, public.leaderboard_peak, public.leaderboard_wins, public.leaderboard_xp, public.leaderboard_season, public.leaderboard_country, public.usernames, public.team_stats to anon, authenticated;
drop policy if exists profiles_select_own on public.profiles;
drop policy if exists profiles_update_settings on public.profiles;
drop policy if exists profiles_update_own on public.profiles;
drop policy if exists profiles_insert_own on public.profiles;
drop policy if exists profiles_delete_own on public.profiles;
create policy profiles_select_own on public.profiles for select to authenticated using (auth.uid() = id);
revoke all on function public.save_profile_settings(text,text,text,text,jsonb) from public, anon, authenticated;
grant execute on function public.save_profile_settings(text,text,text,text,jsonb) to authenticated;

commit;

-- ===== 0002_multiplayer_tables.sql =====

begin;

do $$
begin
  if to_regclass('public.matches') is not null and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'matches' and column_name = 'current_player_id') then
    alter table public.matches rename to legacy_matches;
  end if;
  if to_regclass('public.friends') is not null and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'friends' and column_name = 'friend_id') then
    alter table public.friends rename to legacy_friends;
  end if;
  if to_regclass('public.match_sessions') is not null then alter table public.match_sessions rename to legacy_match_sessions; end if;
  if to_regclass('public.match_participants') is not null and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'match_participants' and column_name = 'elo_before') then
    alter table public.match_participants rename to legacy_match_participants;
  end if;
  if to_regclass('public.match_guesses') is not null and not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'match_guesses' and column_name = 'player_no') then
    alter table public.match_guesses rename to legacy_match_guesses;
  end if;
end;
$$;

create table if not exists public.matchmaking_queue (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  mode text not null check (mode in ('ranked','casual')),
  length smallint not null check (length between 4 and 6),
  elo_snapshot integer not null check (elo_snapshot >= 0),
  enqueued_at timestamptz not null default now(),
  search_range integer not null default 200 check (search_range in (200,300,400,600)),
  status text not null default 'searching' check (status in ('searching','matched','cancelled','expired')),
  match_id uuid,
  request_id uuid not null,
  matched_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  unique (user_id, request_id)
);

create table if not exists public.matches (
  id uuid primary key default gen_random_uuid(),
  mode text not null check (mode in ('ranked','casual')),
  ranked boolean not null,
  status text not null default 'waiting' check (status in ('waiting','starting','active','completed','abandoned','cancelled')),
  length smallint not null check (length between 4 and 6),
  max_attempts smallint not null default 7 check (max_attempts = 7),
  answer text not null check (answer = lower(answer) and char_length(answer) = length),
  starter_id uuid not null references auth.users(id) on delete restrict,
  current_player_id uuid references auth.users(id) on delete restrict,
  current_round integer not null default 0 check (current_round >= 0),
  current_row integer not null default 0 check (current_row >= 0),
  move_number integer not null default 0 check (move_number >= 0),
  turn_started_at timestamptz not null default now(),
  turn_deadline timestamptz not null default (now() + interval '90 seconds'),
  turn_seconds integer not null default 90 check (turn_seconds between 15 and 900),
  disconnect_grace_seconds integer not null default 30 check (disconnect_grace_seconds between 10 and 300),
  winner_id uuid references auth.users(id) on delete set null,
  result text check (result in ('win','draw','abandoned')),
  result_reason text check (result_reason in ('word','timeout','forfeit','disconnect','draw','admin')),
  settlement_key uuid unique,
  started_at timestamptz,
  ended_at timestamptz,
  last_action_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  check ((mode = 'ranked' and ranked) or (mode = 'casual' and not ranked))
);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'matchmaking_queue_match_id_fkey') then
    alter table public.matchmaking_queue add constraint matchmaking_queue_match_id_fkey foreign key (match_id) references public.matches(id) on delete set null;
  end if;
end;
$$;

create table if not exists public.match_players (
  match_id uuid not null references public.matches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  player_no smallint not null check (player_no in (1,2)),
  elo_before integer not null check (elo_before >= 0),
  attempts integer not null default 0 check (attempts >= 0),
  attempt_limit integer not null check (attempt_limit in (3,4)),
  remaining_clock integer not null default 90 check (remaining_clock >= 0),
  connection_state text not null default 'connected' check (connection_state in ('connected','disconnected','grace','offline')),
  connection_id text,
  connection_generation bigint not null default 0 check (connection_generation >= 0),
  last_heartbeat_at timestamptz not null default now(),
  disconnected_at timestamptz,
  reconnected_at timestamptz,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (match_id, user_id),
  unique (match_id, player_no)
);

create table if not exists public.match_moves (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches(id) on delete cascade,
  action_id uuid not null,
  user_id uuid not null references auth.users(id) on delete restrict,
  player_no smallint not null check (player_no in (1,2)),
  round_no integer not null check (round_no >= 0),
  row_no integer not null check (row_no >= 0),
  move_no integer not null check (move_no >= 0),
  word text not null check (word = lower(word) and word ~ '^[a-z]+$'),
  evaluation jsonb not null check (jsonb_typeof(evaluation) = 'array'),
  created_at timestamptz not null default now(),
  unique (match_id, action_id),
  unique (match_id, move_no),
  unique (match_id, word)
);

create table if not exists public.match_events (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.matches(id) on delete cascade,
  sequence_no bigint not null,
  event_type text not null check (event_type in ('match_found','match_ready','match_started','turn_changed','guess_submitted','guess_result','round_completed','match_completed','opponent_disconnected','opponent_reconnected','match_abandoned')),
  actor_id uuid references auth.users(id) on delete set null,
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  created_at timestamptz not null default now(),
  unique (match_id, sequence_no)
);

create table if not exists public.match_results (
  match_id uuid not null references public.matches(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete restrict,
  opponent_id uuid not null references auth.users(id) on delete restrict,
  mode text not null check (mode in ('ranked','casual')),
  result text not null check (result in ('win','loss','draw','abandoned')),
  reason text not null check (reason in ('word','timeout','forfeit','disconnect','draw','admin')),
  guesses integer not null default 0 check (guesses >= 0),
  rounds integer not null default 0 check (rounds >= 0),
  duration_seconds integer not null default 0 check (duration_seconds >= 0),
  elo_before integer not null check (elo_before >= 0),
  elo_after integer not null check (elo_after >= 0),
  elo_delta integer not null default 0,
  abandoned boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (match_id, user_id)
);

create table if not exists public.player_presence (
  user_id uuid primary key references auth.users(id) on delete cascade,
  state text not null check (state in ('online','offline','searching','in_match')),
  match_id uuid references public.matches(id) on delete set null,
  connection_id text,
  connection_generation bigint not null default 0 check (connection_generation >= 0),
  last_heartbeat_at timestamptz not null default now(),
  disconnected_at timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists public.friend_requests (
  id uuid primary key default gen_random_uuid(),
  from_id uuid not null references auth.users(id) on delete cascade,
  to_id uuid not null references auth.users(id) on delete cascade,
  from_name text not null default 'PLAYER',
  to_name text not null default 'PLAYER',
  from_elo integer not null default 300,
  from_avatar text,
  to_elo integer not null default 300,
  to_avatar text,
  status text not null default 'pending' check (status in ('pending','accepted','declined')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (from_id, to_id),
  check (from_id <> to_id)
);

create table if not exists public.friends (
  user_id uuid not null references auth.users(id) on delete cascade,
  friend_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, friend_id),
  check (user_id <> friend_id)
);

do $$
begin
  if to_regclass('public.legacy_friends') is not null then
    insert into public.friends(user_id, friend_id)
    select lf.user_id, p.id
      from public.legacy_friends lf
      join public.profiles p on upper(p.username) = upper(lf.friend_name)
     where lf.status = 'accepted'
    on conflict do nothing;
  end if;
end;
$$;

create table if not exists public.match_challenges (
  id uuid primary key default gen_random_uuid(),
  from_id uuid not null references auth.users(id) on delete cascade,
  to_id uuid not null references auth.users(id) on delete cascade,
  mode text not null check (mode in ('ranked','casual')),
  length smallint not null check (length between 4 and 6),
  status text not null default 'pending' check (status in ('pending','accepted','declined','cancelled','expired','matched')),
  match_id uuid references public.matches(id) on delete set null,
  request_id uuid not null,
  expires_at timestamptz not null default (now() + interval '10 minutes'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (from_id, to_id, mode, request_id),
  check (from_id <> to_id)
);

create index if not exists matchmaking_queue_search_idx on public.matchmaking_queue(mode, length, status, enqueued_at, elo_snapshot);
create unique index if not exists matchmaking_queue_one_active on public.matchmaking_queue(user_id) where status = 'searching';
create index if not exists matches_active_idx on public.matches(status, mode, created_at);
create index if not exists matches_turn_deadline_idx on public.matches(status, turn_deadline);
create index if not exists match_players_user_active_idx on public.match_players(user_id, active, match_id);
create unique index if not exists match_players_one_active on public.match_players(user_id) where active;
create index if not exists match_moves_match_order_idx on public.match_moves(match_id, move_no);
create index if not exists match_events_match_sequence_idx on public.match_events(match_id, sequence_no);
create index if not exists match_results_user_date_idx on public.match_results(user_id, created_at desc);
create index if not exists player_presence_state_idx on public.player_presence(state, last_heartbeat_at);
create index if not exists match_players_heartbeat_idx on public.match_players(match_id, connection_state, last_heartbeat_at);
create index if not exists challenges_recipient_idx on public.match_challenges(to_id, status, expires_at);
create index if not exists friends_user_idx on public.friends(user_id, friend_id);

commit;

-- ===== 0003_rls_grants_views.sql =====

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
  begin execute 'alter publication supabase_realtime drop table public.player_presence'; exception when undefined_object then null; end;
end;
$$;

commit;

-- ===== 0004_matchmaking_rpc.sql =====

begin;

drop function if exists public.set_presence(text,uuid,text);
drop function if exists public.get_queue_status();

create or replace function public.duel_attempt_limit(p_is_starter boolean)
returns smallint
language sql
immutable
as $$
  select case when p_is_starter then 4 else 3 end::smallint;
$$;

create or replace function public.set_presence(
  p_state text,
  p_match_id uuid default null,
  p_connection_id text default null,
  p_connection_generation bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_presence public.player_presence;
  v_player public.match_players;
  v_generation bigint;
  v_reconnected boolean := false;
  v_has_presence boolean := false;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_state not in ('online','offline','searching','in_match') then return jsonb_build_object('ok', false, 'error', 'INVALID_PRESENCE'); end if;
  if p_state = 'in_match' and p_match_id is null then return jsonb_build_object('ok', false, 'error', 'MATCH_REQUIRED'); end if;
  if p_match_id is null and p_state <> 'in_match' and exists (
    select 1
      from public.match_players mp
      join public.matches m on m.id = mp.match_id
     where mp.user_id = v_user and mp.active and m.status = 'active'
  ) then
    return jsonb_build_object('ok', false, 'error', 'PLAYER_BUSY');
  end if;

  if p_match_id is not null then
    select * into v_player
      from public.match_players
     where match_id = p_match_id and user_id = v_user and active
     for update;
    if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  end if;

  select * into v_presence from public.player_presence where user_id = v_user for update;
  v_has_presence := found;

  if p_connection_id is not null then
    if p_match_id is not null then
      if p_connection_generation is null then
        update public.match_players
           set connection_id = p_connection_id,
               connection_generation = case when p_connection_id is not distinct from connection_id then connection_generation else connection_generation + 1 end,
               connection_state = case when p_state = 'offline' then 'offline' else 'connected' end,
               last_heartbeat_at = now(),
               reconnected_at = case when connection_state <> 'connected' then now() else reconnected_at end
         where match_id = p_match_id and user_id = v_user
         returning connection_generation into v_generation;
        v_reconnected := v_player.connection_state <> 'connected';
      elsif p_connection_generation <> v_player.connection_generation or p_connection_id is distinct from v_player.connection_id then
        return jsonb_build_object('ok', false, 'error', 'STALE_CONNECTION', 'connection_generation', v_player.connection_generation);
      else
        v_generation := v_player.connection_generation;
        update public.match_players
           set connection_state = case when p_state = 'offline' then 'offline' else 'connected' end,
               last_heartbeat_at = now(),
               reconnected_at = case when connection_state <> 'connected' then now() else reconnected_at end
         where match_id = p_match_id and user_id = v_user;
      end if;
    elsif not v_has_presence then
      v_generation := 1;
    elsif p_connection_generation is null then
      v_generation := case when p_connection_id is not distinct from v_presence.connection_id then v_presence.connection_generation else v_presence.connection_generation + 1 end;
      v_reconnected := v_presence.state = 'offline';
    elsif p_connection_generation <> v_presence.connection_generation or p_connection_id is distinct from v_presence.connection_id then
      return jsonb_build_object('ok', false, 'error', 'STALE_CONNECTION', 'connection_generation', v_presence.connection_generation);
    else
      v_generation := v_presence.connection_generation;
    end if;
  elsif v_has_presence then
    v_generation := v_presence.connection_generation;
  else
    v_generation := 1;
  end if;

  if not v_has_presence then
    insert into public.player_presence(user_id, state, match_id, connection_id, connection_generation, last_heartbeat_at, disconnected_at, updated_at)
    values (v_user, p_state, p_match_id, p_connection_id, v_generation, now(), case when p_state = 'offline' then now() else null end, now());
  else
    update public.player_presence
       set state = p_state,
           match_id = p_match_id,
           connection_id = coalesce(p_connection_id, connection_id),
           connection_generation = v_generation,
           last_heartbeat_at = now(),
           disconnected_at = case when p_state = 'offline' then now() else null end,
           updated_at = now()
     where user_id = v_user;
  end if;

  return jsonb_build_object('ok', true, 'state', p_state, 'connection_generation', coalesce(v_generation, 0), 'reconnected', v_reconnected);
end;
$$;

create or replace function public.emit_match_event(
  p_match_id uuid,
  p_event_type text,
  p_actor_id uuid,
  p_payload jsonb default '{}'::jsonb
)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sequence bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_match_id::text, 1));
  select coalesce(max(sequence_no), 0) + 1
    into v_sequence
    from public.match_events
   where match_id = p_match_id;
  insert into public.match_events(match_id, sequence_no, event_type, actor_id, payload)
  values (p_match_id, v_sequence, p_event_type, p_actor_id, coalesce(p_payload, '{}'::jsonb));
  return v_sequence;
end;
$$;

create or replace function public.match_summary(p_match_id uuid, p_user_id uuid default auth.uid())
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_match public.matches;
  v_players jsonb;
  v_moves jsonb;
  v_results jsonb;
begin
  if p_user_id is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_match from public.matches where id = p_match_id;
  if not found or not exists (select 1 from public.match_players where match_id = p_match_id and user_id = p_user_id) then
    return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND');
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', mp.user_id,
    'player_no', mp.player_no,
    'name', coalesce(p.username, p.display_name, 'PLAYER'),
    'avatar', coalesce(p.avatar, 'LX'),
    'elo', p.elo,
    'elo_before', mp.elo_before,
    'attempts', mp.attempts,
    'attempt_limit', mp.attempt_limit,
    'remaining_clock', mp.remaining_clock,
    'connection_state', mp.connection_state,
    'last_heartbeat_at', mp.last_heartbeat_at
  ) order by mp.player_no), '[]'::jsonb)
    into v_players
    from public.match_players mp
    join public.profiles p on p.id = mp.user_id
   where mp.match_id = p_match_id;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', mm.id,
    'user_id', mm.user_id,
    'player_no', mm.player_no,
    'round_no', mm.round_no,
    'row_no', mm.row_no,
    'move_no', mm.move_no,
    'word', mm.word,
    'evaluation', mm.evaluation,
    'created_at', mm.created_at
  ) order by mm.move_no), '[]'::jsonb)
    into v_moves
    from public.match_moves mm
   where mm.match_id = p_match_id;

  select coalesce(jsonb_agg(to_jsonb(mr) - 'match_id' order by mr.user_id), '[]'::jsonb)
    into v_results
    from public.match_results mr
   where mr.match_id = p_match_id;

  return jsonb_build_object(
    'ok', true,
    'match', jsonb_build_object(
      'id', v_match.id,
      'mode', v_match.mode,
      'ranked', v_match.ranked,
      'status', v_match.status,
      'length', v_match.length,
      'max_attempts', v_match.max_attempts,
      'starter_id', v_match.starter_id,
      'current_player_id', v_match.current_player_id,
      'current_round', v_match.current_round,
      'current_row', v_match.current_row,
      'move_number', v_match.move_number,
      'turn_started_at', v_match.turn_started_at,
      'turn_deadline', v_match.turn_deadline,
      'turn_seconds', v_match.turn_seconds,
      'disconnect_grace_seconds', v_match.disconnect_grace_seconds,
      'winner_id', v_match.winner_id,
      'result', v_match.result,
      'result_reason', v_match.result_reason,
      'started_at', v_match.started_at,
      'ended_at', v_match.ended_at,
      'created_at', v_match.created_at,
      'players', v_players,
      'moves', v_moves,
      'results', v_results,
      'answer', case when v_match.status in ('completed','abandoned') then v_match.answer else null end
    )
  );
end;
$$;

create or replace function public.join_matchmaking(
  p_mode text,
  p_length smallint default 5,
  p_request_id uuid default gen_random_uuid()
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_profile public.profiles;
  v_existing public.matchmaking_queue;
  v_candidate public.matchmaking_queue;
  v_match public.matches;
  v_answer text;
  v_starter uuid;
  v_range integer;
  v_elapsed integer;
  v_candidate_count integer;
  v_queue_count integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_mode not in ('ranked','casual') then return jsonb_build_object('ok', false, 'error', 'INVALID_MODE'); end if;
  if p_length not between 4 and 6 then return jsonb_build_object('ok', false, 'error', 'INVALID_LENGTH'); end if;
  if p_request_id is null then return jsonb_build_object('ok', false, 'error', 'INVALID_REQUEST'); end if;

  perform pg_advisory_xact_lock(hashtextextended(p_mode || ':' || p_length::text, 3));
  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  select * into v_profile from public.profiles where id = v_user for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'PROFILE_NOT_FOUND'); end if;

  select q.* into v_existing
    from public.matchmaking_queue q
   where q.user_id = v_user and q.status in ('searching','matched')
   order by q.created_at desc
   limit 1
   for update;
  if found then
    if v_existing.status = 'matched' and v_existing.match_id is not null then
      return public.match_summary(v_existing.match_id, v_user);
    end if;
    v_elapsed := greatest(0, floor(extract(epoch from (now() - v_existing.enqueued_at)))::integer);
    v_range := case when v_elapsed >= 90 then 600 when v_elapsed >= 45 then 400 when v_elapsed >= 20 then 300 else 200 end;
    update public.matchmaking_queue set search_range = v_range where id = v_existing.id and status = 'searching';
    return jsonb_build_object('ok', true, 'queued', true, 'queue_id', v_existing.id, 'mode', v_existing.mode, 'length', v_existing.length, 'search_range', v_range, 'enqueued_at', v_existing.enqueued_at, 'request_id', v_existing.request_id);
  end if;

  if exists (select 1 from public.match_players mp join public.matches m on m.id = mp.match_id where mp.user_id = v_user and mp.active and m.status in ('waiting','starting','active')) then
    return jsonb_build_object('ok', false, 'error', 'ACTIVE_MATCH_EXISTS');
  end if;

  insert into public.matchmaking_queue(user_id, mode, length, elo_snapshot, request_id)
  values (v_user, p_mode, p_length, v_profile.elo, p_request_id)
  returning * into v_existing;

  v_elapsed := 0;
  v_range := 200;
  select q.* into v_candidate
    from public.matchmaking_queue q
   where q.status = 'searching'
     and q.mode = p_mode
     and q.length = p_length
     and q.user_id <> v_user
     and q.elo_snapshot between v_profile.elo - greatest(v_range, case when extract(epoch from (now() - q.enqueued_at)) >= 90 then 600 when extract(epoch from (now() - q.enqueued_at)) >= 45 then 400 when extract(epoch from (now() - q.enqueued_at)) >= 20 then 300 else 200 end)
                         and v_profile.elo + greatest(v_range, case when extract(epoch from (now() - q.enqueued_at)) >= 90 then 600 when extract(epoch from (now() - q.enqueued_at)) >= 45 then 400 when extract(epoch from (now() - q.enqueued_at)) >= 20 then 300 else 200 end)
     and not exists (select 1 from public.match_players mp where mp.user_id = q.user_id and mp.active)
   order by q.enqueued_at, q.id
   limit 1
   for update skip locked;

  if not found then
    perform public.set_presence('searching', null, null, null);
    return jsonb_build_object('ok', true, 'queued', true, 'queue_id', v_existing.id, 'mode', p_mode, 'length', p_length, 'search_range', v_range, 'enqueued_at', v_existing.enqueued_at, 'request_id', v_existing.request_id);
  end if;

  select count(*) into v_candidate_count
    from public.matchmaking_queue
   where id = v_candidate.id and status = 'searching';
  if v_candidate_count <> 1 then
    return jsonb_build_object('ok', true, 'queued', true, 'queue_id', v_existing.id, 'mode', p_mode, 'length', p_length, 'search_range', v_range, 'enqueued_at', v_existing.enqueued_at, 'request_id', v_existing.request_id);
  end if;

  select word into v_answer
    from public.game_words
   where length = p_length and is_answer
   order by gen_random_uuid()
   limit 1;
  if v_answer is null then raise exception using errcode = 'P0001', message = 'WORD_POOL_UNAVAILABLE'; end if;

  v_starter := case when random() < 0.5 then v_user else v_candidate.user_id end;
  insert into public.matches(mode, ranked, status, length, max_attempts, answer, starter_id, current_player_id, current_round, current_row, move_number, turn_started_at, turn_deadline, started_at)
  values (p_mode, p_mode = 'ranked', 'active', p_length, 7, v_answer, v_starter, v_starter, 0, 0, 0, now(), now() + interval '90 seconds', now())
  returning * into v_match;

  insert into public.match_players(match_id, user_id, player_no, elo_before, attempt_limit, remaining_clock)
  values
    (v_match.id, v_user, 1, v_profile.elo, public.duel_attempt_limit(v_starter = v_user), 90),
    (v_match.id, v_candidate.user_id, 2, v_candidate.elo_snapshot, public.duel_attempt_limit(v_starter = v_candidate.user_id), 90);

  update public.matchmaking_queue
     set status = 'matched', match_id = v_match.id, matched_at = now(), search_range = v_range
   where id in (v_existing.id, v_candidate.id) and status = 'searching';
  get diagnostics v_queue_count = row_count;
  if v_queue_count <> 2 then raise exception using errcode = '40001', message = 'MATCHMAKING_CONFLICT'; end if;

  insert into public.player_presence(user_id, state, match_id, last_heartbeat_at)
  values (v_user, 'in_match', v_match.id, now()), (v_candidate.user_id, 'in_match', v_match.id, now())
  on conflict (user_id) do update
    set state = 'in_match', match_id = excluded.match_id, last_heartbeat_at = excluded.last_heartbeat_at, disconnected_at = null, updated_at = now();

  perform public.emit_match_event(v_match.id, 'match_found', null, jsonb_build_object('match_id', v_match.id, 'mode', p_mode, 'length', p_length));
  perform public.emit_match_event(v_match.id, 'match_ready', null, jsonb_build_object('match_id', v_match.id, 'starter_id', v_starter));
  perform public.emit_match_event(v_match.id, 'match_started', null, jsonb_build_object('match_id', v_match.id, 'current_player_id', v_starter, 'turn_deadline', v_match.turn_deadline));
  return public.match_summary(v_match.id, v_user);
exception
  when unique_violation then
    select * into v_existing from public.matchmaking_queue where user_id = v_user and status in ('searching','matched') order by created_at desc limit 1;
    if found and v_existing.status = 'matched' and v_existing.match_id is not null then return public.match_summary(v_existing.match_id, v_user); end if;
    if found then return jsonb_build_object('ok', true, 'queued', true, 'queue_id', v_existing.id, 'mode', v_existing.mode, 'length', v_existing.length, 'search_range', v_existing.search_range, 'enqueued_at', v_existing.enqueued_at, 'request_id', v_existing.request_id); end if;
    return jsonb_build_object('ok', false, 'error', 'MATCHMAKING_CONFLICT');
end;
$$;

create or replace function public.cancel_matchmaking(p_request_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_count integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  update public.matchmaking_queue
     set status = 'cancelled', cancelled_at = now()
   where user_id = v_user and status = 'searching' and (p_request_id is null or request_id = p_request_id);
  get diagnostics v_count = row_count;
  perform public.set_presence('online', null, null, null);
  return jsonb_build_object('ok', true, 'cancelled', v_count > 0);
end;
$$;

create or replace function public.get_queue_status(p_request_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_queue public.matchmaking_queue;
  v_elapsed integer;
  v_range integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_queue
    from public.matchmaking_queue
   where user_id = v_user and status in ('searching','matched') and (p_request_id is null or request_id = p_request_id)
   order by created_at desc
   limit 1;
  if not found then return jsonb_build_object('ok', true, 'queued', false); end if;
  if v_queue.status = 'matched' and v_queue.match_id is not null then return public.match_summary(v_queue.match_id, v_user); end if;
  v_elapsed := greatest(0, floor(extract(epoch from (now() - v_queue.enqueued_at)))::integer);
  v_range := case when v_elapsed >= 90 then 600 when v_elapsed >= 45 then 400 when v_elapsed >= 20 then 300 else 200 end;
  update public.matchmaking_queue set search_range = v_range where id = v_queue.id and status = 'searching';
  return jsonb_build_object('ok', true, 'queued', true, 'queue_id', v_queue.id, 'mode', v_queue.mode, 'length', v_queue.length, 'search_range', v_range, 'enqueued_at', v_queue.enqueued_at, 'request_id', v_queue.request_id);
end;
$$;

revoke all on function public.duel_attempt_limit(boolean) from public, anon, authenticated;
revoke all on function public.set_presence(text,uuid,text,bigint) from public, anon, authenticated;
revoke all on function public.emit_match_event(uuid,text,uuid,jsonb) from public, anon, authenticated;
revoke all on function public.match_summary(uuid,uuid) from public, anon, authenticated;
revoke all on function public.join_matchmaking(text,smallint,uuid) from public, anon, authenticated;
revoke all on function public.cancel_matchmaking(uuid) from public, anon, authenticated;
revoke all on function public.get_queue_status(uuid) from public, anon, authenticated;
grant execute on function public.set_presence(text,uuid,text,bigint) to authenticated;
grant execute on function public.join_matchmaking(text,smallint,uuid) to authenticated;
grant execute on function public.cancel_matchmaking(uuid) to authenticated;
grant execute on function public.get_queue_status(uuid) to authenticated;

commit;

-- ===== 0005_match_lifecycle_rpc.sql =====

begin;

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'match_players' and column_name = 'connection_generation') then
    alter table public.match_players add column connection_generation bigint not null default 0 check (connection_generation >= 0);
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'player_presence' and column_name = 'connection_generation') then
    alter table public.player_presence add column connection_generation bigint not null default 0 check (connection_generation >= 0);
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'match_players_heartbeat_idx') then
    create index match_players_heartbeat_idx on public.match_players(match_id, connection_state, last_heartbeat_at);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'matches_max_attempts_seven') then
    alter table public.matches add constraint matches_max_attempts_seven check (max_attempts = 7);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'match_players_attempt_limit_4_or_3') then
    alter table public.match_players add constraint match_players_attempt_limit_4_or_3 check (attempt_limit in (3,4));
  end if;
end;
$$;

create or replace function public.evaluate_word(p_guess text, p_answer text)
returns jsonb
language plpgsql
immutable
as $$
declare
  v_result jsonb := '[]'::jsonb;
  v_remaining jsonb := '{}'::jsonb;
  v_i integer;
  v_ch text;
  v_count integer;
begin
  if p_guess is null or p_answer is null or char_length(p_guess) <> char_length(p_answer) then return v_result; end if;
  for v_i in 1..char_length(p_answer) loop
    v_ch := substr(p_answer, v_i, 1);
    v_remaining := jsonb_set(v_remaining, array[v_ch], to_jsonb(coalesce((v_remaining ->> v_ch)::integer, 0) + 1), true);
  end loop;
  for v_i in 1..char_length(p_answer) loop
    v_ch := substr(p_guess, v_i, 1);
    if v_ch = substr(p_answer, v_i, 1) then
      v_result := v_result || jsonb_build_object('letter', v_ch, 'state', 'correct');
      v_remaining := jsonb_set(v_remaining, array[v_ch], to_jsonb(coalesce((v_remaining ->> v_ch)::integer, 0) - 1), true);
    else
      v_result := v_result || jsonb_build_object('letter', v_ch, 'state', 'pending');
    end if;
  end loop;
  for v_i in 0..jsonb_array_length(v_result) - 1 loop
    if v_result -> v_i ->> 'state' = 'pending' then
      v_ch := v_result -> v_i ->> 'letter';
      v_count := coalesce((v_remaining ->> v_ch)::integer, 0);
      if v_count > 0 then
        v_result := jsonb_set(v_result, array[v_i::text, 'state'], '"present"');
        v_remaining := jsonb_set(v_remaining, array[v_ch], to_jsonb(v_count - 1), true);
      else
        v_result := jsonb_set(v_result, array[v_i::text, 'state'], '"absent"');
      end if;
    end if;
  end loop;
  return v_result;
end;
$$;

create or replace function public.advance_profile_progress(p_user_id uuid, p_xp integer, p_won boolean, p_draw boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_xp integer;
  v_level integer;
  v_need integer;
begin
  update public.profiles
     set xp = xp + greatest(0, p_xp),
         wins = wins + case when p_won then 1 else 0 end,
         losses = losses + case when not p_won and not p_draw then 1 else 0 end,
         draws = draws + case when p_draw then 1 else 0 end,
         streak = case when p_won then streak + 1 else 0 end,
         best_streak = greatest(best_streak, case when p_won then streak + 1 else 0 end),
         games_played = games_played + 1
   where id = p_user_id;
  select xp, level into v_xp, v_level from public.profiles where id = p_user_id;
  v_need := 500 + v_level * 150;
  while v_xp >= v_need loop
    v_xp := v_xp - v_need;
    v_level := v_level + 1;
    v_need := 500 + v_level * 150;
  end loop;
  update public.profiles set xp = v_xp, level = v_level where id = p_user_id;
end;
$$;

create or replace function public.finalize_match(p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_match public.matches;
  v_a public.match_players;
  v_b public.match_players;
  v_winner uuid;
  v_loser uuid;
  v_result_a text;
  v_result_b text;
  v_delta integer := 0;
  v_expected numeric;
  v_duration integer;
  v_reason text;
  v_abandoned boolean;
  v_a_after integer;
  v_b_after integer;
  v_a_xp integer;
  v_b_xp integer;
  v_event_type text;
begin
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  if v_match.status not in ('completed','abandoned') then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_COMPLETE'); end if;
  if v_match.settlement_key is not null then return public.match_summary(p_match_id, auth.uid()); end if;

  select * into v_a from public.match_players where match_id = p_match_id and player_no = 1 for update;
  select * into v_b from public.match_players where match_id = p_match_id and player_no = 2 for update;
  if v_a.user_id is null or v_b.user_id is null then return jsonb_build_object('ok', false, 'error', 'PARTICIPANTS_MISSING'); end if;

  perform 1 from public.profiles where id in (least(v_a.user_id, v_b.user_id), greatest(v_a.user_id, v_b.user_id)) order by id for update;
  update public.matches set settlement_key = gen_random_uuid() where id = p_match_id and settlement_key is null;
  if not found then return public.match_summary(p_match_id, auth.uid()); end if;

  if v_match.winner_id is not null and v_match.winner_id in (v_a.user_id, v_b.user_id) then
    v_winner := v_match.winner_id;
    v_loser := case when v_winner = v_a.user_id then v_b.user_id else v_a.user_id end;
    v_result_a := case when v_winner = v_a.user_id then 'win' else 'loss' end;
    v_result_b := case when v_winner = v_b.user_id then 'win' else 'loss' end;
  else
    v_result_a := 'draw';
    v_result_b := 'draw';
  end if;

  v_reason := coalesce(v_match.result_reason, 'admin');
  v_abandoned := v_match.status = 'abandoned' or v_reason in ('disconnect','forfeit');
  v_duration := greatest(0, floor(extract(epoch from (coalesce(v_match.ended_at, now()) - coalesce(v_match.started_at, v_match.created_at))))::integer);
  v_a_xp := case when v_result_a = 'win' then case when v_match.ranked then 120 else 80 end when v_result_a = 'draw' then 45 else 30 end;
  v_b_xp := case when v_result_b = 'win' then case when v_match.ranked then 120 else 80 end when v_result_b = 'draw' then 45 else 30 end;

  if v_match.ranked and v_winner is not null then
    if v_winner = v_a.user_id then
      v_expected := 1 / (1 + power(10, (v_b.elo_before - v_a.elo_before)::numeric / 400));
    else
      v_expected := 1 / (1 + power(10, (v_a.elo_before - v_b.elo_before)::numeric / 400));
    end if;
    v_delta := greatest(1, round(32 * (1 - v_expected))::integer);
    update public.profiles set elo = elo + v_delta, peak_elo = greatest(peak_elo, elo + v_delta), season_elo = season_elo + v_delta where id = v_winner;
    update public.profiles set elo = greatest(0, elo - v_delta), season_elo = greatest(0, season_elo - v_delta) where id = v_loser;
  end if;

  select elo into v_a_after from public.profiles where id = v_a.user_id;
  select elo into v_b_after from public.profiles where id = v_b.user_id;
  perform public.advance_profile_progress(v_a.user_id, v_a_xp, v_result_a = 'win', v_result_a = 'draw');
  perform public.advance_profile_progress(v_b.user_id, v_b_xp, v_result_b = 'win', v_result_b = 'draw');

  insert into public.match_results(match_id, user_id, opponent_id, mode, result, reason, guesses, rounds, duration_seconds, elo_before, elo_after, elo_delta, abandoned)
  values
    (p_match_id, v_a.user_id, v_b.user_id, v_match.mode, v_result_a, v_reason, v_a.attempts, v_match.current_round, v_duration, v_a.elo_before, v_a_after, v_a_after - v_a.elo_before, v_abandoned),
    (p_match_id, v_b.user_id, v_a.user_id, v_match.mode, v_result_b, v_reason, v_b.attempts, v_match.current_round, v_duration, v_b.elo_before, v_b_after, v_b_after - v_b.elo_before, v_abandoned);

  update public.match_players set active = false where match_id = p_match_id;
  update public.player_presence set state = 'online', match_id = null, disconnected_at = null, updated_at = now() where match_id = p_match_id;
  v_event_type := case when v_match.status = 'abandoned' then 'match_abandoned' else 'match_completed' end;
  perform public.emit_match_event(p_match_id, v_event_type, null, jsonb_build_object('winner_id', v_winner, 'result', case when v_winner is null then 'draw' else 'win' end, 'reason', v_reason));
  return public.match_summary(p_match_id, auth.uid());
exception when unique_violation then
  return public.match_summary(p_match_id, auth.uid());
end;
$$;

create or replace function public.expire_due_matches()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_match public.matches;
  v_player public.match_players;
  v_other uuid;
  v_count integer := 0;
  v_changed integer;
  v_now timestamptz := now();
begin
  for v_match in
    select m.*
      from public.matches m
     where m.status = 'active'
       and exists (
         select 1 from public.match_players mp
          where mp.match_id = m.id and mp.active and mp.connection_state = 'connected'
            and mp.last_heartbeat_at < v_now - interval '45 seconds'
       )
     for update skip locked
  loop
    update public.match_players
       set connection_state = 'grace', disconnected_at = coalesce(disconnected_at, v_now)
     where match_id = v_match.id and active and connection_state = 'connected' and last_heartbeat_at < v_now - interval '45 seconds';
    get diagnostics v_changed = row_count;
    if v_changed > 0 then
      perform public.emit_match_event(v_match.id, 'opponent_disconnected', null, jsonb_build_object('grace_seconds', v_match.disconnect_grace_seconds));
    end if;
  end loop;

  for v_match in
    select m.*
      from public.matches m
     where m.status = 'active'
       and exists (select 1 from public.match_players mp where mp.match_id = m.id and mp.active and mp.connection_state = 'grace' and mp.disconnected_at + make_interval(secs => m.disconnect_grace_seconds) <= v_now)
     for update skip locked
  loop
    select user_id into v_other from public.match_players where match_id = v_match.id and active and connection_state <> 'grace' limit 1;
    update public.matches
       set status = 'abandoned', result = 'abandoned', result_reason = 'disconnect', winner_id = v_other, ended_at = v_now, last_action_at = v_now
     where id = v_match.id and status = 'active';
    if found then
      perform public.finalize_match(v_match.id);
      v_count := v_count + 1;
    end if;
  end loop;

  for v_match in
    select m.*
      from public.matches m
     where m.status = 'active'
       and m.turn_deadline <= v_now
       and not exists (select 1 from public.match_players mp where mp.match_id = m.id and mp.active and mp.connection_state = 'grace' and mp.disconnected_at + make_interval(secs => m.disconnect_grace_seconds) > v_now)
     for update skip locked
  loop
    select user_id into v_other from public.match_players where match_id = v_match.id and user_id <> v_match.current_player_id and active limit 1;
    update public.matches
       set status = 'completed', result = 'win', result_reason = 'timeout', winner_id = v_other, ended_at = v_now, last_action_at = v_now
     where id = v_match.id and status = 'active';
    if found then
      perform public.finalize_match(v_match.id);
      v_count := v_count + 1;
    end if;
  end loop;

  update public.matchmaking_queue set status = 'expired' where status = 'searching' and enqueued_at < v_now - interval '15 minutes';
  update public.player_presence set state = 'offline', updated_at = v_now where last_heartbeat_at < v_now - interval '90 seconds' and state <> 'offline';
  return v_count;
end;
$$;

drop function if exists public.heartbeat_match(uuid,text);
drop function if exists public.mark_match_disconnected(uuid,text);

create or replace function public.heartbeat_match(p_match_id uuid, p_connection_id text, p_connection_generation bigint default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_match public.matches;
  v_player public.match_players;
  v_presence public.player_presence;
  v_generation bigint;
  v_was_disconnected boolean;
  v_other uuid;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_connection_id is null or length(p_connection_id) > 128 then return jsonb_build_object('ok', false, 'error', 'INVALID_CONNECTION'); end if;

  select m.* into v_match
    from public.matches m
   where m.id = p_match_id and m.status = 'active'
     and exists (select 1 from public.match_players p where p.match_id = m.id and p.user_id = v_user and p.active)
   for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;

  select * into v_player from public.match_players where match_id = p_match_id and user_id = v_user and active for update;
  if v_player.connection_state = 'grace' and v_player.disconnected_at is not null and v_player.disconnected_at + make_interval(secs => v_match.disconnect_grace_seconds) <= now() then
    select user_id into v_other from public.match_players where match_id = p_match_id and user_id <> v_user and active limit 1;
    update public.matches set status = 'abandoned', result = 'abandoned', result_reason = 'disconnect', winner_id = v_other, ended_at = now(), last_action_at = now() where id = p_match_id and status = 'active';
    perform public.finalize_match(p_match_id);
    return jsonb_build_object('ok', false, 'error', 'MATCH_ENDED', 'state', public.match_summary(p_match_id, v_user));
  end if;
  v_was_disconnected := v_player.connection_state <> 'connected';
  if p_connection_generation is null then
    update public.match_players
       set connection_id = p_connection_id,
           connection_generation = case when p_connection_id is not distinct from connection_id then connection_generation else connection_generation + 1 end,
           connection_state = 'connected',
           last_heartbeat_at = now(),
           disconnected_at = null,
           reconnected_at = case when connection_state <> 'connected' then now() else reconnected_at end
     where match_id = p_match_id and user_id = v_user
     returning connection_generation into v_generation;
  elsif p_connection_generation <> v_player.connection_generation or p_connection_id is distinct from v_player.connection_id then
    return jsonb_build_object('ok', false, 'error', 'STALE_CONNECTION', 'connection_generation', v_player.connection_generation);
  else
    v_generation := v_player.connection_generation;
    update public.match_players set connection_state = 'connected', last_heartbeat_at = now(), disconnected_at = null where match_id = p_match_id and user_id = v_user;
  end if;

  select * into v_presence from public.player_presence where user_id = v_user for update;
  insert into public.player_presence(user_id, state, match_id, connection_id, connection_generation, last_heartbeat_at, disconnected_at, updated_at)
  values (v_user, 'in_match', p_match_id, p_connection_id, v_generation, now(), null, now())
  on conflict (user_id) do update
    set state = 'in_match', match_id = excluded.match_id, connection_id = excluded.connection_id, connection_generation = excluded.connection_generation, last_heartbeat_at = now(), disconnected_at = null, updated_at = now();

  if v_was_disconnected then
    perform public.emit_match_event(p_match_id, 'opponent_reconnected', v_user, jsonb_build_object('user_id', v_user));
  end if;
  return jsonb_build_object('ok', true, 'match_id', p_match_id, 'connection_id', p_connection_id, 'connection_generation', v_generation);
end;
$$;

create or replace function public.mark_match_disconnected(p_match_id uuid, p_connection_id text, p_connection_generation bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_match public.matches;
  v_player public.match_players;
  v_presence public.player_presence;
  v_now timestamptz := now();
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_connection_id is null or p_connection_generation is null then return jsonb_build_object('ok', false, 'error', 'STALE_CONNECTION'); end if;
  select m.* into v_match
    from public.matches m
   where m.id = p_match_id and m.status = 'active'
     and exists (select 1 from public.match_players p where p.match_id = m.id and p.user_id = v_user and p.active)
   for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  select * into v_player from public.match_players where match_id = p_match_id and user_id = v_user and active for update;
  if v_player.connection_generation <> p_connection_generation or v_player.connection_id is distinct from p_connection_id then
    return jsonb_build_object('ok', true, 'stale', true, 'connection_generation', v_player.connection_generation);
  end if;
  if v_player.connection_state = 'grace' then
    return jsonb_build_object('ok', true, 'already_disconnected', true, 'grace_until', v_player.disconnected_at + make_interval(secs => v_match.disconnect_grace_seconds), 'connection_generation', p_connection_generation);
  end if;
  update public.match_players set connection_state = 'grace', disconnected_at = coalesce(disconnected_at, v_now) where match_id = p_match_id and user_id = v_user;
  update public.player_presence
     set state = 'offline', disconnected_at = coalesce(disconnected_at, v_now), updated_at = v_now
   where user_id = v_user and match_id = p_match_id and connection_id = p_connection_id and connection_generation = p_connection_generation;
  perform public.emit_match_event(p_match_id, 'opponent_disconnected', v_user, jsonb_build_object('user_id', v_user, 'grace_seconds', v_match.disconnect_grace_seconds));
  return jsonb_build_object('ok', true, 'grace_until', v_now + make_interval(secs => v_match.disconnect_grace_seconds), 'connection_generation', p_connection_generation);
end;
$$;

create or replace function public.submit_guess(
  p_match_id uuid,
  p_action_id uuid,
  p_expected_round integer,
  p_expected_row integer,
  p_guess text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_match public.matches;
  v_player public.match_players;
  v_opponent public.match_players;
  v_guess text := lower(trim(p_guess));
  v_eval jsonb;
  v_next uuid;
  v_next_player public.match_players;
  v_status text := 'active';
  v_winner uuid := null;
  v_result text := null;
  v_reason text := null;
  v_new_row integer;
  v_new_round integer;
  v_other uuid;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_match_id is null or p_action_id is null then return jsonb_build_object('ok', false, 'error', 'INVALID_ACTION'); end if;
  if v_guess !~ '^[a-z]+$' then return jsonb_build_object('ok', false, 'error', 'INVALID_WORD'); end if;
  perform public.expire_due_matches();
  select * into v_match from public.matches where id = p_match_id for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  select * into v_player from public.match_players where match_id = p_match_id and user_id = v_user for update;
  select * into v_opponent from public.match_players where match_id = p_match_id and user_id <> v_user for update;
  if v_player.user_id is null or v_opponent.user_id is null then return jsonb_build_object('ok', false, 'error', 'NOT_A_PARTICIPANT'); end if;
  if exists (select 1 from public.match_moves where match_id = p_match_id and action_id = p_action_id and user_id = v_user) then
    return jsonb_build_object('ok', true, 'replayed', true, 'state', public.match_summary(p_match_id, v_user));
  end if;
  if exists (select 1 from public.match_moves where match_id = p_match_id and action_id = p_action_id) then return jsonb_build_object('ok', false, 'error', 'DUPLICATE_ACTION'); end if;
  if not v_player.active or not v_opponent.active or v_match.status <> 'active' then return jsonb_build_object('ok', false, 'error', 'MATCH_ENDED', 'state', public.match_summary(p_match_id, v_user)); end if;
  if v_match.current_player_id <> v_user then return jsonb_build_object('ok', false, 'error', 'NOT_YOUR_TURN'); end if;
  if v_match.current_round <> p_expected_round or v_match.current_row <> p_expected_row then return jsonb_build_object('ok', false, 'error', 'STALE_STATE', 'state', public.match_summary(p_match_id, v_user)); end if;
  if now() >= v_match.turn_deadline then
    v_other := v_opponent.user_id;
    update public.matches set status = 'completed', result = 'win', result_reason = 'timeout', winner_id = v_other, ended_at = now(), last_action_at = now() where id = p_match_id and status = 'active';
    perform public.finalize_match(p_match_id);
    return jsonb_build_object('ok', false, 'error', 'TURN_EXPIRED', 'state', public.match_summary(p_match_id, v_user));
  end if;
  if char_length(v_guess) <> v_match.length then return jsonb_build_object('ok', false, 'error', 'INVALID_LENGTH'); end if;
  if v_player.attempts >= v_player.attempt_limit then return jsonb_build_object('ok', false, 'error', 'NO_ATTEMPTS_LEFT'); end if;
  if exists (select 1 from public.match_moves where match_id = p_match_id and word = v_guess) then return jsonb_build_object('ok', false, 'error', 'ALREADY_GUESSED'); end if;
  if not exists (select 1 from public.game_words where length = v_match.length and word = v_guess) then return jsonb_build_object('ok', false, 'error', 'WORD_NOT_ALLOWED'); end if;

  v_eval := public.evaluate_word(v_guess, v_match.answer);
  insert into public.match_moves(match_id, action_id, user_id, player_no, round_no, row_no, move_no, word, evaluation)
  values (p_match_id, p_action_id, v_user, v_player.player_no, v_match.current_round, v_match.current_row, v_match.move_number, v_guess, v_eval);
  perform public.emit_match_event(p_match_id, 'guess_submitted', v_user, jsonb_build_object('move_no', v_match.move_number, 'row_no', v_match.current_row, 'player_id', v_user));
  perform public.emit_match_event(p_match_id, 'guess_result', v_user, jsonb_build_object('move_no', v_match.move_number, 'evaluation', v_eval));
  if (v_match.current_row + 1) % 2 = 0 then perform public.emit_match_event(p_match_id, 'round_completed', null, jsonb_build_object('round_no', floor((v_match.current_row + 1) / 2.0)::integer)); end if;
  update public.match_players set attempts = attempts + 1, remaining_clock = greatest(0, remaining_clock - floor(extract(epoch from (now() - v_match.turn_started_at)))::integer) where match_id = p_match_id and user_id = v_user;
  v_new_row := v_match.current_row + 1;
  v_new_round := floor(v_new_row / 2.0)::integer;

  if v_guess = v_match.answer then
    v_status := 'completed'; v_result := 'win'; v_reason := 'word'; v_winner := v_user;
    update public.matches set status = v_status, result = v_result, result_reason = v_reason, winner_id = v_winner, current_row = v_new_row, current_round = v_new_round, move_number = move_number + 1, ended_at = now(), last_action_at = now() where id = p_match_id;
  elsif (v_player.attempts + 1) >= v_player.attempt_limit and v_opponent.attempts >= v_opponent.attempt_limit then
    v_status := 'completed'; v_result := 'draw'; v_reason := 'draw';
    update public.matches set status = v_status, result = v_result, result_reason = v_reason, current_row = v_new_row, current_round = v_new_round, move_number = move_number + 1, ended_at = now(), last_action_at = now() where id = p_match_id;
  else
    select user_id into v_next from public.match_players where match_id = p_match_id and user_id <> v_user and attempts < attempt_limit and active;
    if v_next is null then v_next := v_user; end if;
    select * into v_next_player from public.match_players where match_id = p_match_id and user_id = v_next;
    update public.matches set current_player_id = v_next, current_row = v_new_row, current_round = v_new_round, move_number = move_number + 1, turn_started_at = now(), turn_deadline = now() + make_interval(secs => least(900, greatest(15, v_next_player.remaining_clock))), last_action_at = now() where id = p_match_id;
    perform public.emit_match_event(p_match_id, 'turn_changed', null, jsonb_build_object('current_player_id', v_next, 'turn_deadline', now() + make_interval(secs => least(900, greatest(15, v_next_player.remaining_clock))), 'row_no', v_new_row));
  end if;

  if v_status <> 'active' then perform public.finalize_match(p_match_id); end if;
  return jsonb_build_object('ok', true, 'replayed', false, 'evaluation', v_eval, 'state', public.match_summary(p_match_id, v_user));
exception when unique_violation then
  return jsonb_build_object('ok', true, 'replayed', true, 'state', public.match_summary(p_match_id, v_user));
end;
$$;

create or replace function public.forfeit_match(p_match_id uuid, p_action_id uuid default gen_random_uuid())
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_match public.matches;
  v_winner uuid;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  perform public.expire_due_matches();
  select * into v_match from public.matches m where m.id = p_match_id and exists (select 1 from public.match_players mp where mp.match_id = m.id and mp.user_id = v_user) for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  if v_match.status <> 'active' then return public.match_summary(p_match_id, v_user); end if;
  select user_id into v_winner from public.match_players where match_id = p_match_id and user_id <> v_user and active limit 1;
  update public.matches set status = 'completed', result = 'win', result_reason = 'forfeit', winner_id = v_winner, ended_at = now(), last_action_at = now() where id = p_match_id and status = 'active';
  perform public.finalize_match(p_match_id);
  return public.match_summary(p_match_id, v_user);
end;
$$;

revoke all on function public.evaluate_word(text,text) from public, anon, authenticated;
revoke all on function public.advance_profile_progress(uuid,integer,boolean,boolean) from public, anon, authenticated;
revoke all on function public.duel_attempt_limit(boolean) from public, anon, authenticated;
revoke all on function public.finalize_match(uuid) from public, anon, authenticated;
revoke all on function public.expire_due_matches() from public, anon, authenticated;
revoke all on function public.heartbeat_match(uuid,text,bigint) from public, anon, authenticated;
revoke all on function public.mark_match_disconnected(uuid,text,bigint) from public, anon, authenticated;
revoke all on function public.submit_guess(uuid,uuid,integer,integer,text) from public, anon, authenticated;
revoke all on function public.forfeit_match(uuid,uuid) from public, anon, authenticated;
grant execute on function public.heartbeat_match(uuid,text,bigint) to authenticated;
grant execute on function public.mark_match_disconnected(uuid,text,bigint) to authenticated;
grant execute on function public.submit_guess(uuid,uuid,integer,integer,text) to authenticated;
grant execute on function public.forfeit_match(uuid,uuid) to authenticated;

commit;

-- ===== 0006_social_history_cleanup.sql =====

begin;

create or replace function public.get_match_state(p_match_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.expire_due_matches();
  return public.match_summary(p_match_id, auth.uid());
end;
$$;

create or replace function public.list_match_history(p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_rows jsonb;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select coalesce(jsonb_agg(row_data order by created_at desc), '[]'::jsonb)
    into v_rows
    from (
      select h.created_at,
             jsonb_build_object(
               'match_id', h.match_id,
               'opponent_id', h.opponent_id,
               'opponent_name', coalesce(p.username, p.display_name, 'PLAYER'),
               'opponent_avatar', coalesce(p.avatar, 'LX'),
               'mode', h.mode,
               'result', h.result,
               'reason', h.reason,
               'guesses', h.guesses,
               'rounds', h.rounds,
               'duration_seconds', h.duration_seconds,
               'elo_before', h.elo_before,
               'elo_after', h.elo_after,
               'elo_delta', h.elo_delta,
               'abandoned', h.abandoned,
               'created_at', h.created_at
             ) as row_data
        from public.match_results h
        join public.profiles p on p.id = h.opponent_id
       where h.user_id = v_user
       order by h.created_at desc
       limit greatest(0, least(coalesce(p_limit, 50), 100))
      offset greatest(0, coalesce(p_offset, 0))
    ) history;
  return jsonb_build_object('ok', true, 'history', v_rows);
end;
$$;

create or replace function public.send_friend_request(p_to_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_from uuid := auth.uid();
  v_from_profile public.profiles;
  v_to_profile public.profiles;
  v_request public.friend_requests;
begin
  if v_from is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_to_id is null or p_to_id = v_from then return jsonb_build_object('ok', false, 'error', 'INVALID_RECIPIENT'); end if;
  select * into v_from_profile from public.profiles where id = v_from;
  select * into v_to_profile from public.profiles where id = p_to_id;
  if v_to_profile.id is null then return jsonb_build_object('ok', false, 'error', 'PLAYER_NOT_FOUND'); end if;
  insert into public.friend_requests(from_id, to_id, from_name, to_name, from_elo, from_avatar, to_elo, to_avatar)
  values (v_from, p_to_id, coalesce(v_from_profile.username, 'PLAYER'), coalesce(v_to_profile.username, 'PLAYER'), v_from_profile.elo, v_from_profile.avatar, v_to_profile.elo, v_to_profile.avatar)
  on conflict (from_id, to_id) do update set status = 'pending', updated_at = now()
  returning * into v_request;
  return jsonb_build_object('ok', true, 'id', v_request.id, 'status', v_request.status);
end;
$$;

create or replace function public.respond_friend_request(p_request_id uuid, p_accept boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_request public.friend_requests;
  v_status text;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_request from public.friend_requests where id = p_request_id and (from_id = v_user or to_id = v_user) for update;
  if not found or v_request.status <> 'pending' then return jsonb_build_object('ok', false, 'error', 'REQUEST_NOT_PENDING'); end if;
  if p_accept and v_request.to_id <> v_user then return jsonb_build_object('ok', false, 'error', 'RECIPIENT_ONLY'); end if;
  v_status := case when p_accept then 'accepted' else 'declined' end;
  update public.friend_requests set status = v_status, updated_at = now() where id = p_request_id;
  if p_accept then
    insert into public.friends(user_id, friend_id) values (v_request.from_id, v_request.to_id), (v_request.to_id, v_request.from_id) on conflict do nothing;
  end if;
  return jsonb_build_object('ok', true, 'status', v_status);
end;
$$;

create or replace function public.delete_friend_request(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_deleted integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  delete from public.friend_requests where id = p_request_id and (from_id = v_user or to_id = v_user) and status = 'pending';
  get diagnostics v_deleted = row_count;
  return jsonb_build_object('ok', v_deleted = 1);
end;
$$;

create or replace function public.remove_friend(p_friend_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_deleted integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  delete from public.friends where user_id = v_user and friend_id = p_friend_id;
  get diagnostics v_deleted = row_count;
  delete from public.friends where user_id = p_friend_id and friend_id = v_user;
  return jsonb_build_object('ok', v_deleted = 1);
end;
$$;

create or replace function public.send_match_challenge(
  p_to_id uuid,
  p_mode text default 'casual',
  p_length smallint default 5,
  p_request_id uuid default gen_random_uuid()
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_challenge public.match_challenges;
  v_recent integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  if p_to_id is null or p_to_id = v_user then return jsonb_build_object('ok', false, 'error', 'INVALID_RECIPIENT'); end if;
  if p_mode not in ('ranked','casual') or p_length not between 4 and 6 or p_request_id is null then return jsonb_build_object('ok', false, 'error', 'INVALID_CHALLENGE'); end if;
  if not exists (select 1 from public.friends where user_id = v_user and friend_id = p_to_id) then return jsonb_build_object('ok', false, 'error', 'FRIENDS_ONLY'); end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user, p_to_id)::text || greatest(v_user, p_to_id)::text, 4));
  if exists (select 1 from public.match_players mp join public.matches m on m.id = mp.match_id where mp.user_id in (v_user, p_to_id) and mp.active and m.status in ('waiting','starting','active')) then return jsonb_build_object('ok', false, 'error', 'PLAYER_BUSY'); end if;
  select count(*) into v_recent from public.match_challenges where from_id = v_user and created_at > now() - interval '1 minute';
  if v_recent >= 5 then return jsonb_build_object('ok', false, 'error', 'RATE_LIMITED'); end if;
  if exists (select 1 from public.match_challenges where from_id = v_user and to_id = p_to_id and mode = p_mode and status = 'pending' and expires_at > now()) then return jsonb_build_object('ok', false, 'error', 'CHALLENGE_EXISTS'); end if;
  insert into public.match_challenges(from_id, to_id, mode, length, request_id)
  values (v_user, p_to_id, p_mode, p_length, p_request_id)
  returning * into v_challenge;
  return jsonb_build_object('ok', true, 'challenge_id', v_challenge.id, 'expires_at', v_challenge.expires_at);
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'CHALLENGE_EXISTS');
end;
$$;

create or replace function public.create_match_from_challenge(p_challenge_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_challenge public.match_challenges;
  v_from_profile public.profiles;
  v_to_profile public.profiles;
  v_match public.matches;
  v_answer text;
  v_starter uuid;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_challenge from public.match_challenges where id = p_challenge_id and to_id = v_user and status = 'pending' for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'CHALLENGE_NOT_FOUND'); end if;
  if v_challenge.expires_at <= now() then update public.match_challenges set status = 'expired', updated_at = now() where id = p_challenge_id; return jsonb_build_object('ok', false, 'error', 'CHALLENGE_EXPIRED'); end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_challenge.from_id, v_challenge.to_id)::text || greatest(v_challenge.from_id, v_challenge.to_id)::text, 2));
  if exists (select 1 from public.match_players mp join public.matches m on m.id = mp.match_id where mp.user_id in (v_challenge.from_id, v_challenge.to_id) and mp.active and m.status in ('waiting','starting','active')) then return jsonb_build_object('ok', false, 'error', 'PLAYER_BUSY'); end if;
  select * into v_from_profile from public.profiles where id = v_challenge.from_id for update;
  select * into v_to_profile from public.profiles where id = v_challenge.to_id for update;
  select word into v_answer from public.game_words where length = v_challenge.length and is_answer order by gen_random_uuid() limit 1;
  if v_answer is null then return jsonb_build_object('ok', false, 'error', 'WORD_POOL_UNAVAILABLE'); end if;
  v_starter := case when random() < 0.5 then v_challenge.from_id else v_challenge.to_id end;
  insert into public.matches(mode, ranked, status, length, max_attempts, answer, starter_id, current_player_id, turn_started_at, turn_deadline, started_at)
  values (v_challenge.mode, v_challenge.mode = 'ranked', 'active', v_challenge.length, 7, v_answer, v_starter, v_starter, now(), now() + interval '90 seconds', now()) returning * into v_match;
  insert into public.match_players(match_id, user_id, player_no, elo_before, attempt_limit, remaining_clock) values
    (v_match.id, v_challenge.from_id, 1, v_from_profile.elo, public.duel_attempt_limit(v_starter = v_challenge.from_id), 90),
    (v_match.id, v_challenge.to_id, 2, v_to_profile.elo, public.duel_attempt_limit(v_starter = v_challenge.to_id), 90);
  update public.match_challenges set status = 'matched', match_id = v_match.id, updated_at = now() where id = p_challenge_id;
  perform public.emit_match_event(v_match.id, 'match_found', null, jsonb_build_object('match_id', v_match.id, 'mode', v_challenge.mode, 'length', v_challenge.length));
  perform public.emit_match_event(v_match.id, 'match_ready', null, jsonb_build_object('match_id', v_match.id, 'starter_id', v_starter));
  perform public.emit_match_event(v_match.id, 'match_started', null, jsonb_build_object('match_id', v_match.id, 'current_player_id', v_starter, 'turn_deadline', v_match.turn_deadline));
  return public.match_summary(v_match.id, v_user);
end;
$$;

create or replace function public.respond_match_challenge(p_challenge_id uuid, p_accept boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_challenge public.match_challenges;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_challenge from public.match_challenges where id = p_challenge_id and to_id = v_user and status = 'pending' for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'CHALLENGE_NOT_FOUND'); end if;
  if not p_accept then update public.match_challenges set status = 'declined', updated_at = now() where id = p_challenge_id; return jsonb_build_object('ok', true, 'status', 'declined'); end if;
  return public.create_match_from_challenge(p_challenge_id);
end;
$$;

create or replace function public.cancel_match_challenge(p_challenge_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_count integer;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  update public.match_challenges set status = 'cancelled', updated_at = now() where id = p_challenge_id and from_id = v_user and status = 'pending';
  get diagnostics v_count = row_count;
  return jsonb_build_object('ok', v_count = 1);
end;
$$;

create or replace function public.request_rematch(p_match_id uuid, p_request_id uuid default gen_random_uuid())
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid := auth.uid();
  v_match public.matches;
  v_opponent uuid;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'AUTH_REQUIRED'); end if;
  select * into v_match from public.matches where id = p_match_id and status in ('completed','abandoned') and exists (select 1 from public.match_players where match_id = public.matches.id and user_id = v_user) for share;
  if not found then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  select user_id into v_opponent from public.match_players where match_id = p_match_id and user_id <> v_user limit 1;
  if v_opponent is null then return jsonb_build_object('ok', false, 'error', 'MATCH_NOT_FOUND'); end if;
  perform pg_advisory_xact_lock(hashtextextended(least(v_user, v_opponent)::text || greatest(v_user, v_opponent)::text, 4));
  if exists (select 1 from public.match_challenges where from_id = v_user and to_id = v_opponent and mode = v_match.mode and status = 'pending' and expires_at > now()) then return jsonb_build_object('ok', false, 'error', 'CHALLENGE_EXISTS'); end if;
  insert into public.match_challenges(from_id, to_id, mode, length, request_id)
  values (v_user, v_opponent, v_match.mode, v_match.length, p_request_id);
  return jsonb_build_object('ok', true, 'status', 'pending');
exception when unique_violation then
  return jsonb_build_object('ok', false, 'error', 'CHALLENGE_EXISTS');
end;
$$;

revoke all on function public.get_match_state(uuid) from public, anon, authenticated;
revoke all on function public.list_match_history(integer,integer) from public, anon, authenticated;
revoke all on function public.remove_friend(uuid) from public, anon, authenticated;
grant execute on function public.remove_friend(uuid) to authenticated;
revoke all on function public.send_friend_request(uuid) from public, anon, authenticated;
revoke all on function public.respond_friend_request(uuid,boolean) from public, anon, authenticated;
revoke all on function public.delete_friend_request(uuid) from public, anon, authenticated;
revoke all on function public.send_match_challenge(uuid,text,smallint,uuid) from public, anon, authenticated;
revoke all on function public.create_match_from_challenge(uuid) from public, anon, authenticated;
revoke all on function public.respond_match_challenge(uuid,boolean) from public, anon, authenticated;
revoke all on function public.cancel_match_challenge(uuid) from public, anon, authenticated;
revoke all on function public.request_rematch(uuid,uuid) from public, anon, authenticated;
grant execute on function public.get_match_state(uuid) to authenticated;
grant execute on function public.list_match_history(integer,integer) to authenticated;
grant execute on function public.send_friend_request(uuid) to authenticated;
grant execute on function public.respond_friend_request(uuid,boolean) to authenticated;
grant execute on function public.delete_friend_request(uuid) to authenticated;
grant execute on function public.send_match_challenge(uuid,text,smallint,uuid) to authenticated;
grant execute on function public.create_match_from_challenge(uuid) to authenticated;
grant execute on function public.respond_match_challenge(uuid,boolean) to authenticated;
grant execute on function public.cancel_match_challenge(uuid) to authenticated;
grant execute on function public.request_rematch(uuid,uuid) to authenticated;

-- Optional cleanup hook. Projects without pg_cron can call expire_due_matches from a trusted scheduler or a player RPC path.
do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    begin
      execute 'create extension if not exists pg_cron';
      if not exists (select 1 from cron.job where jobname = 'loutris-expire-matches') then
        perform cron.schedule('loutris-expire-matches', '* * * * *', 'select public.expire_due_matches()');
      end if;
    exception when others then
      null;
    end;
  end if;
end;
$$;

commit;
