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
