# Legacy Supabase SQL

These SQL files are obsolete historical hardening drafts and are **not part of the production deployment path**.

Do not apply them to a project. They target an older schema and may conflict with the canonical multiplayer implementation.

The only supported production database paths are:

1. `supabase/migrations/0001_core_profiles_words.sql`
2. `supabase/migrations/0002_multiplayer_tables.sql`
3. `supabase/migrations/0003_rls_grants_views.sql`
4. `supabase/migrations/0004_matchmaking_rpc.sql`
5. `supabase/migrations/0005_match_lifecycle_rpc.sql`
6. `supabase/migrations/0006_social_history_cleanup.sql`

For a clean project, `supabase/schema.sql` is generated from that same chain.
