-- Lingomon: resolve battles server-side; stop clients writing ratings directly.
--
-- Before this migration battle.js updated `profiles.rating/wins/losses` itself, for the caller AND for the opponent,
-- with values it computed. Any signed-in user could therefore set any player's rating.
--
-- After it:
--   * public.resolve_battle(...) (SECURITY DEFINER) derives the caller from auth.uid(), locks both profile rows,
--     computes the rating change with the same formula battle.js used, updates both rows in one transaction, records
--     the result in public.battle_results and returns the new values.
--   * A trigger rejects changes to rating/wins/losses made directly by the `anon`/`authenticated` roles, and forces
--     new client-created profiles to start at rating 1000, 0 wins, 0 losses (the values profile.js already sends).
--   * A restrictive RLS policy limits client UPDATEs on profiles to the caller's own row. Other profile columns
--     (username, title, avatar_seed, featured_badge, total_words, data backup) stay writable by their owner.
--
-- Schema assumptions (the production schema is not in this repository; inferred from profile.js / battle.js):
--   public.profiles(id uuid = auth.users.id, rating int, wins int, losses int, ...other columns untouched).
--   Columns may be NULL; NULLs are treated exactly as battle.js treated them.
-- The migration is idempotent (CREATE OR REPLACE / IF NOT EXISTS / DROP ... IF EXISTS).
-- If RLS was disabled on profiles, it is enabled with policies that keep the access the extension uses today
-- (read all profiles; insert/update own row). If RLS was already enabled, existing policies are left as they are.
--
-- What this cannot do: the battle itself is simulated in the client, so the server cannot verify who won. It bounds
-- what a dishonest client can do: only its own result, rating changes limited to the formula's range, an opponent
-- that exists, at most one result per 2 seconds and 120 per hour per player.

-- 1. Audit log, also used for the rate limit ------------------------------------------------------------------------
create table if not exists public.battle_results (
  id                     bigint generated always as identity primary key,
  user_id                uuid        not null,
  opponent_id            uuid,
  is_bot                 boolean     not null,
  won                    boolean     not null,
  placement              boolean     not null,
  rating_before          integer     not null,
  rating_after           integer     not null,
  opponent_rating_before integer,
  opponent_rating_after  integer,
  created_at             timestamptz not null default now()
);
create index if not exists battle_results_user_created_idx on public.battle_results (user_id, created_at desc);

alter table public.battle_results enable row level security;
drop policy if exists battle_results_select_own on public.battle_results;
create policy battle_results_select_own on public.battle_results
  for select to authenticated using (user_id = (select auth.uid()));
revoke all on public.battle_results from anon, authenticated;
grant select on public.battle_results to authenticated;

-- 2. Rating columns are server-owned --------------------------------------------------------------------------------
create or replace function public.lingomon_guard_profile_stats()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- Only direct client writes are restricted. resolve_battle() runs as its (privileged) owner, and the dashboard /
  -- service_role keep full access.
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.rating := 1000;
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

-- 3. Clients may only update their own profile row ------------------------------------------------------------------
do $$
begin
  if not (select relrowsecurity from pg_class where oid = 'public.profiles'::regclass) then
    alter table public.profiles enable row level security;
    -- Keep what the extension relies on today (leaderboard/matchmaking reads, own profile create/update).
    create policy profiles_select_all on public.profiles
      for select to anon, authenticated using (true);
    create policy profiles_insert_own on public.profiles
      for insert to authenticated with check (id = (select auth.uid()));
    create policy profiles_update_own on public.profiles
      for update to authenticated using (id = (select auth.uid())) with check (id = (select auth.uid()));
  end if;
end;
$$;

drop policy if exists profiles_update_only_own_row on public.profiles;
create policy profiles_update_only_own_row on public.profiles
  as restrictive
  for update to anon, authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- 4. The battle RPC -------------------------------------------------------------------------------------------------
-- JavaScript's Math.round (ties toward +infinity), so results match battle.js exactly.
create or replace function public.lingomon_js_round(x numeric)
returns integer
language sql
immutable
set search_path = ''
as $$ select floor(x + 0.5)::integer $$;

-- p_won:          did the caller win?
-- p_opponent_id:  the opponent's profile id for a player battle; NULL for a bot battle.
-- p_player_power, p_enemy_power: bot battles only; the team powers battle.js uses for the bot formula.
--                 They come from the client (the bot is generated client-side); the result is clamped to 2..4.
create or replace function public.resolve_battle(
  p_won            boolean,
  p_opponent_id    uuid    default null,
  p_player_power   integer default null,
  p_enemy_power    integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid           uuid := auth.uid();
  v_is_bot        boolean := p_opponent_id is null;
  v_me            record;
  v_opp           record;
  v_wins          integer;
  v_losses        integer;
  v_rating        integer;
  v_enemy_rating  integer;
  v_enemy_power   integer;
  v_delta         integer;
  v_change        integer;
  v_new           integer;
  v_placement     boolean;
  v_my_for_opp    integer;
  v_opp_delta     integer;
  v_opp_change    integer;
  v_opp_new       integer;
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

  -- Lock both rows in id order, so two players resolving against each other cannot deadlock.
  perform 1 from public.profiles
   where id = v_uid or id = p_opponent_id
   order by id
   for update;

  select id, rating, wins, losses into v_me from public.profiles where id = v_uid;
  if not found then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  if not v_is_bot then
    select id, rating, wins, losses into v_opp from public.profiles where id = p_opponent_id;
    if not found then
      raise exception 'opponent not found' using errcode = 'P0002';
    end if;
  end if;

  -- Replay / flood guard (checked after the lock, so concurrent calls by one player are serialised).
  if exists (select 1 from public.battle_results
              where user_id = v_uid and created_at > now() - interval '2 seconds') then
    raise exception 'battle already resolved; try again shortly' using errcode = 'LM429';
  end if;
  if (select count(*) from public.battle_results
       where user_id = v_uid and created_at > now() - interval '1 hour') >= 120 then
    raise exception 'too many battles this hour' using errcode = 'LM429';
  end if;

  -- Caller: same steps as BattleSystem.endBattle / calculateRatingChange in battle.js.
  -- incremented before the formula; the other counter is left as stored (battle.js wrote it back unchanged)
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
    v_enemy_rating := coalesce(nullif(v_opp.rating, 0), 1000);                               -- `rating || 1000`
    v_delta := least(8, greatest(6, 7 + public.lingomon_js_round((v_enemy_rating - v_rating) / 100.0)));
  end if;

  v_change := case when p_won then v_delta else -v_delta end;
  v_new := greatest(0, v_rating + v_change);

  update public.profiles set rating = v_new, wins = v_wins, losses = v_losses where id = v_uid;

  -- Opponent: battle.js used the caller's NEW rating (`|| 1000`) and the opponent's rating (`|| 1000`) for the
  -- difference, clamped the change to 5..10, and applied it to the opponent's stored rating (`|| 0`).
  if not v_is_bot then
    v_enemy_rating := coalesce(nullif(v_opp.rating, 0), 1000);
    v_my_for_opp := coalesce(nullif(v_new, 0), 1000);
    v_opp_delta := least(10, greatest(5, 7 + public.lingomon_js_round((v_my_for_opp - v_enemy_rating) / 100.0)));
    v_opp_change := case when p_won then -v_opp_delta else v_opp_delta end;
    v_opp_new := greatest(0, coalesce(v_opp.rating, 0) + v_opp_change);

    update public.profiles
       set rating = v_opp_new,
           wins   = case when p_won then wins else coalesce(wins, 0) + 1 end,
           losses = case when p_won then coalesce(losses, 0) + 1 else losses end
     where id = p_opponent_id;
  end if;

  insert into public.battle_results
    (user_id, opponent_id, is_bot, won, placement, rating_before, rating_after,
     opponent_rating_before, opponent_rating_after)
  values
    (v_uid, p_opponent_id, v_is_bot, p_won, v_placement, v_rating, v_new,
     case when v_is_bot then null else coalesce(v_opp.rating, 0) end, v_opp_new);

  return jsonb_build_object(
    'rating', v_new,
    'wins', v_wins,
    'losses', v_losses,
    'change', v_change,
    'placement', v_placement,
    'opponent_rating', v_opp_new,
    'opponent_change', v_opp_change
  );
end;
$$;

revoke all on function public.resolve_battle(boolean, uuid, integer, integer) from public, anon;
grant execute on function public.resolve_battle(boolean, uuid, integer, integer) to authenticated;
revoke all on function public.lingomon_js_round(numeric) from public, anon, authenticated;
revoke all on function public.lingomon_guard_profile_stats() from public, anon, authenticated;
