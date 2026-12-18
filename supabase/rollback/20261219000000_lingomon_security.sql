-- Rollback of supabase/migrations/20261219000000_lingomon_security.sql. Run as one transaction (`psql -1 -f`).
-- Restores the pre-migration schema, policies and grants. Data written since the migration is kept:
--   * the latest private backups are copied back into profiles.data (which is public again after this);
--   * ratings changed by resolve_battle() and battle_history rows it wrote stay;
--   * the battle_results audit log is dropped.
-- Run it only together with reverting the extension to a version that does not call resolve_battle/profile_backups.

drop trigger if exists lingomon_profile_data_to_backup on public.profiles;
drop trigger if exists lingomon_guard_profile_stats on public.profiles;
drop trigger if exists lingomon_client_history_insert on public.battle_history;

do $$ begin
  if to_regclass('public.profile_backups') is not null then
    update public.profiles p set data = b.data from public.profile_backups b where b.user_id = p.id;
  end if;
end $$;

drop function if exists public.resolve_battle(boolean, uuid, integer, integer, text, text, jsonb, jsonb);
drop function if exists public.resolve_battle(boolean, uuid, integer, integer);
drop function if exists public.lingomon_team_summary(jsonb);
drop function if exists public.lingomon_js_round(numeric);
drop function if exists public.lingomon_guard_profile_stats();
drop function if exists public.lingomon_profile_data_to_backup();
drop function if exists public.lingomon_client_history_insert();
drop table if exists public.profile_backups;
drop table if exists public.battle_results;

-- Supabase's default grants, as found on 2026-12-19 (Q7).
grant all on public.profiles, public.battle_teams, public.friendships, public.battle_history to anon, authenticated;
