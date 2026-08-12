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
