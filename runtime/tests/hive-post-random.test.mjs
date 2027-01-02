// Hosts and the relay crash, lines break and receipts are lost, at random: every question ends, its
// end is told once, and nothing is done twice. A note that wakes does so once, or whoever sent it is told
// that it may not have been read. RUNS=500 tries more.
import assert from 'node:assert/strict';
import { appendFileSync, chmodSync, cpSync, mkdirSync, rmSync } from 'node:fs';
import { mkdtemp } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Node } from '../agent-host/lib/hive/node.js';
import { clockAt, join2, pause, shown, until } from './fixtures/hive-hosts.mjs';
import { stage } from './fixtures/room-stage.mjs';

// Nothing stops root from writing.
const CAN_FILL = process.platform !== 'win32' && process.getuid?.() !== 0;
const MINUTE = 60_000, RUNS = Number(process.env.RUNS) || 10;
const OVER = ['answered', 'interrupted', 'failed'];
/** The same numbers again for the same seed. */
const dice = seed => () => { seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0; return seed / 2 ** 32; };

async function run(t, seed, sums) {
  const random = dice(seed * 7919), pick = n => Math.floor(random() * n), done = [], told = [], woken = [], clock = clockAt();
  let phone = new Node('phone'), runs = 0, asked = 0, noted = 0, there, lost = false;
  const start = async (name, dataRoot) => {
    let gone = false;
    const host = await stage(t, [name === 'home' ? 'claude' : 'codex'], async ({ text }) => {
      if (name === 'home') return 'PASS';
      // The one that crashed has no process any more to go on in.
      if (gone) return new Promise(() => {});
      const jobs = text.match(/job-\d+/g) ?? [];
      done.push(...jobs);
      for (let n = pick(6); n > 0; n--) await pause(1);
      return jobs.length > 0 ? `did ${jobs[0]}` : 'noted';
    }, dataRoot, `${name}-${seed}-${++runs}`, { clock, run: runs });
    if (lost && name === 'desk') host.forgotten.add(there);
    const send = host.node.send.bind(host.node);
    host.node.send = (to, body) => (body.posted && random() < 0.3 ? undefined : send(to, body));
    host.cut = join2(phone, host.node);
    return Object.assign(host, { name, end() {
      gone = true;
      // What its conversations had read by then.
      const heard = [...host.sessions.values()].flatMap(each => each.heard);
      if (name === 'home') told.push(...heard); else woken.push(...heard.flatMap(text => text.match(/wake-\d+/g) ?? []));
      host.cut(); host.peers.post.dispose(); host.rooms.others.dispose(); } });
  };
  const hosts = [await start('home'), await start('desk')], desk = hosts[1].rooms.self;
  const linked = () => hosts[0].rooms.others.supports(desk, 'post') && hosts[0].rooms.others.agents().length > 0;
  await until(linked);
  const key = await hosts[0].open('claude');
  // Notes go to one conversation, which each start of its host has to open again.
  there = await hosts[1].open('codex');
  for (let step = 0; step < 30; step++) {
    const at = pick(2), what = random();
    if (what < 0.5) {
      const [home] = hosts;
      if (home.sessions.has(key) && !home.sessions.get(key).busy && linked()) {
        if (random() < 0.4) {
          await home.peers.call(key, 'send', { to: `${there}@${desk}`, message: `wake-${noted + 1}`, expect_reply: false, wake: true });
          noted += 1;
        } else {
          await home.peers.call(key, 'send', { to: `codex@${desk}`, message: `job-${asked + 1}` });
          asked += 1;
        }
        home.peers.ended(key); home.peers.rested(key);
      }
    } else if (what < 0.55 && CAN_FILL) {
      // The disk takes nothing for a while. What came meanwhile is written before anything else happens to the host.
      const host = hosts[at], file = join(host.dataRoot, 'hive', 'post.jsonl');
      if (host.peers.post.kept) {
        mkdirSync(`${file}.new`); appendFileSync(file, ''); chmodSync(file, 0o400);
        for (let n = pick(20); n > 0; n--) await pause(1);
        chmodSync(file, 0o600); rmSync(`${file}.new`, { recursive: true });
        await clock.by(MINUTE);
        sums.full = (sums.full ?? 0) + 1;
      }
    } else if (what < 0.65) { hosts[at].cut(); hosts[at].cut = join2(phone, hosts[at].node); }
    else if (what < 0.8) {
      // Gone at once: what is on its disk now is what there is, and it does not go on while that is copied.
      const old = hosts[at], copy = await mkdtemp(join(tmpdir(), 'hive-post-'));
      cpSync(old.dataRoot, copy, { recursive: true });
      old.end();
      // Its conversation may be gone from the disk too: then nothing can be read there any more.
      if (at === 1 && random() < 0.15) lost = true;
      hosts[at] = await start(old.name, copy);
      if (at === 0 && !hosts[0].sessions.has(key)) await hosts[0].peers.rouse(key, '/work', { ctx: { spent: 0 }, text: 'up again' });
      sums.crashes += 1;
    } else if (what < 0.85) {
      for (const host of hosts) host.cut();
      phone = new Node('phone');
      for (const host of hosts) host.cut = join2(phone, host.node);
    } else await clock.by(3 * MINUTE);
    for (let n = pick(5); n > 0; n--) await pause(1);
  }
  await until(linked);
  const asks = () => shown(hosts[0]).filter(({ kind }) => kind === 'ask'), open = () => asks().filter(({ state, reply }) => !OVER.includes(state) || reply === 'stored');
  for (let n = 0; n < 60 && open().length > 0; n++) { await clock.by(3 * MINUTE); await pause(5); }
  for (const host of hosts) await host.settle();
  assert.deepEqual(open(), [], `seed ${seed}`);
  const waking = () => shown(hosts[0]).filter(({ kind, wake, state }) => kind === 'note' && wake && !['taken', ...OVER].includes(state));
  for (let n = 0; n < 60 && waking().length > 0; n++) { await clock.by(3 * MINUTE); await pause(5); }
  for (const host of hosts) await host.settle();
  assert.deepEqual(waking(), [], `seed ${seed}`);
  // What became of a note comes with the next thing its sender does.
  hosts[0].peers.wake(key, { ctx: { spent: 0 }, text: 'anything new?' });
  await until(() => shown(hosts[0]).every(({ kind, wake, state }) => kind !== 'note' || wake || state === 'taken'), `what seed ${seed} has to tell`);
  await hosts[0].settle();
  for (const host of hosts) host.end();
  for (let n = 1; n <= noted; n++) {
    const times = woken.filter(note => note === `wake-${n}`).length, warned = told.join('\n').split(`It began: "wake-${n}"`).length - 1;
    assert(times <= 1, `seed ${seed}: note ${n} woke it ${times} times`);
    assert(times === 1 || warned === 1, `seed ${seed}: note ${n} is lost, and its sender was told ${warned} times`);
    assert(warned <= 1, `seed ${seed}: note ${n}: told ${warned} times`);
    sums[times ? warned ? 'wokenAndWarned' : 'woken' : 'warned'] = (sums[times ? warned ? 'wokenAndWarned' : 'woken' : 'warned'] ?? 0) + 1;
  }
  for (let n = 1; n <= asked; n++) {
    const times = done.filter(job => job === `job-${n}`).length, row = asks().find(({ ask }) => ask === `a${n}`);
    const ends = told.filter(text => new RegExp(`(answered|answer|without answering|before it could answer) (to )?a${n}\\b`).test(text)).length;
    assert(times <= 1, `seed ${seed}: job ${n} was done ${times} times`);
    assert.equal(ends, 1, `seed ${seed}: the end of a${n} was told ${ends} times: ${JSON.stringify(row)}\n${told.join('\n--\n')}`);
    if (row.state === 'answered') assert.equal(times, 1, `seed ${seed}: job ${n}`);
    sums[row.state] = (sums[row.state] ?? 0) + 1;
  }
}

test('at random: every question ends, its end is told once, and nothing is done twice', async t => {
  const sums = { crashes: 0 };
  for (let seed = 1; seed <= RUNS; seed++) await run(t, seed, sums);
  t.diagnostic(JSON.stringify(sums));
  assert(sums.answered > 0 && sums.woken > 0);
  if (RUNS >= 50) assert(sums.warned > 0, 'some could not be brought');
});
