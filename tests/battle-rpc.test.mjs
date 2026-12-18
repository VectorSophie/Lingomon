// Tests for the server-side battle resolution (battle.js -> supabase.rpc('resolve_battle')).
//   node --test tests/battle-rpc.test.mjs
// Part 1 needs nothing else. Part 2 (formula parity) also needs a throwaway local PostgreSQL with the migrations applied
// by tests/run-db-tests.sh (database lingomon_test) and PGHOST/PGPORT/PGUSER set; it is skipped otherwise.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import vm from 'node:vm';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const NEW_SRC = readFileSync(path.join(ROOT, 'battle.js'), 'utf8');
// The client code before this change, kept as the reference for the rating formula and the battle log.
const OLD_SRC = readFileSync(path.join(ROOT, 'tests', 'fixtures', 'battle.pre-rpc.js'), 'utf8');

// Load battle.js in a sandbox with just enough browser/extension globals for BattleSystem.endBattle().
const contexts = new Map();
function load(src, { profile, supabase }) {
  const cached = contexts.get(src);
  if (cached) {
    cached.currentUserProfile = profile;
    cached.supabaseClient = supabase;
    return cached;
  }
  const ctx = {
    console: { log() {}, warn() {}, error() {} },
    document: { getElementById: () => null, querySelector: () => null, querySelectorAll: () => [] },
    t: (k) => k,
    setTimeout, clearTimeout, URL, Math, Date, Promise,
    currentTeam: [],
    currentUserProfile: profile,
    supabaseClient: supabase,
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  vm.runInContext(`${src}\n;globalThis.__BattleSystem = BattleSystem;`, ctx);
  contexts.set(src, ctx);
  return ctx;
}

// Records every Supabase call. `rpcResult` decides what resolve_battle returns; `rows` answers profile selects.
function fakeSupabase({ rpcResult = null, rows = {} } = {}) {
  const calls = [];
  const builder = (table) => {
    const q = { table, ops: [] };
    calls.push(q);
    const self = {
      select(cols) { q.ops.push(['select', cols]); return self; },
      update(v) { q.ops.push(['update', v]); return self; },
      insert(v) { q.ops.push(['insert', v]); return Promise.resolve({ error: null }); },
      eq(col, val) { q.ops.push(['eq', col, val]); q.id = val; return self; },
      single() { return Promise.resolve({ data: rows[q.id] ? { ...rows[q.id] } : null, error: null }); },
      then(res, rej) { return Promise.resolve({ error: null }).then(res, rej); },
    };
    return self;
  };
  return {
    calls,
    from: builder,
    rpc(name, params) {
      calls.push({ rpc: name, params });
      return Promise.resolve(typeof rpcResult === 'function' ? rpcResult(params) : rpcResult);
    },
  };
}

const flush = () => new Promise((r) => setTimeout(r, 0));
const team = (words) => words.map(([word, rarity]) => ({ word, rarity }));
const P_TEAM = team([['vector', 'rare'], ['code', 'common'], ['matrix', 'epic']]);
const E_TEAM = team([['chaos', 'epic'], ['run', 'common']]);
const ME = '00000000-0000-0000-0000-00000000000a';
const OPP = '00000000-0000-0000-0000-00000000000b';

async function runBattle(src, { profile, metadata, win, supabase }) {
  const ctx = load(src, { profile, supabase });
  const b = new ctx.__BattleSystem(structuredClone(P_TEAM), structuredClone(E_TEAM), metadata);
  b.endBattle(win);
  for (let i = 0; i < 5; i++) await flush();
  return { ctx, logs: Array.from(b.logs, (l) => l.replace(/^\[[^\]]*\] /, '')), battle: b };
}

// ---------------------------------------------------------------- Part 1: client call path (mocked Supabase)

const HIST = { p_player_team: P_TEAM, p_opponent_team: E_TEAM };

test('player battle: calls resolve_battle, never writes profiles or history itself, adopts the server values', async () => {
  const profile = { id: ME, rating: 1100, wins: 6, losses: 2 };
  const server = { rating: 1108, wins: 7, losses: 2, change: 8, placement: false };
  const sb = fakeSupabase({ rpcResult: { data: server, error: null } });
  const meta = { isBot: false, enemyId: OPP, enemyRating: 1200, enemyName: 'Bee', enemySeed: 'bee' };
  const { ctx, logs } = await runBattle(NEW_SRC, { profile, metadata: meta, win: true, supabase: sb });

  const rpc = sb.calls.filter((c) => c.rpc);
  assert.equal(rpc.length, 1);
  assert.deepEqual(JSON.parse(JSON.stringify(rpc[0].params)), {
    p_won: true, p_opponent_id: OPP, p_player_power: null, p_enemy_power: null,
    p_opponent_name: null, p_opponent_avatar: null, ...HIST });
  assert.equal(sb.calls.filter((c) => c.table).length, 0, 'no direct table access');
  assert.deepEqual({ rating: ctx.currentUserProfile.rating, wins: ctx.currentUserProfile.wins, losses: ctx.currentUserProfile.losses },
                   { rating: 1108, wins: 7, losses: 2 });
  assert.ok(logs.includes('Rating: 1108 (+8)'), logs.join(' | '));
});

test('bot battle: sends the bot formula inputs and display fields, opponent id null', async () => {
  const profile = { id: ME, rating: 1100, wins: 9, losses: 9 };
  const sb = fakeSupabase({ rpcResult: () => ({ data: { rating: 1097, wins: 9, losses: 10, change: -3, placement: false }, error: null }) });
  const meta = { isBot: true, enemyPower: 120, enemyId: 'bot_0.5', enemyName: 'Wild Bot' };
  const { ctx } = await runBattle(NEW_SRC, { profile, metadata: meta, win: false, supabase: sb });
  const [{ params }] = sb.calls.filter((c) => c.rpc);
  const userPower = P_TEAM.reduce((a, u) => a + ctx.window.calculatePower(u), 0);
  assert.deepEqual(JSON.parse(JSON.stringify(params)), {
    p_won: false, p_opponent_id: null, p_player_power: userPower, p_enemy_power: 120,
    p_opponent_name: 'Wild Bot', p_opponent_avatar: 'bot_0.5', ...HIST });
  assert.equal(sb.calls.filter((c) => c.table).length, 0, 'no direct table access');
  assert.equal(ctx.currentUserProfile.rating, 1097);
});

test('server refusal: nothing is written, the profile is re-read from the server', async () => {
  const profile = { id: ME, rating: 1100, wins: 6, losses: 2 };
  const sb = fakeSupabase({ rpcResult: { data: null, error: { code: 'LM429', message: 'battle already resolved' } },
                            rows: { [ME]: { rating: 1100, wins: 6, losses: 2 } } });
  const meta = { isBot: false, enemyId: OPP, enemyRating: 1200 };
  const { ctx } = await runBattle(NEW_SRC, { profile, metadata: meta, win: true, supabase: sb });
  const tables = sb.calls.filter((c) => c.table);
  assert.equal(tables.length, 1);
  assert.equal(tables[0].table, 'profiles');
  assert.deepEqual(tables[0].ops[0], ['select', 'rating, wins, losses']);
  assert.deepEqual({ rating: ctx.currentUserProfile.rating, wins: ctx.currentUserProfile.wins }, { rating: 1100, wins: 6 });
});

test('guest / offline: no Supabase client, battle still ends normally', async () => {
  const { logs } = await runBattle(NEW_SRC, { profile: null, metadata: { isBot: true, enemyPower: 50 }, win: true, supabase: null });
  assert.deepEqual(logs, ['--- battleVictory ---']);
});

test('battle log is identical to the previous client for the same battles', async () => {
  const cases = [
    [{ id: ME, rating: 1100, wins: 6, losses: 2 }, { isBot: false, enemyId: OPP, enemyRating: 1200 }, true],
    [{ id: ME, rating: 0, wins: 1, losses: 1 }, { isBot: false, enemyId: OPP, enemyRating: 1000 }, false],
    [{ id: ME, rating: null, wins: 0, losses: 0 }, { isBot: true, enemyPower: 300 }, true],
    [{ id: ME, rating: 990, wins: 20, losses: 30 }, { isBot: true, enemyPower: 10 }, false],
  ];
  for (const [profile, meta, win] of cases) {
    const before = await runBattle(OLD_SRC, { profile: { ...profile }, metadata: { ...meta }, win, supabase: fakeSupabase({ rows: { [OPP]: { rating: 1000, wins: 0, losses: 0 } } }) });
    const after = await runBattle(NEW_SRC, { profile: { ...profile }, metadata: { ...meta }, win, supabase: fakeSupabase({ rpcResult: { data: null, error: { message: 'x' } } }) });
    assert.deepEqual(after.logs, before.logs);
  }
});

// ---------------------------------------------------------------- Part 1b: private cloud backup (profile.js)

function loadProfileJs({ profile, supabase, local }) {
  const store = { ...local };
  const ctx = {
    console: { log() {}, warn() {}, error() {} },
    document: { getElementById: () => null, querySelector: () => null, querySelectorAll: () => [], addEventListener() {} },
    chrome: { storage: { local: {
      get: (keys, cb) => cb(Object.fromEntries(keys.filter((k) => k in store).map((k) => [k, store[k]]))),
      set: (obj, cb) => { Object.assign(store, obj); cb && cb(); },
    } } },
    t: (k) => k, setTimeout, clearTimeout, Date, Promise, Math, JSON, Object, Array,
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  vm.runInContext(`${readFileSync(path.join(ROOT, 'profile.js'), 'utf8')}
    ;globalThis.__init = (p, s) => { currentUserProfile = p; supabaseClient = s; };`, ctx);
  ctx.__init(profile, supabase);
  return { ctx, store };
}
function backupSupabase(stored) {
  const calls = [];
  return {
    calls,
    from(table) {
      const q = { table, ops: [] }; calls.push(q);
      const self = {
        upsert(v) { q.ops.push(['upsert', v]); return Promise.resolve({ error: null }); },
        update(v) { q.ops.push(['update', v]); return self; },
        select(c) { q.ops.push(['select', c]); return self; },
        eq(c, v) { q.ops.push(['eq', c, v]); return self; },
        maybeSingle() { return Promise.resolve({ data: stored === undefined ? null : { data: stored }, error: null }); },
        single() { return Promise.resolve({ data: { data: {} }, error: null }); },
        then(res, rej) { return Promise.resolve({ error: null }).then(res, rej); },
      };
      return self;
    },
  };
}

test('backup goes to the owner-only profile_backups table, never to profiles', async () => {
  const sb = backupSupabase();
  const local = { wordDex: { hello: { domains: ['a.example'] } }, badges: ['x'] };
  const { ctx } = loadProfileJs({ profile: { id: ME }, supabase: sb, local });
  await ctx.backupDataToCloud();
  assert.equal(sb.calls.length, 1);
  assert.equal(sb.calls[0].table, 'profile_backups');
  const [op, row] = sb.calls[0].ops[0];
  assert.equal(op, 'upsert');
  assert.equal(row.user_id, ME);
  assert.deepEqual(JSON.parse(JSON.stringify(row.data)), local);
});

test('an empty local WordDex is never uploaded over a stored backup', async () => {
  const sb = backupSupabase();
  const { ctx } = loadProfileJs({ profile: { id: ME }, supabase: sb, local: { badges: [] } });
  await ctx.backupDataToCloud();
  await ctx.backupDataToCloud({});
  assert.equal(sb.calls.length, 0);
});

test('restore reads profile_backups for the signed-in user', async () => {
  const backup = { wordDex: { hello: {} }, streakData: { current: 3 } };
  const sb = backupSupabase(backup);
  const { ctx, store } = loadProfileJs({ profile: { id: ME }, supabase: sb, local: {} });
  await ctx.restoreDataFromCloud();
  assert.equal(sb.calls[0].table, 'profile_backups');
  assert.deepEqual(sb.calls[0].ops, [['select', 'data'], ['eq', 'user_id', ME]]);
  assert.deepEqual(JSON.parse(JSON.stringify(store)), backup);
});

test('restore without a stored backup changes nothing', async () => {
  const sb = backupSupabase(undefined);
  const { ctx, store } = loadProfileJs({ profile: { id: ME }, supabase: sb, local: {} });
  await ctx.restoreDataFromCloud();
  assert.deepEqual(JSON.parse(JSON.stringify(store)), {});
});

// ---------------------------------------------------------------- Part 2: SQL formula == previous client formula

const DB = 'lingomon_test';
function psql(sql) {
  try {
    return execFileSync('psql', ['-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', '-d', DB], { input: sql, encoding: 'utf8',
      maxBuffer: 64 << 20, stdio: ['pipe', 'pipe', 'pipe'], env: { ...process.env, PGOPTIONS: '-c client_min_messages=warning' } });
  } catch (e) {
    throw new Error(`psql failed: ${String(e.stderr || e.message).slice(0, 2000)}`);
  }
}
let dbReady = false;
try { dbReady = process.env.PGHOST && psql("select to_regprocedure('public.resolve_battle(boolean,uuid,integer,integer,text,text,jsonb,jsonb)') is not null").trim() === 't'; } catch { dbReady = false; }

test('resolve_battle matches the previous client formula on a grid of cases', { skip: !dbReady && 'no local test database (run tests/run-db-tests.sh with PGHOST set)' }, async () => {
  const myRatings = [null, 0, 5, 380, 949, 950, 1000, 1049, 1050, 1150, 1250, 2000];
  const records = [[0, 0], [2, 2], [3, 1], [4, 1], [5, 0], [10, 7], [null, 3], [3, null], [null, null]];
  const oppRatings = [null, 0, 15, 700, 950, 1000, 1050, 1250, 1500];
  const botPowers = [0, 1, 150, 160, 450, 600, 1400];
  const cases = [];
  for (const r of myRatings) for (const [w, l] of records) for (const won of [true, false]) {
    for (const o of oppRatings) for (const [ow, ol] of [[3, null], [null, 4], [2, 9]]) cases.push({ r, w, l, won, bot: false, o, ow, ol });
    for (const ep of botPowers) cases.push({ r, w, l, won, bot: true, ep });
  }

  // previous client: what it would have written to the two profile rows
  const expected = [];
  for (const c of cases) {
    const rows = { [OPP]: { rating: c.o, wins: c.ow, losses: c.ol } };
    const sb = fakeSupabase({ rows });
    const meta = c.bot ? { isBot: true, enemyPower: c.ep, enemyId: 'bot' }
                       : { isBot: false, enemyId: OPP, enemyRating: c.o || 1000 };   // as fetched at match start
    const { ctx } = await runBattle(OLD_SRC, { profile: { id: ME, rating: c.r, wins: c.w, losses: c.l }, metadata: meta, win: c.won, supabase: sb });
    const upd = (id) => sb.calls.filter((q) => q.id === id && q.ops[0][0] === 'update').map((q) => q.ops[0][1]).pop();
    c.userPower = P_TEAM.reduce((a, u) => a + ctx.window.calculatePower(u), 0);
    const me = upd(ME);
    // The old client also sent an update for the opponent's row; production RLS ("update own profile") made it a
    // no-op, and resolve_battle keeps that behaviour: the opponent's row must come out unchanged.
    expected.push({ me: [me.rating, me.wins, me.losses], opp: c.bot ? null : [c.o, c.ow, c.ol] });
  }

  // server: same starting rows, one call per case
  const q = (v) => (v === null || v === undefined ? 'null' : String(v));
  let sql = "insert into auth.users (id) values ('" + ME + "'), ('" + OPP + "') on conflict do nothing;\n" +
            "insert into public.profiles (id) values ('" + ME + "'), ('" + OPP + "') on conflict do nothing;\n" +
            "insert into public.battle_teams (user_id, team_power) values ('" + OPP + "', 1) on conflict do nothing;\n";
  for (const c of cases) {
    sql += `reset role; delete from public.battle_results;
update public.profiles set rating = ${q(c.r)}, wins = ${q(c.w)}, losses = ${q(c.l)} where id = '${ME}';
update public.profiles set rating = ${q(c.o)}, wins = ${q(c.ow)}, losses = ${q(c.ol)} where id = '${OPP}';
set role authenticated; select set_config('request.jwt.claim.sub', '${ME}', false) \\g /dev/null
select public.resolve_battle(${c.won}, ${c.bot ? 'null' : `'${OPP}'::uuid`}, ${c.bot ? c.userPower : 'null'}, ${c.bot ? c.ep : 'null'}) \\g /dev/null
reset role;
select concat(a.rating, ',', a.wins, ',', a.losses, ',', b.rating, ',', b.wins, ',', b.losses) from public.profiles a, public.profiles b where a.id = '${ME}' and b.id = '${OPP}';
`;
  }
  const out = psql(sql).trim().split('\n');
  assert.equal(out.length, cases.length);
  let mismatches = 0;
  out.forEach((line, i) => {
    const v = line.split(',').map((x) => (x === '' ? null : Number(x)));
    const got = { me: v.slice(0, 3), opp: cases[i].bot ? null : v.slice(3, 6) };
    try { assert.deepEqual(got, expected[i]); } catch (e) {
      if (mismatches++ < 5) console.error('mismatch', JSON.stringify(cases[i]), JSON.stringify(got), JSON.stringify(expected[i]));
    }
  });
  assert.equal(mismatches, 0, `${mismatches}/${cases.length} cases differ`);
  console.log(`parity: ${cases.length} cases identical`);
});
