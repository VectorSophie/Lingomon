-- TEST ONLY. Run by tests/run-db-tests.sh after prod_schema.sql, seed.sql and the migration. Any failure raises.
\set ON_ERROR_STOP on
\set QUIET on
\set A '''00000000-0000-0000-0000-00000000000a'''
\set B '''00000000-0000-0000-0000-00000000000b'''
\set C '''00000000-0000-0000-0000-00000000000c'''

create or replace function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;
-- runs stmt (as the current role) and checks it fails with sqlstate `state`
create or replace function pg_temp.expect_error(stmt text, state text, what text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAILED: % (no error)', what;
exception when others then
  if sqlstate = 'P0001' and sqlerrm like 'FAILED:%' then raise; end if;
  if sqlstate <> state then raise exception 'FAILED: % (got % %)', what, sqlstate, sqlerrm; end if;
  raise notice 'ok - % (%)', what, sqlstate;
end $$;
-- runs stmt and returns the number of rows it affected
create or replace function pg_temp.affected(stmt text) returns bigint language plpgsql as $$
declare n bigint; begin execute stmt; get diagnostics n = row_count; return n; end $$;
create or replace function pg_temp.as_user(uid text) returns void language sql as $$
  select set_config('request.jwt.claim.sub', coalesce(uid, ''), false); $$;
create temp table seed_backup as select data from public.profile_backups where user_id = :A;

-- ===== grants ======================================================================================================
select pg_temp.check((select count(*) = 0 from information_schema.role_table_grants
                       where table_schema = 'public' and grantee in ('anon', 'authenticated')
                         and privilege_type in ('TRUNCATE', 'TRIGGER', 'REFERENCES')),
                     'no TRUNCATE/TRIGGER/REFERENCES for anon/authenticated');
select pg_temp.check((select string_agg(table_name || ':' || privilege_type, ',' order by table_name, privilege_type)
                        from information_schema.role_table_grants
                       where table_schema = 'public' and grantee = 'anon') = 'battle_teams:SELECT,profiles:SELECT',
                     'anon: SELECT on profiles and battle_teams only');
select pg_temp.check((select string_agg(table_name || ':' || privilege_type, ',' order by table_name, privilege_type)
                        from information_schema.role_table_grants
                       where table_schema = 'public' and grantee = 'authenticated') =
                     'battle_history:INSERT,battle_history:SELECT,battle_results:SELECT,battle_teams:INSERT,battle_teams:SELECT,'
                     'battle_teams:UPDATE,friendships:DELETE,friendships:INSERT,friendships:SELECT,friendships:UPDATE,'
                     'profile_backups:INSERT,profile_backups:SELECT,profile_backups:UPDATE,profiles:INSERT,profiles:SELECT,profiles:UPDATE',
                     'authenticated: only what the extension uses');

-- ===== anon (public key, no session) ===============================================================================
set role anon;
select pg_temp.as_user(null);
select pg_temp.check((select count(*) = 2 from public.profiles), 'anon can still read public profiles (display)');
select pg_temp.check((select count(*) = 2 from public.battle_teams), 'anon can still read battle teams');
select pg_temp.check((select bool_and(data = '{}'::jsonb) from public.profiles), 'profiles.data no longer exposes backups');
select pg_temp.expect_error('select * from public.profile_backups', '42501', 'anon cannot read backups');
select pg_temp.expect_error('select * from public.friendships', '42501', 'anon cannot read friendships');
select pg_temp.expect_error('select * from public.battle_history', '42501', 'anon cannot read battle history');
select pg_temp.expect_error($$update public.profiles set username = 'x'$$, '42501', 'anon cannot update profiles');
select pg_temp.expect_error($$insert into public.battle_teams (user_id) values ('00000000-0000-0000-0000-00000000000c')$$,
                            '42501', 'anon cannot insert teams');
select pg_temp.expect_error('delete from public.friendships', '42501', 'anon cannot delete friendships');
select pg_temp.expect_error('truncate public.profiles', '42501', 'anon cannot truncate');
select pg_temp.expect_error($$select public.resolve_battle(true, null, 1, 1)$$, '42501', 'anon cannot call resolve_battle');
select pg_temp.expect_error($$select public.lingomon_js_round(1.5)$$, '42501', 'helpers not callable by clients');
reset role;

-- ===== another signed-in user (B) vs A's private backup ============================================================
set role authenticated;
select pg_temp.as_user(:B);
select pg_temp.check((select count(*) = 0 from public.profile_backups where user_id = :A), 'B cannot read A''s backup');
select pg_temp.check((select count(*) = 1 from public.profile_backups), 'B sees only its own backup');
select pg_temp.check(pg_temp.affected($$update public.profile_backups set data = '{}' where user_id = '00000000-0000-0000-0000-00000000000a'$$) = 0,
                     'B cannot overwrite A''s backup');
select pg_temp.expect_error($$insert into public.profile_backups (user_id, data) values ('00000000-0000-0000-0000-00000000000a', '{"x":1}')$$,
                            '42501', 'B cannot create a backup for A');
select pg_temp.check(pg_temp.affected($$update public.profiles set data = '{"wordDex":{"x":{}}}' where id = '00000000-0000-0000-0000-00000000000a'$$) = 0,
                     'B cannot write A''s backup through profiles.data');
select pg_temp.expect_error('delete from public.profile_backups', '42501', 'backups not deletable by clients');
select pg_temp.expect_error('truncate public.battle_history', '42501', 'authenticated cannot truncate');
select pg_temp.check((select count(*) = 0 from public.battle_history where user_id = :A), 'B cannot read A''s battle history');
reset role;
select pg_temp.check((select data -> 'wordDex' ? 'serendipity' from public.profile_backups where user_id = :A), 'A''s backup intact');

-- ===== owner (A) ===================================================================================================
set role authenticated;
select pg_temp.as_user(:A);
select pg_temp.check((select data #>> '{wordDex,serendipity,domains,1}' = 'mail.example.com' from public.profile_backups),
                     'owner reads own backup');
insert into public.profile_backups (user_id, data, updated_at) values (:A, '{"wordDex": {"new": {}}}', now())
  on conflict (user_id) do update set data = excluded.data, updated_at = excluded.updated_at;
select pg_temp.check((select data = '{"wordDex": {"new": {}}}' from public.profile_backups), 'owner upserts own backup (new extension)');

-- rating manipulation
select pg_temp.expect_error($$update public.profiles set rating = 5000 where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'cannot set own rating');
select pg_temp.expect_error($$update public.profiles set wins = wins + 1 where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'cannot set own wins');
select pg_temp.expect_error($$update public.profiles set losses = 0, username = 'x' where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'cannot reset own losses');
select pg_temp.check(pg_temp.affected($$update public.profiles set rating = 0 where id = '00000000-0000-0000-0000-00000000000b'$$) = 0,
                     'cannot touch another player''s rating');
select pg_temp.expect_error($$delete from public.profiles where id = '00000000-0000-0000-0000-00000000000a'$$, '42501',
                            'cannot delete profiles');
insert into public.battle_history (user_id, result, rating_change) values (:A, 'win', 500);
select pg_temp.check((select rating_change = 0 from public.battle_history order by id desc limit 1),
                     'self-inserted history cannot claim a rating change');
select pg_temp.expect_error($$update public.battle_history set rating_change = 9 where user_id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'history not updatable');
reset role;
select pg_temp.check((select rating = 1100 and wins = 6 and losses = 2 from public.profiles where id = :A)
                 and (select rating = 1200 and wins = 10 and losses = 4 from public.profiles where id = :B),
                     'ratings unchanged by the attempts');
delete from public.battle_history where rating_change = 0 and opponent_name is null;
update public.profile_backups b set data = p.data from (select data from pg_temp.seed_backup) p where b.user_id = :A;

-- ===== old extension (1.8.2) queries, as PostgREST runs them ========================================================
-- profile.js getProfile / new-profile insert (user C signs in for the first time; forged stats are reset)
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.check((select count(*) = 0 from public.profiles where id = :C), 'old: getProfile select * (not found)');
insert into public.profiles (id, username, avatar_id, rating, wins, losses, total_words)
  values (:C, 'Trainer 0000', 1, 1000, 0, 0, 0);
insert into public.profiles (id, username) values (:C, 'dup') on conflict do nothing;
reset role;
select pg_temp.check((select rating = 1000 and wins = 0 and losses = 0 and data = '{}' and title = 'Rookie Trainer'
                        from public.profiles where id = :C), 'old: new profile insert works');
set role authenticated;
select pg_temp.as_user(:A);
select pg_temp.check((select username = 'Ay' and data = '{}'::jsonb from (select * from public.profiles where id = :A) p),
                     'old: select * on own profile still works (data is {})');
update public.profiles set total_words = 4 where id = :A;
update public.profiles set username = 'Ay2' where id = :A;
update public.profiles set title = 'Champ', avatar_seed = 'seed-a2', featured_badge = 'b' where id = :A;
-- backupDataToCloud: update profiles set data -> redirected to the private table
update public.profiles set data = '{"wordDex": {"old-client": {"domains": ["x.example"]}}, "badges": []}' where id = :A;
select pg_temp.check((select data = '{}'::jsonb from public.profiles where id = :A), 'old: backup write leaves profiles.data empty');
select pg_temp.check((select data -> 'wordDex' ? 'old-client' from public.profile_backups where user_id = :A),
                     'old: backup write lands in profile_backups');
update public.profiles set data = '{}' where id = :A;
select pg_temp.check((select data -> 'wordDex' ? 'old-client' from public.profile_backups where user_id = :A),
                     'old: an empty backup write does not wipe the stored backup');
-- restoreDataFromCloud: select data -> {} (old clients restore nothing; documented)
select pg_temp.check((select data = '{}'::jsonb from public.profiles where id = :A), 'old: restore reads {}');
-- old battle end: own stats update is refused, opponent update matches no row, history insert works with 0
select pg_temp.expect_error($$update public.profiles set wins = 7, losses = 2, rating = 1108 where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'old: own rating write refused');
select pg_temp.check(pg_temp.affected($$update public.profiles set rating = 1194, losses = 5 where id = '00000000-0000-0000-0000-00000000000b'$$) = 0,
                     'old: opponent rating write matches no row (as before the migration)');
insert into public.battle_history (user_id, opponent_id, opponent_name, opponent_avatar, result, rating_change, player_team, opponent_team)
  values (:A, :B, 'Bee', :B, 'win', 8, '[{"word":"matrix","rarity":"epic"}]', '[{"word":"chaos","rarity":"epic"}]');
select pg_temp.check((select rating_change = 0 from public.battle_history where user_id = :A order by id desc limit 1),
                     'old: history insert works, rating change recorded as 0');
-- friends (profile.js)
select pg_temp.check((select count(*) = 1 from public.friendships where user_id = :A or friend_id = :A), 'old: friend list');
select pg_temp.check((select count(*) = 2 from public.profiles where id in (:A, :B)), 'old: friend profiles by id list');
select pg_temp.check((select count(*) = 1 from (select id from public.profiles where username = 'Bee' limit 1) s), 'old: find by username');
insert into public.friendships (user_id, friend_id, status) values (:A, :C, 'pending');
reset role;
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.check(pg_temp.affected($$update public.friendships set status = 'accepted' where user_id = '00000000-0000-0000-0000-00000000000a' and friend_id = '00000000-0000-0000-0000-00000000000c'$$) = 1,
                     'old: accept friend request');
select pg_temp.check(pg_temp.affected($$delete from public.friendships where user_id = '00000000-0000-0000-0000-00000000000a' and friend_id = '00000000-0000-0000-0000-00000000000c'$$) = 1,
                     'old: remove friend');
-- teams (profile.js saveTeam upsert / fetchTeam; battle.js matchmaking and friend battle)
insert into public.battle_teams (user_id, team_data, team_power, updated_at)
  values (:C, '[{"word":"run","rarity":"common"}]', 100, now())
  on conflict (user_id) do update set team_data = excluded.team_data, team_power = excluded.team_power, updated_at = excluded.updated_at;
insert into public.battle_teams (user_id, team_data, team_power, updated_at)
  values (:C, '[{"word":"run","rarity":"common"}]', 110, now())
  on conflict (user_id) do update set team_data = excluded.team_data, team_power = excluded.team_power, updated_at = excluded.updated_at;
select pg_temp.check((select team_power = 110 from public.battle_teams where user_id = :C), 'old: team upsert (insert + update)');
select pg_temp.check((select count(*) = 2 from (select * from public.battle_teams where user_id <> :C and team_power >= 0
                                                 and team_power <= 1000 limit 5) s), 'old: matchmaking reads other teams');
select pg_temp.check((select username = 'Bee' from public.profiles where id = :B), 'old: opponent profile lookup');
select pg_temp.check((select count(*) = 0 from public.battle_history where user_id = :A), 'history is owner-only');
reset role;
delete from public.battle_teams where user_id = :C;

-- ===== resolve_battle (new extension) ==============================================================================
delete from public.battle_results;
update public.profiles set rating = 1100, wins = 6, losses = 2 where id = :A;
set role authenticated;
select pg_temp.as_user(:A);
create temp table r1 as select public.resolve_battle(true, :B, null, null, 'ignored', 'ignored',
  '[{"word":"vector","rarity":"rare","power":99},{"word":"code","rarity":"common"}]', '[{"word":"chaos","rarity":"epic"}]') as r;
reset role;
-- diff 1200-1100 -> 7 + round(1.0) = 8 (clamp 6..8)
select pg_temp.check((select r = '{"rating":1108,"wins":7,"losses":2,"change":8,"placement":false}'::jsonb from r1),
                     'player win: returns the battle.js values');
select pg_temp.check((select rating = 1108 and wins = 7 and losses = 2 from public.profiles where id = :A), 'caller row updated');
select pg_temp.check((select rating = 1200 and wins = 10 and losses = 4 from public.profiles where id = :B),
                     'opponent row unchanged (production behaviour)');
select pg_temp.check((select opponent_id = :B and opponent_name = 'Bee' and opponent_avatar = :B and result = 'win'
                             and rating_change = 8
                             and player_team = '[{"word":"vector","rarity":"rare"},{"word":"code","rarity":"common"}]'
                             and opponent_team = '[{"word":"chaos","rarity":"epic"}]'
                        from public.battle_history where user_id = :A order by id desc limit 1),
                     'history row written by the server with the server''s change');
set role authenticated;
select pg_temp.as_user(:A);
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b')$$, 'LM429', 'replay within 2 s refused');
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000a')$$, '22023', 'cannot battle yourself');
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-0000000000ff')$$, 'P0002', 'unknown opponent');
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000c')$$, 'P0002',
                            'opponent without a battle team');
select pg_temp.expect_error($$select public.resolve_battle(null, '00000000-0000-0000-0000-00000000000b')$$, '22023', 'missing result');
select pg_temp.expect_error($$select public.resolve_battle(true)$$, '22023', 'bot battle without powers');
select pg_temp.expect_error($$select public.resolve_battle(true, null, -1, 10)$$, '22023', 'negative power');
select pg_temp.as_user(null);
select pg_temp.expect_error($$select public.resolve_battle(true, null, 1, 1)$$, '28000', 'no session refused');
select pg_temp.as_user('00000000-0000-0000-0000-00000000000d');
select pg_temp.expect_error($$select public.resolve_battle(true, null, 1, 1)$$, 'P0002', 'auth user without profile refused');
reset role;
select pg_temp.check((select rating = 1108 from public.profiles where id = :A), 'refused calls changed nothing');
delete from public.battle_results;

-- bot battle: 3 + round((800-500)/300) = 4
set role authenticated;
select pg_temp.as_user(:A);
create temp table r2 as select public.resolve_battle(false, null, 500, 800, '', null,
  (select jsonb_agg(jsonb_build_object('word', repeat('w', 100), 'rarity', 'common')) from generate_series(1, 12)), '"x"') as r;
reset role;
select pg_temp.check((select (r ->> 'change')::int = -4 and (r ->> 'rating')::int = 1104 from r2), 'bot loss: -4');
select pg_temp.check((select opponent_id is null and opponent_name = 'Wild Bot' and opponent_avatar = 'bot' and result = 'loss'
                             and jsonb_array_length(player_team) = 10 and length(player_team #>> '{0,word}') = 64
                             and opponent_team = '[]'
                        from public.battle_history where user_id = :A order by id desc limit 1),
                     'bot history: defaults, team list bounded to 10 entries / 64 chars');
delete from public.battle_results;

-- placement (first 5 games): +250 for a human win
update public.profiles set rating = 0, wins = 0, losses = 0 where id = :C;
insert into public.battle_teams (user_id, team_power) values (:C, 1);
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.check((select r = '{"rating":250,"wins":1,"losses":0,"change":250,"placement":true}'::jsonb
                        from (select public.resolve_battle(true, :A) r) s), 'placement win vs player: +250');
reset role;
delete from public.battle_results;

-- JS Math.round at .5: C 1050 vs B 1000 -> 7 + Math.round(-0.5) = 7 (SQL round() would give 6)
update public.profiles set rating = 1050, wins = 10, losses = 10 where id = :C;
update public.profiles set rating = 1000 where id = :B;
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.check((select (r ->> 'change')::int = 7 from (select public.resolve_battle(true, :B) r) s), 'Math.round tie semantics');
reset role;
delete from public.battle_results;

-- rate limits
insert into public.battle_results (user_id, opponent_id, is_bot, won, placement, rating_before, rating_after, created_at)
  select :C, :B, false, true, false, 0, 0, now() - interval '10 minutes' from generate_series(1, 10);
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b')$$, 'LM429',
                            '10 per opponent per hour');
select pg_temp.check((select (r ->> 'change')::int <> 0 from (select public.resolve_battle(true, :A) r) s), 'other opponents still fine');
reset role;
insert into public.battle_results (user_id, is_bot, won, placement, rating_before, rating_after, created_at)
  select :C, true, true, false, 0, 0, now() - interval '20 minutes' from generate_series(1, 120);
update public.battle_results set created_at = created_at - interval '5 seconds';
set role authenticated;
select pg_temp.as_user(:C);
select pg_temp.expect_error($$select public.resolve_battle(true, null, 1, 1)$$, 'LM429', '120 per hour');
select pg_temp.expect_error($$insert into public.battle_results (user_id, is_bot, won, placement, rating_before, rating_after)
                              values ('00000000-0000-0000-0000-00000000000c', true, true, false, 0, 0)$$, '42501',
                            'audit log not writable by clients');
select pg_temp.check((select count(*) > 0 and bool_and(user_id = :C) from public.battle_results), 'audit log readable by owner only');
reset role;

\echo 'ALL SQL CHECKS PASSED'
