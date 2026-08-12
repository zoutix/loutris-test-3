begin;

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'match_players' and column_name = 'connection_generation') then
    alter table public.match_players add column connection_generation bigint not null default 0 check (connection_generation >= 0);
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'player_presence' and column_name = 'connection_generation') then
    alter table public.player_presence add column connection_generation bigint not null default 0 check (connection_generation >= 0);
  end if;
  update public.matches set max_attempts = 7 where max_attempts <> 7;
  update public.match_players mp
     set attempt_limit = case when m.starter_id = mp.user_id then 4 else 3 end
    from public.matches m
   where m.id = mp.match_id and mp.attempt_limit not in (3,4);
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
