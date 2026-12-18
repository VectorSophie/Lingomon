#!/usr/bin/env bash
# Tests the Supabase migration on THROWAWAY local PostgreSQL databases that reproduce the production schema
# (supabase/tests/prod_schema.sql). Needs a local server reachable as a superuser (PGHOST/PGPORT/PGUSER) that may
# create the roles postgres/anon/authenticated/service_role. Never point this at a real project.
#   PGHOST=/path/to/socket PGPORT=54391 PGUSER=supabase_admin tests/run-db-tests.sh
set -euo pipefail
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning"
cd "$(dirname "$0")/.."
MIG=supabase/migrations/20261219000000_lingomon_security.sql
RB=supabase/rollback/20261219000000_lingomon_security.sql
q()  { psql -X -q -v ON_ERROR_STOP=1 -d "$db" "$@"; }
qa() { psql -X -q -At -v ON_ERROR_STOP=1 -d "$db" "$@"; }
fresh() { db=$1; dropdb --if-exists "$db"; createdb "$db"
  q -f supabase/tests/prod_schema.sql >/dev/null; q -f supabase/tests/seed.sql >/dev/null; }
# Migrations run as `postgres`, the (non-superuser) owner role Supabase's SQL editor uses.
migrate() { psql -X -q -1 -v ON_ERROR_STOP=1 -U postgres -d "$db" -f "$1" >/dev/null; }
# Content of every table, private backups folded back into profiles.data, as one checksum per table.
data_sums() {
  local data='p.data'
  [ "$(qa -c "select to_regclass('public.profile_backups') is not null")" = t ] && \
    data='coalesce((select b.data from public.profile_backups b where b.user_id = p.id), p.data)'
  qa <<SQL
select 'profiles', md5(string_agg(row(p.id, p.username, p.avatar_id, p.rating, p.wins, p.losses, p.total_words, p.updated_at,
         p.title, p.avatar_seed, p.featured_badge, $data)::text, '|' order by p.id))
  from public.profiles p
union all select 'battle_teams', md5(string_agg(t::text, '|' order by user_id)) from public.battle_teams t
union all select 'friendships', md5(string_agg(f::text, '|' order by id)) from public.friendships f
union all select 'battle_history', md5(string_agg(h::text, '|' order by id)) from public.battle_history h
union all select 'auth.users', md5(string_agg(u::text, '|' order by id)) from auth.users u;
SQL
}
# Exact table content (profiles.data as stored) plus the security-relevant catalog: grants, policies, triggers, functions.
state() { data_sums; qa <<'SQL'
select 'profiles.data', md5(string_agg(coalesce(data::text, 'NULL'), '|' order by id)) from public.profiles;
select 'grant', grantee, table_name, privilege_type from information_schema.role_table_grants
 where table_schema = 'public' and grantee in ('anon', 'authenticated', 'service_role') order by 2, 3, 4;
select 'policy', tablename, policyname, permissive, roles::text, cmd, qual, with_check from pg_policies
 where schemaname = 'public' order by 2, 3;
select 'rls', relname, relrowsecurity, relforcerowsecurity from pg_class
 where relnamespace = 'public'::regnamespace and relkind = 'r' order by 2;
select 'trigger', tgrelid::regclass, tgname from pg_trigger where not tgisinternal order by 2, 3;
select 'function', p.oid::regprocedure from pg_proc p where pronamespace = 'public'::regnamespace order by 2;
SQL
}

echo "== migration on the production reproduction"
fresh lingomon_test
before=$(data_sums)
migrate "$MIG"
after1=$(data_sums)
migrate "$MIG"   # must be re-runnable
after2=$(data_sums)
[ "$before" = "$after1" ] && [ "$before" = "$after2" ] || { echo "FAILED: data changed"; diff <(echo "$before") <(echo "$after1"); exit 1; }
echo "  ok - all rows preserved, backups moved intact (checksums of 5 tables equal before/after, also after a re-run)"
[ "$(qa -c "select count(*) from public.profile_backups")" = 2 ] && \
  [ "$(qa -c "select count(*) from public.profiles where data <> '{}'")" = 0 ] && echo "  ok - 2 backups moved, profiles.data emptied"

PGOPTIONS="-c client_min_messages=notice" psql -X -v ON_ERROR_STOP=1 -d "$db" -f supabase/tests/security.test.sql 2>&1 \
  | sed -n 's/^psql:[^ ]* NOTICE:  /  /p; /ALL SQL CHECKS/p; /ERROR/p'
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "FAILED (security.test.sql)"; exit 1; }

echo "== concurrency"
as_user() { printf "set role authenticated; select set_config('request.jwt.claim.sub', '%s', false);\n" "$1"; }
A=00000000-0000-0000-0000-00000000000a B=00000000-0000-0000-0000-00000000000b
q -c "delete from public.battle_results; update public.profiles set rating = 1000, wins = 10, losses = 10 where id in ('$A', '$B')"
# A resolves "A beat B" and keeps its transaction open for 2 s; B meanwhile resolves "B beat A".
{ as_user $A; echo "begin; select public.resolve_battle(true, '$B'); select pg_sleep(2); commit;"; } | q >/dev/null &
first=$!; sleep 0.5; start=$(date +%s.%N)
{ as_user $B; echo "select public.resolve_battle(true, '$A');"; } | q >/dev/null
waited=$(echo "$(date +%s.%N) - $start" | bc); wait $first
got=$(qa -c "select string_agg(rating||'/'||wins||'/'||losses, ' ' order by id) from public.profiles where id in ('$A', '$B')")
# each side: 7 + round(0) = +7 on its own row
if [ "$got" = "1007/11/10 1007/11/10" ] && [ "$(echo "$waited > 1" | bc)" = 1 ]; then
  echo "  ok - opposite results serialise on the row locks (second call waited ${waited%?????}s, final $got)"
else echo "FAILED: got '$got', waited $waited"; exit 1; fi

# Same player submits twice at once: exactly one result counts.
q -c "delete from public.battle_results"; tmp=$(mktemp -d)
for i in 1 2; do { as_user $A; echo "begin; select public.resolve_battle(true, null, 100, 100); select pg_sleep(0.5); commit;"; } \
  | psql -X -q -d "$db" >/dev/null 2>"$tmp/$i.err" & done; wait
n=$(qa -c "select count(*) from public.battle_results"); refused=$(cat "$tmp"/*.err | grep -c "battle already resolved" || true); rm -rf "$tmp"
[ "$n" = 1 ] && [ "$refused" = 1 ] && echo "  ok - double submit: one applied, one refused (LM429)" || { echo "FAILED double submit ($n, $refused)"; exit 1; }

# Stress: 12 players, 4 waves of everyone battling a random other player at once, each call holding its locks.
q >/dev/null <<'SQL'
delete from public.battle_results;
insert into auth.users (id) select ('00000000-0000-0000-0000-0000000001' || lpad(to_hex(g), 2, '0'))::uuid from generate_series(1, 12) g;
insert into public.profiles (id, rating, wins, losses)
  select ('00000000-0000-0000-0000-0000000001' || lpad(to_hex(g), 2, '0'))::uuid, 900 + g * 17, 5 + g, 6 from generate_series(1, 12) g;
insert into public.battle_teams (user_id, team_power) select id, 100 from public.profiles where id::text like '%00000001__';
create table public.stress_start as select id, rating from public.profiles where id::text like '%00000001__';
SQL
uid() { printf '00000000-0000-0000-0000-0000000001%02x' "$1"; }
errs=$(mktemp)
for wave in 1 2 3 4; do
  for i in $(seq 1 12); do
    j=$(( (i + wave * 5 + RANDOM % 6) % 12 + 1 )); [ "$j" = "$i" ] && j=$(( i % 12 + 1 ))
    { as_user "$(uid $i)"; echo "begin; select public.resolve_battle($([ $((RANDOM % 2)) = 0 ] && echo true || echo false), '$(uid $j)');"
      echo "select pg_sleep(0.0$((RANDOM % 9))); commit;"; } | psql -X -q -d "$db" >/dev/null 2>>"$errs" &
  done; wait; sleep 2.1
done
deadlocks=$(grep -c 40P01 "$errs" || true); other=$(grep -c ERROR "$errs" || true); rm -f "$errs"
chain=$(qa <<'SQL'
-- every result starts from the previous result's rating (no lost update), and the last one is what is stored
with r as (select *, lag(rating_after) over (partition by user_id order by id) prev from public.battle_results)
select (select count(*) from r where prev is not null and prev <> rating_before)
     + (select count(*) from public.stress_start s join public.profiles p using (id)
         where p.rating <> coalesce((select rating_after from public.battle_results b where b.user_id = s.id order by id desc limit 1), s.rating)
            or s.rating <> coalesce((select rating_before from public.battle_results b where b.user_id = s.id order by id limit 1), s.rating)),
       (select count(*) from public.battle_results);
SQL
)
q -c "drop table public.stress_start" >/dev/null
if [ "$deadlocks" = 0 ] && [ "$other" = 0 ] && [ "${chain%%|*}" = 0 ]; then
  echo "  ok - 48 concurrent battles: ${chain##*|} applied, 0 deadlocks, 0 errors, rating chains consistent"
else echo "FAILED stress: deadlocks=$deadlocks errors=$other chain=$chain"; exit 1; fi

echo "== rollback"
fresh lingomon_test_rb
s0=$(state)
migrate "$MIG"
[ "$(state)" != "$s0" ] || { echo "FAILED: migration changed nothing?"; exit 1; }
migrate "$RB"
s1=$(state)
if [ "$s0" = "$s1" ]; then echo "  ok - rollback restores data (incl. profiles.data), grants, policies, RLS, triggers, functions exactly"
else echo "FAILED rollback"; diff <(echo "$s0") <(echo "$s1"); exit 1; fi
migrate "$RB"; echo "  ok - rollback is re-runnable"
migrate "$MIG"; [ "$(data_sums)" = "$(echo "$s0" | head -5)" ] && echo "  ok - migrate -> rollback -> migrate keeps all data"
echo "ALL DB TESTS PASSED"
