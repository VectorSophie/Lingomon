# Supabase (Lingomon backend)

The production schema is not kept in this repository. `tests/prod_schema.sql` reproduces it as inspected on
2026-12-19 (tables, RLS policies, grants); `migrations/` holds the changes made from here on, `rollback/` their undo.

## 20261219000000_lingomon_security.sql

| Problem (production, 2026-12-19) | Change |
|---|---|
| `profiles.data` (cloud backup: WordDex with caught-on domains and page snippets) readable by anyone with the public anon key (`SELECT ... using (true)`) | New `profile_backups(user_id, data, updated_at)`, RLS select/insert/update own, no anon access. Existing backups are copied there and `profiles.data` is emptied. A trigger stores anything still written to `profiles.data` in `profile_backups` and keeps the column `{}` |
| Clients could set their own `rating/wins/losses` ("Users can update own profile") and claim any `rating_change` in `battle_history` | Trigger refuses client changes to those columns (new profiles start at 1000/0/0). `resolve_battle()` (SECURITY DEFINER, `authenticated` only) is the only writer: caller = `auth.uid()`, same formula as the previous battle.js, writes the `battle_history` row with the server's change. Client-inserted history rows get `rating_change = 0` |
| `anon`/`authenticated` held all 7 privileges on all tables | TRUNCATE/TRIGGER/REFERENCES revoked; anon keeps only SELECT on `profiles` and `battle_teams`; authenticated keeps what the extension uses (no DELETE on profiles/teams, no UPDATE/DELETE on history) |

Kept on purpose:
- `profiles` and `battle_teams` stay publicly readable. Matchmaking (`battle.js`) reads other players' teams by power
  range and their username/rating/avatar; friend search reads profiles by username. Nothing private is left in them.
- Only the caller's row changes. The previous battle.js also sent an update for the opponent's rating, but the
  "update own profile" policy made it a no-op in production, so opponents' ratings never changed. Changing them now
  would be new behaviour and would let anyone lower another player's rating by reporting fake wins.

`resolve_battle()` cannot verify who won: battles run in the browser. It refuses: no session, no own profile, a
battle against yourself, an opponent without a profile and battle team, a second result within 2 s, more than 120
results per hour, more than 10 per hour against the same opponent. Each call changes only the caller's rating, by
the formula's range (placement +200/+250/-20, then ±2..4 vs bots, ±6..8 vs players). Rows are locked in id order, so
concurrent calls serialise without deadlocks.

## Rollout

1. Back up (Dashboard → Database → Backups, or `pg_dump` of `public`).
2. Apply the migration as one transaction (SQL editor, or `psql -1 -f`). It is re-runnable.
3. Check: `select count(*) from profile_backups` = number of profiles that had a non-empty `data`;
   `select count(*) from profiles where data <> '{}'` = 0.
4. Publish the extension version that calls `resolve_battle` and `profile_backups` (version bump is a separate step).

Old versions (1.8.2 and earlier) after step 2:

| Feature | Old version |
|---|---|
| Profile, username, cosmetics, word count, friends, teams, matchmaking | Unchanged |
| Cloud backup | Works; stored privately |
| Restore from cloud backup (new browser) | Restores nothing (reads the empty `profiles.data`) until updated |
| Battle | Plays; rating/wins/losses no longer change (write refused); history row saved with rating change 0 |

The new version needs step 2 first; before it, its battle results and backups fail.

Phase 2, once old versions are no longer in use (not part of the migration):
```sql
drop policy "Users can insert own battle history" on public.battle_history;
revoke insert on public.battle_history from authenticated;
drop trigger lingomon_profile_data_to_backup on public.profiles;
drop function public.lingomon_profile_data_to_backup();
alter table public.profiles drop column data;
```

Rollback (phase 1 only): `rollback/20261219000000_lingomon_security.sql` (copies the latest backups back into `profiles.data`,
which makes them public again, and restores the default grants). Revert the extension with it.

## Tests (local only)

```sh
PGHOST=/path/to/socket PGPORT=5432 PGUSER=<superuser> tests/run-db-tests.sh
PGHOST=/path/to/socket PGPORT=5432 PGUSER=<superuser> node --test tests/battle-rpc.test.mjs
```

`run-db-tests.sh` builds throwaway databases from `tests/prod_schema.sql` + `tests/seed.sql` (4 auth users,
2 profiles), applies the migration as the non-superuser `postgres` owner role, and checks: data checksums before/after
(and after a re-run), `tests/security.test.sql` (anon / other user / owner access, rating manipulation, the old
extension's queries, `resolve_battle` values and refusals), concurrent calls (opposite results, double submit, 48
battles across 12 players), and that the rollback restores data, grants, policies, triggers and functions exactly.
The Node test checks the extension's call paths with a mocked client and compares `resolve_battle` with the previous
client formula on 7,344 cases. Never run these against the real project.
