# Loutris multiplayer architecture

## System boundary

```text
Existing Loutris UI
  ├─ local Classic / Daily / Practice / Training
  │    └─ Game + Store + localStorage cache
  └─ online Ranked / Casual / friend challenges
       ├─ Supabase Auth session
       ├─ Supabase RPC adapter: js/supabase.js
       ├─ online coordinator: js/net.js
       └─ PostgreSQL + Realtime
            ├─ profiles / game_words
            ├─ matchmaking_queue
            ├─ matches / match_players
            ├─ match_moves / match_events
            ├─ match_results
            ├─ player_presence
            └─ friend_requests / friends / match_challenges
```

The browser is untrusted. Supabase Auth identifies the caller, PostgreSQL validates every sensitive action, and Realtime only distributes committed events. No service-role/private key is included in frontend code.

## Mode separation

- **Ranked**: authenticated human vs authenticated human, Elo enabled, official result, immutable server history.
- **Casual**: authenticated human vs authenticated human, no Elo change, official server result and history.
- **Practice/Training**: local browser game. Bots may be used only here when the caller explicitly selects a training path.
- **Classic/Daily**: existing local single-player paths remain intact.

Ranked and Casual never use BroadcastChannel, local peer discovery, generated players, or bot fallback.

## Database design

- `profiles` stores the server-owned identity, Elo, win/loss/draw, streak, season, XP, and level fields. Direct browser writes are revoked; profile settings use `save_profile_settings`.
- `game_words` stores normalized legal guesses and server-selected answers. The active answer is hidden from browser-readable state.
- `matchmaking_queue` stores one authenticated search row per player. It records mode, word length, Elo snapshot, enqueue time, widening search range, and idempotency request id.
- `matches` stores the authoritative lifecycle and game cursor: mode, status, answer, starter, current player, current round/row/move, server turn timestamps/deadline, winner/result, disconnect grace, and settlement metadata.
- `match_players` stores each side's player number, Elo at match start, the server-derived 4/3 attempt budget (starter/other), remaining server clock, heartbeat/connection state, connection id plus generation ownership, and active marker.
- `match_moves` stores one committed move per action id and move number, including the server evaluation. Unique constraints prevent replay and duplicate words.
- `match_events` stores small ordered notifications. Each match has a monotonic sequence allocated under an advisory transaction lock.
- `match_results` is immutable per-player history with opponent, mode, result, reason, duration, attempts, Elo before/after/delta, and abandonment.
- `player_presence` stores server heartbeat state. Realtime Presence can improve UI responsiveness, but the database row/heartbeat is the trusted disconnect signal.
- `friend_requests` and normalized `friends` provide cross-device social relationships.
- `match_challenges` stores friend invites, acceptance/decline, expiry, and the match created from an accepted challenge.

## Matchmaking flow

1. A signed-in client creates a UUID request id and calls `join_matchmaking(mode, length, request_id)`.
2. PostgreSQL locks the caller's account/active-match decision and rejects a duplicate active queue/match.
3. The caller is inserted into `matchmaking_queue` if no compatible queue row exists.
4. The function claims one waiting human of the same mode/length with `FOR UPDATE SKIP LOCKED`. It uses the server Elo snapshot and a range that begins at ±200 and widens to ±300, ±400, and ±600 as queue age increases.
5. The function selects the answer, starter, and turn deadline, creates `matches` and two `match_players` rows, marks both queue rows matched, updates presence, and emits `match_found`, `match_ready`, and `match_started`.
6. If no opponent exists, the function returns a queued state. The client continues polling `get_queue_status()` and can call `cancel_matchmaking()`. No bot is created.

The same active-player locks are used for friend challenge match creation, preventing an accepted challenge from creating a second active match.

## Lifecycle state machine

```text
waiting -> starting -> active -> completed
                         │         └-> abandoned
                         └────────────> cancelled
```

Only server functions perform transitions. Terminal states cannot return to an active state. Queue cancellation is separate from a match cancellation and cannot cancel a match that was already atomically claimed.

## Server-authoritative moves

The client calls:

```text
submit_guess(match_id, action_id, expected_round, expected_row, guess)
```

PostgreSQL:

1. Authenticates `auth.uid()`.
2. Locks the match row.
3. Runs due-match expiry.
4. Verifies the caller is an active participant and it is their turn.
5. Verifies the expected round/row cursor and server deadline.
6. Validates format, length, legal word list, the server-derived 4/3 starter/other budget, unique action id, and unique word.
7. Evaluates the word against the hidden answer.
8. Inserts the move and increments the authenticated player's attempt count.
9. Derives a win, draw, or the next player/row/turn deadline from committed state.
10. Emits safe move/turn events and returns a redacted authoritative snapshot.

The request cannot provide `winner_id`, `result`, `current_player_id`, Elo, answer, or timer values. A duplicate action id returns the original committed state without inserting another move. Concurrent submissions serialize on the match row.

## Timers and disconnects

The server stores `turn_started_at` and `turn_deadline`. The browser calculates a display countdown only; it cannot extend or complete a turn.

A heartbeat updates `match_players` and `player_presence` only when the supplied connection id and server-issued generation own the row. A stale tab's disconnect is a no-op. When the browser loses visibility or unloads, it calls `mark_match_disconnected()` as a best-effort signal. The server marks the owned connection `grace` and emits `opponent_disconnected`. Reconnection claims/restores the current connection, calls `heartbeat_match()`, fetches `get_match_state()`, and resubscribes to Realtime.

`expire_due_matches()` is invoked by normal gameplay RPCs and must be scheduled with `pg_cron` every minute. It converts heartbeat silence to grace, completes overdue turns server-side, and finalizes a disconnect only after `disconnect_grace_seconds` has elapsed; reconnecting before that window restores normal play. Its row locks and settlement marker make concurrent cron/browser expiry idempotent.

## Realtime flow

- Lobby presence uses the Supabase client and server-backed heartbeat state.
- Each active match subscribes only to safe `match_events` on a match-specific channel; connection ids, generations, and raw presence rows are never published to the browser.
- Challenges subscribe only to recipient rows with RLS filters; outgoing status changes are not treated as incoming invites.
- Events are intentionally small: match found/ready/started, turn changed, guess submitted/result, disconnect/reconnect, round completion, and match completion/abandonment.
- The client tracks the last match event sequence and drops duplicates/out-of-order events.
- Realtime disconnect is not treated as a game result. The client resubscribes and fetches the authoritative match snapshot after recovery.

## Results and Elo

`finalize_match()` is reachable only through server-side lifecycle functions. It locks the terminal match, claims its settlement marker before profile mutation, locks both profile rows in deterministic UUID order, derives the winner/result from committed match state, and writes exactly one result row per player.

For Ranked wins, Elo is calculated from the Elo values captured in `match_players.elo_before`, then both profiles are updated atomically. Wins, losses, draws, streaks, games played, XP, and level progression are server-updated. The unique `(match_id, user_id)` result key and locked settlement path prevent duplicate awards.

Casual records the official result and history but does not change Elo. The browser only adopts the resulting profile snapshot; it never calls `Store.recordMatch()` to author an online result.

## Friend challenges

Friend requests are created and accepted with authenticated RPCs. Acceptance creates reciprocal normalized `friends` rows. The Invite action calls `send_match_challenge(friend_id, mode, length, request_id)`. The recipient receives a Realtime challenge notification and accepts with `respond_match_challenge()`; the server atomically creates the match and returns its safe state. Decline/cancel/expiry are server transitions. Rematch creates another server challenge after a finalized match.

## RLS and grants

All multiplayer tables have RLS enabled. Browser roles:

- cannot insert/update/delete matches, participants, moves, events, results, profiles, presence, queue rows, or challenges directly;
- can select only their own queue/presence/challenge rows;
- can select match rows/moves/events/results only through participant policies;
- use tightly scoped authenticated RPCs for all state mutation;
- never receive the active answer through direct table access or the redacted state RPC.

Security-definer functions set an explicit `search_path`, validate `auth.uid()`, and use row/advisory locks where concurrent requests can conflict.

## Client modules

- `js/supabase-config.js`: blank-safe frontend configuration.
- `js/supabase.js`: auth, profile/leaderboard APIs, approved RPC wrappers, and Realtime subscriptions.
- `js/net.js`: the only online coordinator. It owns queue polling, presence heartbeats, event de-duplication, reconnect callbacks, and challenge notification wiring.
- `js/screens/play.js`: Ranked/Casual search UI and match-found presentation.
- `js/screens/match.js`: remote snapshot projection, server move submission, server timer rendering, disconnect/reconnect state, and official result display. Its local Game path remains for offline modes.
- `js/screens/meta2.js`: cloud friend requests, accepted-friend cache, and cross-device challenge buttons.
- `js/store.js`: local UI/cosmetic/Practice cache. It is not authoritative for online match state or Elo.

## Deployment trust model

The only dashboard-only actions are creating/selecting the Supabase project, configuring Auth provider/redirects, setting safe URL/publishable key values, applying migrations/seed if not automated, verifying Realtime publication, enabling `pg_cron` and the idempotent `loutris-expire-matches` one-minute job, and deploying the static frontend. If the migration cannot create the job, enable the extension under **Database → Extensions** and run `select cron.schedule('loutris-expire-matches', '* * * * *', 'select public.expire_due_matches()');` once in SQL Editor. A traditional dedicated game server is not required for this turn-based protocol.

Before public Ranked launch, run the SQL concurrency/RLS checks and a two-account, two-device smoke test against a disposable project. Node tests prove client contracts and local logic; they do not prove deployed PostgreSQL locking, RLS, Realtime, or cross-device behavior.
