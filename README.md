# Loutris

Loutris is a browser-based word game with offline solo play and Supabase-backed online multiplayer.

## Modes and trust model

- Classic, Daily, Practice, and Training continue to run locally. Bots are allowed only in explicit Practice/Training flows.
- Ranked and Casual are authenticated human-vs-human modes backed by Supabase PostgreSQL and Realtime. They never fall back to bots or cross-tab transport.
- The browser is untrusted. PostgreSQL owns matchmaking, match state, answer validation, turns, timers, winners, results, Elo, progression, challenges, and history.
- `localStorage` stores UI preferences, cosmetics, and local/offline cache only. It is not authoritative for online matches or competitive progression.
- Only the Supabase URL and publishable key may be exposed to the browser. Never place a service-role/private key in this repository or frontend environment.

## Local development

Generate a blank-safe runtime config or provide frontend-safe environment variables:

```powershell
npm run generate:runtime-config
```

Serve the repository over HTTP; do not use `file://` for authentication or cloud testing.

```powershell
python -m http.server 8080
```

Open `http://127.0.0.1:8080/`.

## Checks

Node.js 20+ is recommended.

```powershell
npm run check
```

The checks cover JavaScript syntax, source security rules, Supabase schema/RLS/RPC contracts, production DOM wiring, local game rules, local-store validation, online transport contracts, and mocked matchmaking/Reatime behavior.

PostgreSQL concurrency/RLS and cross-device checks require a disposable or local Supabase project. If the Supabase CLI is available:

```powershell
supabase db reset
supabase test db
```

If the CLI or project is unavailable, report those database/device checks as unrun rather than treating browser tests as proof of server security.

## Supabase deployment

1. Apply only `supabase/migrations/0001_core_profiles_words.sql` through `0006_social_history_cleanup.sql`, in order, or apply the generated `supabase/schema.sql` to a clean project. Do not apply anything under `supabase/legacy/`.
2. Generate and apply `supabase/seed.sql` with `npm run generate:word-seed`; it includes the complete legal guess pool and answer flags.
3. Configure Email Auth, production/local redirect URLs, and Realtime publication for match events, presence, and challenges.
4. Enable `pg_cron` and verify the idempotent `loutris-expire-matches` job runs `select public.expire_due_matches()` every minute. If migration-time creation was denied, create it once in SQL Editor with `select cron.schedule('loutris-expire-matches', '* * * * *', 'select public.expire_due_matches()');`.
5. Set `SUPABASE_URL` and `SUPABASE_PUBLISHABLE_KEY` in the static host environment. Never set a service-role key.
6. Test two different authenticated browsers/devices: Ranked/Casual queueing, the server-derived 4-attempt starter/3-attempt other rule, synchronized moves, server timers, stale-connection rejection, disconnect grace/reconnect, finalization, Elo/history idempotency, and friend challenges.
7. Deploy the static frontend to Cloudflare Pages, Netlify, Vercel, or another HTTPS static host.

See [MULTIPLAYER_SETUP.md](MULTIPLAYER_SETUP.md) and [MULTIPLAYER_ARCHITECTURE.md](MULTIPLAYER_ARCHITECTURE.md) for the complete setup, security model, deployment steps, and remaining manual verification gates.
