#!/usr/bin/env bash
# Applies the Supabase migrations to a THROWAWAY local PostgreSQL database and runs the SQL checks.
# Needs a local server you can reach as a superuser (PGHOST/PGPORT/PGUSER). Never point this at a real project:
# it creates the test stub (fake auth schema, roles, tables) first.
#   PGHOST=/path/to/socket PGPORT=54329 PGUSER=postgres tests/run-db-tests.sh
set -euo pipefail
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning"
cd "$(dirname "$0")/.."
for legacy in open rls; do
  db="lingomon_test_${legacy}"
  dropdb --if-exists "$db" && createdb "$db"
  psql -X -q -v ON_ERROR_STOP=1 -v legacy="$legacy" -d "$db" -f supabase/tests/supabase_stub.sql >/dev/null
  for m in supabase/migrations/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -d "$db" -f "$m" >/dev/null; done
  # migrations must be re-runnable
  for m in supabase/migrations/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -d "$db" -f "$m" >/dev/null; done
  echo "== legacy profiles setup: $legacy"
  PGOPTIONS="-c client_min_messages=notice" psql -X -v ON_ERROR_STOP=1 -d "$db" -f supabase/tests/resolve_battle.test.sql 2>&1 | sed -n 's/^psql:[^ ]* NOTICE:  /  /p; /ALL SQL CHECKS/p'
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "FAILED ($legacy)"; exit 1; }

  # Concurrency: A resolves "A beat B" in a transaction that stays open for 2 s; meanwhile B resolves "B beat A".
  # B must wait for A's row locks (no lost update, no deadlock) and then apply its result on top.
  psql -X -q -v ON_ERROR_STOP=1 -d "$db" >/dev/null <<'SQL'
delete from public.battle_results;
update public.profiles set rating = 1000, wins = 10, losses = 10
 where id in ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b');
SQL
  as_user() { printf "set role authenticated; select set_config('request.jwt.claim.sub', '%s', false);\n" "$1"; }
  { as_user 00000000-0000-0000-0000-00000000000a
    echo "begin; select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000b'); select pg_sleep(2); commit;"
  } | psql -X -q -v ON_ERROR_STOP=1 -d "$db" >/dev/null &
  first=$!
  sleep 0.5
  start=$(date +%s.%N)
  { as_user 00000000-0000-0000-0000-00000000000b
    echo "select public.resolve_battle(true, '00000000-0000-0000-0000-00000000000a');"
  } | psql -X -q -v ON_ERROR_STOP=1 -d "$db" >/dev/null
  waited=$(echo "$(date +%s.%N) - $start" | bc)
  wait "$first"
  got=$(psql -X -At -d "$db" -c "select string_agg(rating||'/'||wins||'/'||losses, ' ' order by id) from public.profiles
         where id in ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b')")
  # A: 1000 +7 (11/10) then loses to B: diff 993-1007 -> 7+round(-0.14)=7 -> -7 => 1000, 11/11.
  # B: 1000 -7 (opp change for A's win: 7+round((1007-1000)/100)=7) = 993, 10/11; then wins: 7+round((1007-993)/100)=7 -> 1000, 11/11
  # A's side of B's win: 7+round((1000-1007)/100)=7 -> 1007-7 = 1000.
  if [ "$got" = "1000/11/11 1000/11/11" ] && [ "$(echo "$waited > 1" | bc)" = 1 ]; then
    echo "  ok - concurrent opposite results serialise on row locks (second call waited ${waited%????}s; final $got)"
  else
    echo "FAILED concurrency ($legacy): got '$got', waited $waited s"; exit 1
  fi
done
