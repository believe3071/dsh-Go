// A note that wakes: it starts a turn with whoever rests and wants no answer, and all of it is charged to the request it goes back to.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Node } from '../agent-host/lib/hive/node.js';
import { BUDGET, Peers } from '../agent-host/lib/agents/peers.js';
import { host, join2, pause, shown, until } from './fixtures/hive-hosts.mjs';
import { stage as stage2 } from './fixtures/room-stage.mjs';

const settle = async () => { for (let i = 0; i < 10; i++) await new Promise(resolve => setImmediate(resolve)); };
const WAKE = { expect_reply: false, wake: true };

/** Sessions moved by hand: what is handed to one starts its turn, or goes into the one it is in. */
function stage() {
  const sessions = new Map(), calls = [], log = []; let peers;
  const driver = {
    owns: key => sessions.has(key), agents: async () => [], idle: key => !sessions.get(key).busy,
    describe: key => { const s = sessions.get(key); return s && { key, label: key[0].toUpperCase(), cwd: '/work', busy: s.busy, modes: s.modes }; },
    sessions: () => [...sessions.keys()].map(driver.describe), read: async () => [], stop: async key => { log.push(`stop ${key}`); },
    deliver: async (key, id, text, images, canSubmit, mode) => {
      const s = sessions.get(key);
      if (!canSubmit()) return { accepted: false };
      calls.push({ key, id, text, mode });
      if (s.refuses) return { accepted: false, reason: 'no room' };
      if (mode === undefined) { s.busy = true; peers.started(key); }
      peers.took(key, id);
      return { accepted: true };
    },
  };
  peers = new Peers([driver], { logger: { warn() {} } });
  for (const key of ['a/1', 'b/1', 'c/1']) sessions.set(key, { busy: false, modes: ['steer', 'queue', 'interrupt'] });
  const begin = key => { sessions.get(key).busy = true; peers.started(key); peers.took(key, 'person-1'); };
  const end = async (key, outcome, text) => { if (text) peers.said(key, text); sessions.get(key).busy = false; peers.ended(key, outcome); await settle(); };
  const send = async (key, args) => { const text = await peers.call(key, 'send', args); await settle(); return text; };
  return { peers, driver, sessions, calls, log, begin, end, send, to: key => calls.filter(call => call.key === key) };
}

test('one that rests is woken, for one turn, and what it says goes back to nobody', async () => {
  const s = stage(); s.begin('a/1');
  assert.match(await s.send('a/1', { to: 'b/1', message: 'merged, go on', ...WAKE }), /^Left for B \(b\/1\); it is woken for this now\.$/);
  assert.equal(s.calls.length, 1); assert.match(s.calls[0].text, /needs no answer.*\n\nA note from A \(a\/1\):\nmerged, go on$/s);
  await s.end('a/1'); await s.end('b/1', 'completed', 'thanks');
  assert.equal(s.calls.length, 1); assert(!s.peers.expects('a/1') && !s.peers.expects('b/1'));
});

test('a plain note wakes nobody, and says so', async () => {
  const s = stage(); s.begin('a/1');
  assert.match(await s.send('a/1', { to: 'b/1', message: 'fyi', expect_reply: false }), /^Left for B \(b\/1\); this does not wake it/);
  assert.equal(s.calls.length, 0);
});

test('one at work gets it into its turn, and no turn of its own', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  assert.match(await s.send('a/1', { to: 'b/1', message: 'merged', ...WAKE }), /sees it at its next step/);
  assert.equal(s.calls[0].mode, 'steer'); await s.end('b/1'); assert.equal(s.calls.length, 1);
});

test('queued, or for one that can only queue: a turn of its own once that one is over', async () => {
  for (const modes of [['steer'], undefined]) {
    const s = stage(); s.sessions.get('b/1').modes = modes; s.begin('a/1'); s.begin('b/1');
    assert.match(await s.send('a/1', { to: 'b/1', message: 'merged', mode: modes && 'queue', ...WAKE }), /when its turn is over it starts one for this/);
    assert.equal(s.calls.length, 0); await s.end('b/1'); assert.equal(s.calls.length, 1);
  }
});

test('two that wake each other stop at the budget of the request', async () => {
  const s = stage(); let from = 'a/1', to = 'b/1', turns = 0, stopped;
  s.begin(from);
  while (!stopped && turns < 100) {
    const other = to;
    await s.send(from, { to, message: 'your turn', ...WAKE }).then(() => { turns += 1; }, error => { stopped = error; });
    await s.end(from); to = from; from = other;
  }
  assert.equal(turns, BUDGET); assert.match(stopped.message, new RegExp(`already led to ${BUDGET} .*tell the person.*without wake`, 's'));
});

test('the turn goes no further than the note allows, nor than its sender may', async () => {
  const s = stage(); s.begin('a/1');
  await s.send('a/1', { to: 'b/1', message: 'look at it', allow: 'look', ...WAKE });
  await assert.rejects(s.send('b/1', { to: 'c/1', message: 'x', allow: 'change' }), /as far as "look"/);
  await s.send('b/1', { to: 'c/1', message: 'look too', ...WAKE });
  await assert.rejects(s.send('c/1', { to: 'a/1', message: 'x', allow: 'change' }), /as far as "look"/);
});

test('notes with limits of their own: none is lifted by another', async () => {
  const s = stage(); s.sessions.get('b/1').modes = undefined; s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'ship', allow: 'publish', ...WAKE }); await s.send('a/1', { to: 'b/1', message: 'only look', allow: 'look', ...WAKE });
  await s.end('b/1'); assert.doesNotMatch(s.calls[0].text, /only look/);
  await s.end('b/1'); assert.match(s.calls[1].text, /only look/);
  await assert.rejects(s.send('b/1', { to: 'c/1', message: 'x', allow: 'change' }), /as far as "look"/);
});

test('one the person stopped is woken like for an ask', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1'); await s.end('b/1', 'stopped');
  await s.send('a/1', { to: 'b/1', message: 'merged', ...WAKE }); assert.equal(s.calls.length, 1);
});

test('refused, it waits for the session to rest and is not tried over and over', async () => {
  const s = stage(), b = s.sessions.get('b/1'); s.begin('a/1'); b.refuses = true;
  await s.send('a/1', { to: 'b/1', message: 'merged', ...WAKE }); assert.equal(s.calls.length, 1);
  b.refuses = false; s.peers.rested('b/1'); await settle(); assert.equal(s.calls.length, 2);
});

test('refused together with an ask: the ask ends, and it gets its turn', async () => {
  const s = stage(), b = s.sessions.get('b/1'); b.modes = undefined; s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'well?' }); await s.send('a/1', { to: 'b/1', message: 'merged', ...WAKE });
  b.refuses = true; await s.end('b/1');
  assert.match(await s.peers.call('a/1', 'wait'), /could not answer a1/);
  b.refuses = false; s.peers.rested('b/1'); await settle(); assert.match(s.calls.at(-1).text, /merged/);
});

test('waking is no way around the rules of an interrupt', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  await assert.rejects(s.send('a/1', { to: 'b/1', message: 'x', mode: 'interrupt', ...WAKE }), /interrupt needs quote/);
});

test('an older host would not wake it: nothing is sent, and the sender hears what to do', async () => {
  const s = stage(), sent = []; let knows = false;
  s.peers.rooms = { heard() {}, look() {}, ended() {}, rested() {}, member() {}, news() {}, self: 'here' };
  s.peers.others = { owns: key => key.includes('@'), describe: key => ({ key, label: 'B' }), supports: (host, what) => what !== 'wakes' || knows, nameOf: () => 'Old', nodeOf: () => 'n', reaches: () => true, requestId: id => id, note: item => sent.push(item), agents: () => [], sessions: () => [] };
  s.begin('a/1');
  await assert.rejects(s.send('a/1', { to: 'b/1@old', message: 'merged', ...WAKE }), /Old .*updated.*would not be woken.*nothing was sent.*ask/is);
  assert.equal(sent.length, 0);
  assert.match(await s.send('a/1', { to: 'b/1@old', message: 'fyi', expect_reply: false }), /does not wake it/);
  knows = true; await s.send('a/1', { to: 'b/1@old', message: 'merged', ...WAKE });
  assert.equal(sent[1].wake, true); assert(sent[1].lent > 0 && sent[1].lent < BUDGET / 2);
});

test('conversations that did not come back after a restart are listed with the reason', async () => {
  const s = stage(); s.begin('a/1');
  assert.doesNotMatch(await s.peers.call('a/1', 'peers'), /did not come back/);
  s.driver.lapsed = () => [{ key: 'd/9', label: 'D', why: 'its program\nis closed' }, { key: 'b/1', label: 'B', why: 'it is open again' }];
  const list = await s.peers.call('a/1', 'peers');
  assert.match(list, /did not come back after a restart.*\n- d\/9: D, its program is closed$/m); assert.doesNotMatch(list, /it is open again/);
});

// ── kept, and between hosts ──────────────────────────────────────────────────

const quiet = async () => 'PASS';
const times = (at, pattern) => at.heard().filter(text => pattern.test(text)).length;
async function pair(t, desk = quiet) {
  const s = { phone: new Node('phone'), home: await host(t, 'claude', quiet), desk: await host(t, 'codex', desk) };
  s.home.link(s.phone); s.desk.link(s.phone); await s.home.knows(s.desk); await s.desk.knows(s.home);
  s.key = await s.home.start();
  return s;
}

test('on another host it is woken too, with a part of the budget', async t => {
  const limits = [], s = await pair(t, async ({ call }) => { for (let n = 0; ; n++) { try { await call('send', { to: 'nobody/1', message: 'x' }); } catch (error) { limits.push(error.message); return 'ok'; } } });
  const target = await s.desk.start();
  await s.home.peers.call(s.key, 'send', { to: `${target}@${s.desk.self}`, message: 'merged', ...WAKE });
  await until(() => times(s.desk, /merged/), 'the note'); await pause(50);
  assert.equal(times(s.desk, /merged/), 1); assert.equal(s.home.heard().length, 0);
});

test('not delivered after the other host had it: the sender hears which note that was', async t => {
  const phone = new Node('phone'), home = await stage2(t, ['claude'], quiet, undefined, 'home', {}), desk = await stage2(t, ['codex'], quiet, undefined, 'desk', {});
  join2(phone, home.node); join2(phone, desk.node);
  await until(() => home.rooms.others.supports(desk.rooms.self, 'post'), 'the line');
  const key = await home.open('claude'); desk.forgotten.add('codex/9');
  home.peers.started(key);
  await home.peers.call(key, 'send', { to: `codex/9@${desk.rooms.self}`, message: 'merged, go on', ...WAKE });
  await until(() => shown(home).some(({ state }) => state === 'failed'), 'the end');
  home.peers.ended(key); home.peers.wake(key, { ctx: { spent: 0 }, text: 'anything new?' }); await home.settle();
  assert.match(home.sessions.get(key).heard.at(-1), /Your note to .* was not delivered: there is no codex\/9 .* It began: "merged, go on"/);
});

test('two on different hosts that wake each other come to an end', async t => {
  const refused = [], back = async ({ text, call }) => {
    const [, to] = /A note from .*? \((\S+@\S+)\)/.exec(text);
    await call('send', { to, message: 'and back', ...WAKE }).catch(error => refused.push(error.message)); return 'ok';
  };
  const s = await pair(t, back); s.home.play = back;
  await s.home.peers.call(s.key, 'send', { to: `${await s.desk.start()}@${s.desk.self}`, message: 'merged', ...WAKE });
  s.home.peers.ended(s.key); s.home.peers.rested(s.key);
  await until(() => refused.length > 0, 'the end'); await pause(50);
  assert.match(refused[0], /already led to/); assert(s.home.heard().length + s.desk.heard().length < BUDGET);
});

test('out of reach and both started again: woken once, when it can be', async t => {
  const s = await pair(t), target = await s.desk.start(), self = s.desk.self;
  s.desk.cut(); await until(() => !s.home.rooms.others.reaches(self));
  assert.match(await s.home.peers.call(s.key, 'send', { to: `${target}@${self}`, message: 'merged', ...WAKE }), /woken for this once its device can be reached/);
  const home = await s.home.crash(), desk = await s.desk.crash(); home.link(s.phone); desk.link(s.phone);
  await until(() => times(desk, /merged/), 'the note'); await pause(100);
  assert.equal(times(desk, /merged/), 1);
});

test('a host that restarts before it was read opens the session again and wakes it once', async t => {
  const s = await host(t, 'codex', quiet), a = await s.start(), b = await s.start();
  s.peers.started(a); s.refuses = 'not now';
  await s.peers.call(a, 'send', { to: b, message: 'merged', allow: 'look', ...WAKE });
  await s.peers.call(a, 'send', { to: b, message: 'only so you know', expect_reply: false });
  const limits = [];
  const again = await s.crash({ play: async ({ key, call }) => { await call('send', { to: a, message: 'x', allow: 'change' }).catch(error => limits.push([key, error.message])); return 'ok'; } });
  await until(() => times(again, /merged/), 'the note'); await pause(100);
  assert.equal(times(again, /merged/), 1);
  assert.equal(limits.length, 1); assert.equal(limits[0][0], b); assert.match(limits[0][1], /as far as "look"/);
  const third = await again.crash(); await pause(200); assert.equal(times(third, /merged/), 1);
});

test('plain notes alone open nothing after a restart', async t => {
  const s = await host(t, 'codex', quiet), a = await s.start(), b = await s.start();
  s.peers.started(a); await s.peers.call(a, 'send', { to: b, message: 'only so you know', expect_reply: false });
  const again = await s.crash(); await pause(200);
  assert.equal(times(again, /only so/), 0); assert.equal(again.hub.liveSessions().length, 0);
});

test('what it asked in a turn it was woken for survives a restart, with its limit', async t => {
  let b, c; const limits = [];
  const play = async ({ key, text, call }) => {
    if (key === b && /A note/.test(text)) { await call('send', { to: c, message: 'sub question' }); return 'asked'; }
    if (key === b) { await call('send', { to: c, message: 'x', allow: 'change' }).catch(error => limits.push(error.message)); return 'done'; }
    return 'sub answer';
  };
  const s = await host(t, 'codex', async turn => (turn.key === c ? new Promise(() => {}) : play(turn)));
  const a = await s.start(); b = await s.start(); c = await s.start();
  s.peers.started(c); s.peers.took(c, 'person'); // at something of its own, and can take nothing in yet
  s.peers.started(a); await s.peers.call(a, 'send', { to: b, message: 'merged', allow: 'look', mode: 'queue', ...WAKE });
  await until(() => times(s, /merged/)); await pause(50);
  const again = await s.crash({ play });
  await until(() => limits.length > 0, 'the answer to come back');
  assert.match(limits[0], /as far as "look"/); assert.equal(times(again, /merged/), 1);
});
