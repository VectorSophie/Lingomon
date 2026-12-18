# Supabase (Lingomon backend)

The production schema is not kept in this repository. `migrations/` holds the changes made from here on.

## 20261218000000_resolve_battle_rpc.sql

Moves battle rating updates to the server:

- `public.resolve_battle(p_won, p_opponent_id, p_player_power, p_enemy_power)` (SECURITY DEFINER, callable by
  `authenticated` only). The caller is `auth.uid()`. It locks both profile rows, applies the rating formula battle.js
  used before (placement games, bot 2..4, player 6..8, opponent 5..10, JavaScript rounding), updates both rows in one
  transaction, logs the result in `public.battle_results`, and returns the stored values.
  It refuses: no session, a battle against yourself, an unknown opponent, missing/negative inputs, a second result
  within 2 seconds, more than 120 results per hour.
- A trigger stops `anon`/`authenticated` from changing `profiles.rating/wins/losses` directly (new profiles start at
  1000/0/0). Other profile columns stay writable by their owner.
- A restrictive RLS policy limits client UPDATEs on `profiles` to the caller's own row. If RLS was off, it is turned on
  with policies matching what the extension uses (read all, insert/update own).

The battle runs in the browser, so the server cannot check who really won; it limits a cheating client to bounded
changes of its own result.

Assumed shape (from profile.js/battle.js): `profiles(id uuid = auth.users.id, rating int, wins int, losses int, ...)`.
Check it against the real table before applying.

### Rollout order

1. Apply the migration (Supabase dashboard SQL editor or `supabase db push`).
2. Publish the extension version that calls `resolve_battle`.

Between 1 and 2, the old extension's direct rating writes are refused (battles still play and are recorded in history,
but ratings do not change) until users receive the update. The other order leaves the hole open until the migration
is applied, and the new extension's rating updates fail until then.

## Tests (local only)

`tests/run-db-tests.sh` (paths from the repository root) creates throwaway databases on a local PostgreSQL, loads `supabase/tests/supabase_stub.sql` (a minimal
stand-in for Supabase's `auth` schema and roles), applies the migrations twice (idempotency), and runs
`supabase/tests/resolve_battle.test.sql`, once for a `profiles` table without RLS and once with typical policies.
`tests/battle-rpc.test.mjs` (Node 18+) checks the extension's call path with a mocked client and, when the test
database exists, compares `resolve_battle` with the previous client formula on 7,344 cases.

```sh
PGHOST=/path/to/socket PGPORT=5432 PGUSER=postgres tests/run-db-tests.sh
PGHOST=/path/to/socket PGPORT=5432 PGUSER=postgres node --test tests/battle-rpc.test.mjs
```

Never run the stub or the test scripts against the real project.
