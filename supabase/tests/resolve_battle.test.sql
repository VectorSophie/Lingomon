-- TEST ONLY. Security and behaviour checks for 20261218000000_resolve_battle_rpc.sql.
-- Run with tests/run-db-tests.sh (applies supabase_stub.sql, the migrations, then this file). Any failure raises.
\set ON_ERROR_STOP on
\set QUIET on

-- helpers (owned by the test superuser)
create or replace function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FAILED: %', what; end if;
  raise notice 'ok - %', what;
end $$;

-- runs `stmt` and checks that it fails with `state`
create or replace function pg_temp.expect_error(stmt text, state text, what text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAILED: % (no error)', what;
exception when others then
  if sqlstate like 'P0001' and sqlerrm like 'FAILED:%' then raise; end if;
  if sqlstate <> state then raise exception 'FAILED: % (got % %)', what, sqlstate, sqlerrm; end if;
  raise notice 'ok - % (%)', what, sqlstate;
end $$;

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'a@example.test'),
  ('00000000-0000-0000-0000-00000000000b', 'b@example.test'),
  ('00000000-0000-0000-0000-00000000000c', 'c@example.test');

-- A creates their profile the way profile.js does; a forged rating is reset to the defaults.
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
insert into public.profiles (id, username, avatar_id, rating, wins, losses, total_words)
  values ('00000000-0000-0000-0000-00000000000a', 'Trainer 0000', 1, 999999, 50, 0, 0);
reset role;
select pg_temp.check((select rating = 1000 and wins = 0 and losses = 0 from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000a'), 'client insert starts at 1000/0/0');

-- B and C as existing players (set up by the superuser)
insert into public.profiles (id, username, rating, wins, losses, total_words) values
  ('00000000-0000-0000-0000-00000000000b', 'Bee', 1200, 10, 4, 30),
  ('00000000-0000-0000-0000-00000000000c', 'Cee', 1000, 3, 3, 5);
update public.profiles set wins = 6, losses = 2, rating = 1100 where id = '00000000-0000-0000-0000-00000000000a';

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);

-- direct writes to rating columns are rejected (own row) or affect nothing (other rows)
select pg_temp.expect_error($$update public.profiles set rating = 5000 where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'client cannot change own rating');
select pg_temp.expect_error($$update public.profiles set wins = wins + 1 where id = '00000000-0000-0000-0000-00000000000a'$$,
                            '42501', 'client cannot change own wins');
update public.profiles set rating = 0, losses = 999 where id = '00000000-0000-0000-0000-00000000000b';
-- other client-written columns still work (profile.js: username, cosmetics, total_words, backup)
update public.profiles set username = 'Ay', title = 'Champ', avatar_seed = 's', featured_badge = 'b', total_words = 42,
                           data = '{"wordDex": {"hello": {}}}' where id = '00000000-0000-0000-0000-00000000000a';
update public.profiles set username = 'pwned' where id = '00000000-0000-0000-0000-00000000000b';
reset role;
select pg_temp.check((select rating = 1200 and losses = 4 and username = 'Bee' from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000b'), 'client cannot update another player''s row');
select pg_temp.check((select username = 'Ay' and total_words = 42 and data ? 'wordDex' and rating = 1100 from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000a'), 'own non-rating columns stay writable');

-- the RPC: A (1100, 6-2) beats B (1200, 10-4)
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
create temp table r1 as select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b') as r;
reset role;
-- caller: diff 1200-1100 -> round(1.0)=1 -> 8 (clamp 6..8); opponent: diff 1108-1200 -> round(-0.92)=-1 -> 6 (5..10)
select pg_temp.check((select (r->>'rating')::int = 1108 and (r->>'change')::int = 8 and (r->>'wins')::int = 7
                             and (r->>'losses')::int = 2 and (r->>'opponent_rating')::int = 1194
                             and (r->>'opponent_change')::int = -6 and not (r->>'placement')::boolean from r1),
                     'resolve_battle returns the battle.js values');
select pg_temp.check((select rating = 1108 and wins = 7 and losses = 2 from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000a')
                 and (select rating = 1194 and wins = 10 and losses = 5 from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000b'), 'both rows updated');
select pg_temp.check((select count(*) = 1 from public.battle_results where user_id = '00000000-0000-0000-0000-00000000000a'),
                     'result logged');

-- immediate replay is refused, and nothing changes
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b')$$,
                            'LM429', 'replay within 2 s is refused');
reset role;
select pg_temp.check((select rating = 1108 from public.profiles where id = '00000000-0000-0000-0000-00000000000a'),
                     'refused replay changed nothing');
delete from public.battle_results;

-- invalid input
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000a')$$,
                            '22023', 'cannot battle yourself');
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-0000000000ff')$$,
                            'P0002', 'unknown opponent');
select pg_temp.expect_error($$select public.resolve_battle(null, '00000000-0000-0000-0000-00000000000b')$$,
                            '22023', 'missing result');
select pg_temp.expect_error($$select public.resolve_battle(true)$$, '22023', 'bot battle without powers');
select pg_temp.expect_error($$select public.resolve_battle(true, null, -1, 10)$$, '22023', 'negative power');

-- no session -> refused (the caller always comes from auth.uid(), there is no user-id parameter)
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b')$$,
                            '28000', 'unauthenticated call refused');
reset role;

-- anon cannot call it at all
set role anon;
select pg_temp.expect_error($$select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b')$$,
                            '42501', 'anon has no EXECUTE');
select pg_temp.expect_error($$select public.lingomon_js_round(1.5)$$, '42501', 'helper not callable by clients');
reset role;

-- clients cannot write the audit log
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.expect_error($$insert into public.battle_results (user_id, is_bot, won, placement, rating_before, rating_after)
                              values ('00000000-0000-0000-0000-00000000000a', true, true, false, 0, 0)$$,
                            '42501', 'battle_results not writable by clients');

-- bot battle: only the caller changes; formula 3 + round((enemy-user)/300) clamped to 2..4
create temp table r2 as select public.resolve_battle(false, null, 500, 800) as r;
reset role;
select pg_temp.check((select (r->>'change')::int = -4 and (r->>'rating')::int = 1104 and r->'opponent_rating' = 'null'::jsonb from r2),
                     'bot battle loss: -4 (3 + round(300/300))');
select pg_temp.check((select rating = 1194 and wins = 10 and losses = 5 from public.profiles
                       where id = '00000000-0000-0000-0000-00000000000b'), 'bot battle leaves other players alone');
delete from public.battle_results;

-- hourly cap
insert into public.battle_results (user_id, is_bot, won, placement, rating_before, rating_after, created_at)
  select '00000000-0000-0000-0000-00000000000c', true, true, false, 0, 0, now() - interval '10 minutes'
  from generate_series(1, 120);
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
select pg_temp.expect_error($$select public.resolve_battle(true, null, 100, 100)$$, 'LM429', 'hourly cap of 120');
reset role;
delete from public.battle_results;

-- JS Math.round semantics at .5 ties: C at 1050 vs B at 1000 -> diff -50 -> Math.round(-0.5) = 0 (SQL round() would give -1)
update public.profiles set rating = 1050, wins = 10, losses = 10 where id = '00000000-0000-0000-0000-00000000000c';
update public.profiles set rating = 1000 where id = '00000000-0000-0000-0000-00000000000b';
set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', false);
create temp table r3 as select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b') as r;
reset role;
select pg_temp.check((select (r->>'change')::int = 7 and (r->>'rating')::int = 1057 and (r->>'opponent_change')::int = -8 from r3),
                     'tie rounding matches Math.round (7 + 0 = 7; opponent 7 + round(0.57) = 8)');

-- concurrent resolution: two sessions resolving against each other serialise on the row locks (see run-db-tests.sh)
\echo 'ALL SQL CHECKS PASSED'
