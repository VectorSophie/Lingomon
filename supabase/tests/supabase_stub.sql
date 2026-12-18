-- TEST ONLY. A minimal stand-in for the parts of a Supabase project that the Lingomon migrations rely on, so they can
-- be applied to a throwaway local PostgreSQL. Never run this against a real Supabase project.
--
-- psql -v legacy=open  : profiles without RLS (anyone with the anon key could write any row)
-- psql -v legacy=rls   : profiles with RLS and typical "read all / write own" policies
\if :{?legacy}
\else
  \set legacy open
\endif

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;

create schema if not exists auth;
create table if not exists auth.users (id uuid primary key, email text);

-- Same definition as Supabase's auth.uid(): the JWT `sub` claim that PostgREST puts in a request GUC.
create or replace function auth.uid() returns uuid language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
  )::uuid
$$;
grant usage on schema auth to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;

-- Tables as the extension uses them (profile.js / battle.js); extra production columns do not matter here.
create table if not exists public.profiles (
  id             uuid primary key references auth.users (id) on delete cascade,
  username       text,
  avatar_id      integer,
  avatar_seed    text,
  title          text,
  featured_badge text,
  rating         integer,
  wins           integer,
  losses         integer,
  total_words    integer,
  data           jsonb,
  created_at     timestamptz default now()
);
create table if not exists public.battle_history (
  id              bigint generated always as identity primary key,
  user_id         uuid,
  opponent_id     uuid,
  opponent_name   text,
  opponent_avatar text,
  result          text,
  rating_change   integer,
  player_team     jsonb,
  opponent_team   jsonb,
  created_at      timestamptz default now()
);

-- Supabase's default grants on the public schema.
grant usage on schema public to anon, authenticated, service_role;
grant all on all tables in schema public to anon, authenticated, service_role;
grant all on all sequences in schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;

select set_config('lingomon.legacy', :'legacy', false);
do $$ begin
  if current_setting('lingomon.legacy') = 'rls' then
    alter table public.profiles enable row level security;
    create policy legacy_select on public.profiles for select using (true);
    create policy legacy_insert on public.profiles for insert with check (id = auth.uid());
    create policy legacy_update on public.profiles for update using (id = auth.uid());
  end if;
end $$;
