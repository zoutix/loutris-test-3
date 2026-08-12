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
