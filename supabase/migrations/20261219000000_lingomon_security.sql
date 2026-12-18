-- Lingomon: private backups, server-side ratings, least-privilege grants.
-- Written against the production schema as inspected on 2026-12-19 (profiles, battle_teams, friendships,
-- battle_history; RLS on; Supabase default grants; no triggers, no functions). Rollback:
-- supabase/rollback/20261219000000_lingomon_security.sql. Rollout and old-client behaviour: docs/ROLLOUT.md.
-- Re-runnable. Run it as one transaction (SQL editor, or `psql -1 -f`).
--
-- Fixes:
--   1. profiles.data (the cloud backup: WordDex with caught-on domains and page snippets) was readable by anyone with
--      the public anon key, because profiles has `SELECT ... using (true)`. Backups move to profile_backups (owner-only).
--      profiles.data stays as an always-empty column so old extension versions (`select *`, `update {data}`) keep
--      working; a trigger redirects what they write into profile_backups.
--   2. Clients could set their own rating/wins/losses through "Users can update own profile". A trigger now refuses
--      client changes to those columns; resolve_battle() (SECURITY DEFINER) is the only writer and also writes the
--      battle_history row with the server's rating change.
--   3. anon/authenticated held every privilege (incl. TRUNCATE, TRIGGER, REFERENCES) on every table. Grants are cut
--      down to what the extension uses.
--
-- What it cannot fix: battles are simulated in the browser, so the server cannot verify who won. resolve_battle()
-- bounds a dishonest client to its own row, to the formula's per-battle range and to rate limits.

-- 1. Private backups ------------------------------------------------------------------------------------------------
create table if not exists public.profile_backups (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.profile_backups enable row level security;
drop policy if exists profile_backups_select_own on public.profile_backups;
drop policy if exists profile_backups_insert_own on public.profile_backups;
drop policy if exists profile_backups_update_own on public.profile_backups;
create policy profile_backups_select_own on public.profile_backups
  for select to authenticated using ((select auth.uid()) = user_id);
create policy profile_backups_insert_own on public.profile_backups
  for insert to authenticated with check ((select auth.uid()) = user_id);
create policy profile_backups_update_own on public.profile_backups
  for update to authenticated using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id);
revoke all on public.profile_backups from public, anon, authenticated;
grant select, insert, update on public.profile_backups to authenticated;
grant all on public.profile_backups to service_role;

-- Copy existing backups (never overwrites a backup that is already there), then empty the public column.
insert into public.profile_backups (user_id, data, updated_at)
select id, data, coalesce(updated_at, now())
  from public.profiles
 where data is not null and data <> '{}'::jsonb
on conflict (user_id) do nothing;
update public.profiles set data = '{}'::jsonb where data is not null and data <> '{}'::jsonb;

-- Old extension versions back up with `update profiles set data = ...`: store that privately instead.
create or replace function public.lingomon_profile_data_to_backup()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.data is not null and jsonb_typeof(new.data) = 'object' and new.data <> '{}'::jsonb then
    insert into public.profile_backups as b (user_id, data, updated_at)
    values (new.id, new.data, now())
    on conflict (user_id) do update set data = excluded.data, updated_at = excluded.updated_at;
  end if;
  new.data := '{}'::jsonb;
  return new;
end;
$$;
drop trigger if exists lingomon_profile_data_to_backup on public.profiles;
create trigger lingomon_profile_data_to_backup
  before insert or update of data on public.profiles
  for each row execute function public.lingomon_profile_data_to_backup();

-- 2. Rating columns are server-owned --------------------------------------------------------------------------------
create or replace function public.lingomon_guard_profile_stats()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- Only direct client writes are restricted; resolve_battle() runs as its owner, the dashboard and service_role
  -- keep full access.
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.rating := 1000;   -- what profile.js sends for a new profile
    new.wins := 0;
    new.losses := 0;
    return new;
  end if;
  if new.rating is distinct from old.rating
     or new.wins is distinct from old.wins
     or new.losses is distinct from old.losses then
    raise exception 'profiles.rating, wins and losses can only be changed by resolve_battle()'
      using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists lingomon_guard_profile_stats on public.profiles;
create trigger lingomon_guard_profile_stats
  before insert or update on public.profiles
  for each row execute function public.lingomon_guard_profile_stats();

-- Old extension versions still insert their own battle_history rows. Their rating writes are refused now, so the
-- rating change they report did not happen: record 0. (The new extension lets resolve_battle() write the row.)
create or replace function public.lingomon_client_history_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_user in ('anon', 'authenticated') then
    new.rating_change := 0;
  end if;
  return new;
end;
$$;
drop trigger if exists lingomon_client_history_insert on public.battle_history;
create trigger lingomon_client_history_insert
  before insert on public.battle_history
  for each row execute function public.lingomon_client_history_insert();

-- Server-side log of resolved battles: audit trail and rate-limit source (battle_history is client-insertable).
create table if not exists public.battle_results (
  id            bigint generated always as identity primary key,
  user_id       uuid        not null references auth.users (id) on delete cascade,
  opponent_id   uuid,
  is_bot        boolean     not null,
  won           boolean     not null,
  placement     boolean     not null,
  rating_before integer     not null,
  rating_after  integer     not null,
  created_at    timestamptz not null default now()
);
create index if not exists battle_results_user_created_idx on public.battle_results (user_id, created_at desc);
alter table public.battle_results enable row level security;
drop policy if exists battle_results_select_own on public.battle_results;
create policy battle_results_select_own on public.battle_results
  for select to authenticated using (user_id = (select auth.uid()));
revoke all on public.battle_results from public, anon, authenticated;
grant select on public.battle_results to authenticated;
grant all on public.battle_results to service_role;

-- JavaScript's Math.round (ties toward +infinity), so results match battle.js exactly.
create or replace function public.lingomon_js_round(x numeric)
returns integer
language sql
immutable
set search_path = ''
as $$ select floor(x + 0.5)::integer $$;

-- Keeps the {word, rarity} shape battle.js stores, at most 10 entries, bounded strings.
create or replace function public.lingomon_team_summary(p jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select case when jsonb_typeof(p) = 'array' then coalesce(
           (select jsonb_agg(jsonb_build_object('word', left(e ->> 'word', 64), 'rarity', left(e ->> 'rarity', 20)) order by n)
              from jsonb_array_elements(p) with ordinality as t(e, n)
             where n <= 10 and jsonb_typeof(e) = 'object'),
           '[]'::jsonb)
         else '[]'::jsonb end
$$;

drop function if exists public.resolve_battle(boolean, uuid, integer, integer);

-- p_won:           did the caller win? (client-reported; see header)
-- p_opponent_id:   the opponent's user id for a player battle; NULL for a bot battle.
-- p_player_power, p_enemy_power: bot battles only; the team powers battle.js uses in the bot formula (the bot is
--                  generated client-side); the resulting change is clamped to 2..4 anyway.
-- p_opponent_name, p_opponent_avatar: bot battles only (display text for the history row); player battles use
--                  the opponent's stored username / avatar seed.
-- p_player_team, p_opponent_team: [{word, rarity}] for the history row.
create or replace function public.resolve_battle(
  p_won             boolean,
  p_opponent_id     uuid    default null,
  p_player_power    integer default null,
  p_enemy_power     integer default null,
  p_opponent_name   text    default null,
  p_opponent_avatar text    default null,
  p_player_team     jsonb   default null,
  p_opponent_team   jsonb   default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid          uuid := auth.uid();
  v_is_bot       boolean := p_opponent_id is null;
  v_me           record;
  v_opp_rating   integer;
  v_opp_name     text;
  v_opp_avatar   text;
  v_wins         integer;
  v_losses       integer;
  v_rating       integer;
  v_enemy_rating integer;
  v_enemy_power  integer;
  v_delta        integer;
  v_change       integer;
  v_new          integer;
  v_placement    boolean;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  if p_won is null then
    raise exception 'p_won is required' using errcode = '22023';
  end if;
  if v_is_bot then
    if p_player_power is null or p_enemy_power is null or p_player_power < 0 or p_enemy_power < 0 then
      raise exception 'bot battles need non-negative p_player_power and p_enemy_power' using errcode = '22023';
    end if;
  elsif p_opponent_id = v_uid then
    raise exception 'cannot resolve a battle against yourself' using errcode = '22023';
  end if;

  -- Lock the profile rows involved in id order, so concurrent calls (same player twice, or two players against each
  -- other) serialise without deadlocks and read committed values.
  perform 1 from public.profiles
   where id = v_uid or id = p_opponent_id
   order by id
   for update;

  select id, rating, wins, losses into v_me from public.profiles where id = v_uid;
  if not found then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  if not v_is_bot then
    select p.rating, coalesce(p.username, 'Opponent'), coalesce(p.avatar_seed, p.id::text)
      into v_opp_rating, v_opp_name, v_opp_avatar
      from public.profiles p
     where p.id = p_opponent_id
       and exists (select 1 from public.battle_teams t where t.user_id = p.id);  -- matchmaking only offers these
    if not found then
      raise exception 'opponent not found' using errcode = 'P0002';
    end if;
  end if;

  -- Replay / flood guards (after the lock, so one player's concurrent calls are serialised).
  if exists (select 1 from public.battle_results
              where user_id = v_uid and created_at > now() - interval '2 seconds') then
    raise exception 'battle already resolved; try again shortly' using errcode = 'LM429';
  end if;
  if (select count(*) from public.battle_results
       where user_id = v_uid and created_at > now() - interval '1 hour') >= 120 then
    raise exception 'too many battles this hour' using errcode = 'LM429';
  end if;
  if not v_is_bot and (select count(*) from public.battle_results
                        where user_id = v_uid and opponent_id = p_opponent_id
                          and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many battles against this player this hour' using errcode = 'LM429';
  end if;

  -- Same steps as BattleSystem.endBattle / calculateRatingChange in the previous battle.js: the counter is
  -- incremented before the formula; the other counter is written back unchanged.
  v_wins   := case when p_won then coalesce(v_me.wins, 0) + 1 else v_me.wins end;
  v_losses := case when p_won then v_me.losses else coalesce(v_me.losses, 0) + 1 end;
  v_rating := coalesce(v_me.rating, 0);
  v_placement := (coalesce(v_wins, 0) + coalesce(v_losses, 0)) <= 5;

  if v_placement then
    v_delta := case when p_won then 200 + case when v_is_bot then 0 else 50 end else 20 end;
  elsif v_is_bot then
    v_enemy_power := case when p_enemy_power = 0 then p_player_power else p_enemy_power end;  -- `enemyPower || userPower`
    v_delta := least(4, greatest(2, 3 + public.lingomon_js_round((v_enemy_power - p_player_power) / 300.0)));
  else
    v_enemy_rating := coalesce(nullif(v_opp_rating, 0), 1000);                               -- `rating || 1000`
    v_delta := least(8, greatest(6, 7 + public.lingomon_js_round((v_enemy_rating - v_rating) / 100.0)));
  end if;
  v_change := case when p_won then v_delta else -v_delta end;
  v_new := greatest(0, v_rating + v_change);

  -- Only the caller's row changes. The previous client also tried to update the opponent's row, but the
  -- "Users can update own profile" policy made that a no-op in production; see docs/ROLLOUT.md.
  update public.profiles set rating = v_new, wins = v_wins, losses = v_losses where id = v_uid;

  insert into public.battle_results (user_id, opponent_id, is_bot, won, placement, rating_before, rating_after)
  values (v_uid, p_opponent_id, v_is_bot, p_won, v_placement, v_rating, v_new);

  insert into public.battle_history
    (user_id, opponent_id, opponent_name, opponent_avatar, result, rating_change, player_team, opponent_team)
  values
    (v_uid, p_opponent_id,
     case when v_is_bot then left(coalesce(nullif(btrim(p_opponent_name), ''), 'Wild Bot'), 64)
          else v_opp_name end,
     case when v_is_bot then left(coalesce(nullif(btrim(p_opponent_avatar), ''), 'bot'), 64)
          else v_opp_avatar end,
     case when p_won then 'win' else 'loss' end,
     v_change,
     public.lingomon_team_summary(p_player_team),
     public.lingomon_team_summary(p_opponent_team));

  return jsonb_build_object('rating', v_new, 'wins', v_wins, 'losses', v_losses, 'change', v_change,
                            'placement', v_placement);
end;
$$;

-- Supabase's default privileges grant EXECUTE on new functions to anon/authenticated: take it back.
revoke all on function public.resolve_battle(boolean, uuid, integer, integer, text, text, jsonb, jsonb) from public, anon;
grant execute on function public.resolve_battle(boolean, uuid, integer, integer, text, text, jsonb, jsonb) to authenticated;
revoke all on function public.lingomon_js_round(numeric) from public, anon, authenticated;
revoke all on function public.lingomon_team_summary(jsonb) from public, anon, authenticated;
revoke all on function public.lingomon_guard_profile_stats() from public, anon, authenticated;
revoke all on function public.lingomon_profile_data_to_backup() from public, anon, authenticated;
revoke all on function public.lingomon_client_history_insert() from public, anon, authenticated;

-- 3. Least-privilege grants (RLS policies are unchanged) ------------------------------------------------------------
-- Nobody but the owner needs TRUNCATE, TRIGGER or REFERENCES; anon has no write flow (all writes need a session).
revoke truncate, trigger, references on public.profiles, public.battle_teams, public.friendships, public.battle_history
  from anon, authenticated;
revoke insert, update, delete on public.profiles, public.battle_teams, public.friendships, public.battle_history
  from anon;
-- anon keeps SELECT on profiles and battle_teams (public profile display; nothing private is left in them).
-- friendships and battle_history are only visible to their owners, so anon has no use for them.
revoke select on public.friendships, public.battle_history from anon;
-- authenticated: profiles insert/update own (no DELETE policy exists), battle_teams upsert, friendships full,
-- battle_history insert (old extension versions only; see docs/ROLLOUT.md phase 2) and read own.
revoke delete on public.profiles, public.battle_teams from authenticated;
revoke update, delete on public.battle_history from authenticated;
