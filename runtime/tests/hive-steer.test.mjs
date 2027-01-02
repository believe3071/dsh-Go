// What reaches an agent while it works: into the running turn, in place of what it does, or after it.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Peers } from '../agent-host/lib/agents/peers.js';
import { stage as roomStage } from './fixtures/room-stage.mjs';

const tick = () => new Promise(resolve => setImmediate(resolve));
const settle = async () => { for (let i = 0; i < 10; i++) await tick(); };
const ALL = ['steer', 'queue', 'interrupt'];

/** Sessions moved by hand. `hold` keeps what is handed over mid-turn unread until `read`. */
function stage(modes = ALL) {
  const sessions = new Map(), calls = [], heard = [], log = []; let peers;
  const add = (key, more = {}) => sessions.set(key, { busy: false, modes, ...more });
  const driver = {
    owns: key => sessions.has(key) || key.endsWith('/'), agents: async () => [], idle: key => !sessions.get(key).busy,
    describe: key => { const s = sessions.get(key); return s && { key, label: key[0].toUpperCase(), cwd: '/work', busy: s.busy, ...(s.modes ? { modes: s.modes } : {}), ...(s.doing ? { doing: s.doing } : {}) }; },
    sessions: () => [...sessions.keys()].map(driver.describe), read: async key => sessions.get(key).said ?? [],
    stop: async key => { log.push(`stop ${key}`); },
    deliver: async (key, id, text, images, canSubmit, mode) => {
      const s = sessions.get(key), call = { key, id, text, mode, canSubmit };
      if (s.slow) await s.slow;
      if (!canSubmit()) return { accepted: false, reason: 'it is not wanted any more' };
      calls.push(call);
      if (s.lost) throw new Error('line broke');
      if (s.refuses) return { accepted: false, reason: 'no room' };
      if (s.hold) return { accepted: true };
      if (mode === undefined) { s.busy = true; peers.started(key); }
      peers.took(key, id);
      return { accepted: true };
    },
  };
  peers = new Peers([driver], { logger: { warn: text => log.push(text) } });
  peers.rooms = { heard: entry => heard.push(entry), look() {}, ended() {}, rested() {}, gone() {}, refused() {}, member() {}, news() {}, waiting() {}, mine: () => [], self: 'here' };
  const posted = [];
  peers.post = { left: () => [], put() {}, given: (key, d) => posted.push(`given ${d.id}`), took: (key, d) => d.id && posted.push(`took ${d.id}`), failed: (d, unknown) => posted.push(`failed ${d.id} ${unknown}`), turned() {}, over() {}, keeps: () => false, words() {} };
  const begin = (key, id = 'person-1') => { sessions.get(key).busy = true; peers.started(key); peers.took(key, id); };
  const end = async (key, outcome, text) => { if (text) peers.said(key, text); sessions.get(key).busy = false; peers.ended(key, outcome); await settle(); };
  const send = async (key, args) => { const text = await peers.call(key, 'send', args); await settle(); return text; };
  add('a/1'); add('b/1');
  return { peers, sessions, calls, heard, log, posted, add, begin, end, send };
}

test('a busy agent gets an ask into its turn, answers it there, and keeps its own work', async () => {
  const s = stage(); s.add('c/1'); s.begin('a/1');
  await s.send('a/1', { to: 'b/1', message: 'main job' });
  s.begin('c/1');
  const said = await s.send('c/1', { to: 'b/1', message: 'quick one' });
  assert.match(said, /sees this at its next step/);
  const [main, mid] = s.calls;
  assert.equal(main.mode, undefined); assert.equal(mid.mode, 'steer');
  assert.match(mid.text, /a2 from C .*quick one.*Answer with send\(reply_to: "a2"\)/s);
  await s.end('c/1');
  await s.send('b/1', { reply_to: 'a2', message: 'here' });
  assert.match(s.calls.at(-1).text, /answered a2:\n\nhere/);
  await s.end('a/1'); await s.end('b/1', 'completed', 'main done');
  assert.match(s.calls.at(-1).text, /answered a1:\n\nmain done/);
  assert(!s.peers.expects('b/1'));
});

test('several messages are under way at once, and each ends on its own', async () => {
  const s = stage(); s.sessions.get('b/1').hold = true; s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'one' }); await s.send('a/1', { to: 'b/1', message: 'two', expect_reply: false });
  const [one, two] = s.calls;
  s.peers.took('b/1', two.id); s.peers.dropped('b/1', one.id, 'not read');
  assert.deepEqual(s.posted, [`given ${one.id}`, `given ${two.id}`, `took ${two.id}`, `failed ${one.id} false`]);
  s.sessions.get('b/1').hold = false; await s.end('b/1');
  assert.equal(s.calls.length, 3); assert.equal(s.calls[2].mode, undefined); assert.match(s.calls[2].text, /one/);
});

test('who can only be queued for gets it after its turn, and the sender is told', async () => {
  const s = stage(undefined); s.sessions.get('b/1').modes = undefined; s.begin('a/1'); s.begin('b/1');
  assert.match(await s.send('a/1', { to: 'b/1', message: 'x' }), /can only be queued for/);
  assert.equal(s.calls.length, 0);
  await s.end('b/1'); assert.equal(s.calls.length, 1);
  const q = stage(); q.begin('a/1'); q.begin('b/1');
  await q.send('a/1', { to: 'b/1', message: 'x', mode: 'queue' });
  assert.equal(q.calls.length, 0);
  await assert.rejects(q.send('a/1', { to: 'b/1', message: 'x', mode: 'now' }), /mode is one of/);
});

test('a wake without a mode is queued, one that says steer goes in', async () => {
  const s = stage(); s.begin('b/1');
  s.peers.wake('b/1', { text: 'offer', ctx: { spent: 0 } }); await settle(); assert.equal(s.calls.length, 0);
  s.peers.wake('b/1', { text: 'from the person', ctx: { spent: 0 }, mode: 'steer' }); await settle();
  assert.equal(s.calls.length, 1); assert.match(s.calls[0].text, /from the person/);
});

test('an ask left unanswered is brought up once more, then ends unanswered', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'well?' }); await s.end('a/1');
  s.sessions.get('b/1').hold = true; await s.end('b/1', 'completed', 'my own work');
  const again = s.calls.at(-1);
  assert.equal(s.calls.length, 2); assert.match(again.text, /ended without an answer.*well\?/s);
  // The person was quicker: the reminder goes into that turn, and that one forgets it as well.
  s.sessions.get('b/1').hold = false; s.begin('b/1'); s.peers.dropped('b/1', again.id); await settle();
  assert.equal(s.calls.at(-1).mode, 'steer');
  await s.end('b/1');
  assert.match(s.calls.at(-1).text, /without answering a1/);
  assert(!s.peers.expects('b/1'));
});

test('to interrupt takes a whole message of the person, and is on record', async () => {
  const s = stage(); s.sessions.get('a/1').said = [{ id: '1', who: 'asked', own: true, text: 'Stop B,\nit is on the wrong branch' }, { id: '2', who: 'asked', text: 'stop b now' }];
  s.begin('a/1'); s.begin('b/1');
  for (const quote of [undefined, 'Stop B', 'stop b now']) await assert.rejects(s.send('a/1', { to: 'b/1', message: 'x', mode: 'interrupt', quote }), /quote/);
  assert.equal(s.calls.length, 0);
  assert.match(await s.send('a/1', { to: 'b/1', message: 'wrong branch', mode: 'interrupt', quote: 'Stop B, it is on the wrong branch' }), /broken off for this/);
  assert.equal(s.calls[0].mode, 'interrupt');
  const { from, to, mode, quote } = s.heard.at(-1);
  assert.deepEqual({ from, to, mode, quote }, { from: 'a/1', to: 'b/1', mode: 'interrupt', quote: 'Stop B, it is on the wrong branch' });
  await s.send('a/1', { to: 'b/1', message: 'plain' }); assert.equal(s.heard.at(-1).mode, undefined);
});

test('an interrupted turn keeps its ask and what it asked, also when the driver ends it in between', async () => {
  for (const ends of [false, true]) {
    const s = stage(); s.add('c/1'); s.add('p/1'); s.begin('a/1');
    await s.send('a/1', { to: 'b/1', message: 'main' });
    await s.send('b/1', { to: 'c/1', message: 'part' }); await s.end('a/1');
    s.sessions.get('b/1').hold = true;
    s.peers.wake('b/1', { text: 'look here first', ctx: { spent: 0 }, mode: 'interrupt' }); await settle();
    const stop = s.calls.at(-1); assert.equal(stop.mode, 'interrupt');
    if (ends) { s.peers.ended('b/1', 'interrupted'); await settle(); s.peers.started('b/1'); }
    s.peers.took('b/1', stop.id); s.sessions.get('b/1').hold = false;
    await s.end('c/1', 'completed', 'part done');
    assert.match(await s.peers.call('b/1', 'wait'), /answered a2:\n\npart done/);
    await s.end('b/1', 'completed', 'main done');
    assert.match(s.calls.at(-1).text, /answered a1:\n\nmain done/, `ends: ${ends}`);
  }
});

test('broken off for a message that then does not come: the turn ends as failed', async () => {
  const s = stage(); s.begin('a/1'); await s.send('a/1', { to: 'b/1', message: 'main' }); await s.end('a/1');
  s.sessions.get('b/1').hold = true;
  s.peers.wake('b/1', { text: 'x', ctx: { spent: 0 }, mode: 'interrupt' }); await settle();
  s.sessions.get('b/1').busy = false; s.peers.ended('b/1', 'interrupted');
  s.peers.dropped('b/1', s.calls.at(-1).id); await settle();
  assert(s.calls.some(({ key, text }) => key === 'a/1' && /could not answer a1: it was interrupted/.test(text)));
});

for (const order of ['before', 'after']) test(`stopped by the person, it rests with what it has not read (dropped ${order} the end)`, async () => {
  const s = stage(); s.sessions.get('b/1').hold = true; s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'unread' });
  const drop = () => s.peers.dropped('b/1', s.calls[0].id, 'stopped');
  if (order === 'before') drop();
  await s.end('b/1', 'stopped');
  if (order === 'after') drop();
  await settle(); s.peers.rested('b/1'); await settle();
  assert.equal(s.calls.length, 1); assert(s.posted.includes(`failed ${s.calls[0].id} false`));
  // The person goes on: it is there again.
  s.sessions.get('b/1').hold = false; s.begin('b/1', 'person-2'); await settle();
  assert.equal(s.calls.length, 2); assert.match(s.calls[1].text, /unread/);
});

test('something new wakes one the person stopped, a note does not', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'first', mode: 'queue' }); await s.end('b/1', 'stopped');
  await s.send('a/1', { to: 'b/1', message: 'fyi', expect_reply: false }); assert.equal(s.calls.length, 0);
  await s.send('a/1', { to: 'b/1', message: 'second' });
  assert.match(s.calls[0].text, /first/);
});

test('an allow limit holds for what comes mid-turn, and widens nothing', async () => {
  const s = stage(); s.add('c/1'); s.add('d/1'); s.begin('a/1'); s.begin('c/1');
  await s.send('a/1', { to: 'b/1', message: 'main', allow: 'change' });
  await s.send('c/1', { to: 'b/1', message: 'look only', allow: 'look' });
  await assert.rejects(s.send('b/1', { to: 'd/1', message: 'x', allow: 'change' }), /as far as "look"/);
  await s.send('b/1', { reply_to: 'a2', message: 'seen' });
  await s.send('c/1', { to: 'b/1', message: 'ship it', allow: 'publish' });
  assert.match(s.calls.at(-1).text, /does not widen/);
  await assert.rejects(s.send('b/1', { to: 'd/1', message: 'x', allow: 'publish' }), /as far as "change"/);
  await s.send('b/1', { to: 'd/1', message: 'sub' });
  assert.match(s.calls.at(-1).text, /Allowed: change/);
});

test('a note that allows less than the running turn may do waits for a turn of its own', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'only look', allow: 'look', expect_reply: false });
  assert.equal(s.calls.length, 0);
});

test('an ask taken back after it was handed over does not run', async () => {
  let go; const s = stage(), b = s.sessions.get('b/1');
  b.slow = new Promise(resolve => { go = resolve; }); s.begin('a/1');
  await s.send('a/1', { to: 'b/1', message: 'never mind' }); await s.send('a/1', { cancel: 'a1' });
  go(); await settle(); assert.equal(s.calls.length, 0);
  // The driver had submitted it already: it is stopped as soon as it starts.
  b.slow = undefined; b.hold = true;
  await s.send('a/1', { to: 'b/1', message: 'again' }); await s.send('a/1', { cancel: 'a2' }); s.log.length = 0;
  b.busy = true; s.peers.took('b/1', s.calls[0].id); s.peers.started('b/1'); await settle();
  assert.deepEqual(s.log, ['stop b/1']);
  // Stopped by the host, it does not rest as if the person had stopped it.
  b.hold = false; await s.end('b/1', 'stopped');
  await s.send('a/1', { to: 'b/1', message: 'third' }); assert.match(s.calls.at(-1).text, /third/);
});

test('an ask taken back on its way into a turn leaves that turn alone', async () => {
  let go; const s = stage(), b = s.sessions.get('b/1'); s.begin('a/1'); s.begin('b/1');
  b.slow = new Promise(resolve => { go = resolve; });
  await s.send('a/1', { to: 'b/1', message: 'x' });
  assert.match(await s.send('a/1', { cancel: 'a1' }), /just been handed over/);
  go(); await settle(); assert.equal(s.calls.length, 0); assert.deepEqual(s.log.filter(line => line.startsWith('stop')), []);
});

test('nobody can tell whether it was read: it is not sent twice, and the asker hears of it', async () => {
  for (const how of ['throws', 'dropped']) {
    const s = stage(), b = s.sessions.get('b/1'); s.begin('a/1'); s.begin('b/1'); b[how === 'throws' ? 'lost' : 'hold'] = true;
    await s.send('a/1', { to: 'b/1', message: 'x' });
    if (how === 'dropped') s.peers.dropped('b/1', s.calls[0].id, 'line broke', true);
    await settle(); await s.end('b/1');
    assert.equal(s.calls.filter(({ key }) => key === 'b/1').length, 1);
    assert.match(await s.peers.call('a/1', 'wait'), /could not answer a1: line broke/);
  }
});

test('refused mid-turn it waits for the next turn, in its place', async () => {
  const s = stage(), b = s.sessions.get('b/1'); s.begin('a/1'); s.begin('b/1'); b.refuses = true;
  await s.send('a/1', { to: 'b/1', message: 'first' }); b.refuses = false;
  await s.send('a/1', { to: 'b/1', message: 'second', mode: 'queue' });
  assert.equal(s.calls.length, 1); await s.end('b/1');
  assert.match(s.calls[1].text, /first/);
});

test('a session that closes takes what was under way with it, and says so', async () => {
  const s = stage(); s.sessions.get('b/1').hold = true; s.begin('a/1'); s.begin('b/1');
  await s.send('a/1', { to: 'b/1', message: 'x' }); s.peers.gone('b/1');
  assert(s.posted.includes(`failed ${s.calls[0].id} true`));
  assert.match(await s.peers.call('a/1', 'wait'), /its session ended/);
});

test('who waits is let go for what only comes after the tool call', async () => {
  const s = stage(); s.add('c/1'); s.begin('b/1'); await s.send('b/1', { to: 'c/1', message: 'x' });
  s.sessions.get('b/1').hold = true;
  const waiting = s.peers.call('b/1', 'wait'); await settle();
  s.peers.wake('b/1', { text: 'the person', ctx: { spent: 0 }, mode: 'steer' });
  assert.match(await waiting, /A message for you comes right after this/);
  s.peers.took('b/1', s.calls.at(-1).id);
});

test('others see what one is at, since when, and how it can be reached', async () => {
  const s = stage(); s.begin('a/1'); s.begin('b/1');
  s.peers.doing('b/1', 'Bash', '{"command":"make"}', 'make'); s.sessions.get('b/1').doing = { name: 'Bash', since: Date.now() - 180_000 };
  assert.match(await s.peers.call('a/1', 'peers'), /b\/1: B, in \/work, working, now at make for 3 min, can be reached meanwhile \(steer, queue, interrupt\)/);
  const row = (await s.peers.around()).sessions.find(({ key }) => key === 'b/1');
  assert.equal(row.doing.args.command, 'make'); assert.deepEqual(row.modes, ALL);
});

test('an older host queues, and cannot be interrupted', async () => {
  const s = stage(), sent = []; let modes = false;
  s.sessions.get('a/1').said = [{ id: '1', own: true, text: 'stop it' }];
  s.peers.others = { owns: key => key.includes('@'), describe: key => ({ key, label: 'B', busy: true, modes: ALL }), supports: (host, what) => what === 'with' || modes, nameOf: () => 'Old', nodeOf: () => 'n', reaches: () => true, requestId: id => id, ask: ask => sent.push(ask), agents: () => [], sessions: () => [] };
  s.begin('a/1');
  const stop = { to: 'b/1@old', message: 'x', mode: 'interrupt', quote: 'stop it' };
  await assert.rejects(s.send('a/1', stop), /Old has to be updated before an agent on it can be interrupted/);
  assert.match(await s.send('a/1', { to: 'b/1@old', message: 'x' }), /can only be queued for/);
  modes = true; await s.send('a/1', stop);
  assert.equal(sent.at(-1).mode, 'interrupt'); assert.equal(sent.at(-1).with.quote, 'stop it');
});

test('from another host nobody interrupts without words to show for it', async () => {
  for (const [along, mode] of [[undefined, 'steer'], [{ quote: 'stop it' }, 'interrupt']]) {
    const s = stage(); s.begin('b/1');
    await s.peers.noted({ id: 'n1', from: 'x/1@far', label: 'X', to: 'b/1', note: 'hi', mode: 'interrupt', with: along }); await settle();
    assert.equal(s.calls[0].mode, mode);
  }
});

test('an ask taken while waiting holds to the limit of both as well', async () => {
  const s = stage(); s.add('c/1'); s.add('d/1'); s.begin('a/1'); s.begin('c/1');
  await s.send('a/1', { to: 'b/1', message: 'look', allow: 'look' }); await s.send('b/1', { to: 'd/1', message: 'sub' });
  const waiting = s.peers.call('b/1', 'wait');
  await s.send('c/1', { to: 'b/1', message: 'ship', allow: 'publish' });
  assert.match(await waiting, /a3 from C/);
  await assert.rejects(s.send('b/1', { to: 'd/1', message: 'x', allow: 'publish' }), /as far as "look"/);
});

test('at random: every ask ends once, none is read twice, and nobody is left hanging', async t => {
  const sums = { ended: 0, dropped: 0 };
  let seed = 7; const rand = n => { seed = (seed * 1103515245 + 12345) % 2147483648; return Math.floor(seed / 65536) % n; };
  for (let round = 0; round < 300; round++) {
    const s = stage(), keys = ['a/1', 'b/1', 'c/1'], reads = new Map(), asked = new Map(), ends = new Map(), dropped = new Map(), unread = []; let n = 0, stopped;
    s.add('c/1'); s.sessions.get('c/1').modes = [undefined, ['steer', 'queue'], ALL][rand(3)];
    for (const each of s.sessions.values()) each.hold = true;
    // The only ways an ask may go without a result: its asker was stopped, or what it was asked for is over itself.
    s.peers.post.over = ({ id, from, state, ctx }) => {
      assert(state === 'open' ? from === stopped || ctx.state === 'withdrawn' : ctx.state !== undefined && ctx.state !== 'open', `round ${round}: ${id} was dropped while ${state}`);
      dropped.set(id, (dropped.get(id) ?? 0) + 1);
    };
    const end = async (key, outcome) => { stopped = outcome === 'stopped' ? key : undefined; await s.end(key, outcome, 'done'); stopped = undefined; };
    const read = call => {
      const state = s.sessions.get(call.key);
      if (call.mode === undefined && !state.busy) { state.busy = true; s.peers.started(call.key); }
      for (const [, id] of call.text.matchAll(/job(\d+)\b(?!.*answer to it)/g)) if (!/without an answer to it/.test(call.text)) reads.set(id, (reads.get(id) ?? 0) + 1);
      for (const [, id] of call.text.matchAll(/(?:\banswered|without answering|could answer|could not answer) (a\d+)\b/g)) {
        assert.equal(asked.get(id), call.key, `round ${round}: the end of ${id} went to ${call.key}`);
        ends.set(id, (ends.get(id) ?? 0) + 1);
      }
      s.peers.took(call.key, call.id);
    };
    const pull = () => { unread.push(...s.calls.splice(0)); };
    for (let step = 0; step < 40; step++) {
      await tick(); pull();
      const key = keys[rand(3)], busy = s.sessions.get(key).busy, what = rand(10);
      if (!busy && what < 3 && !unread.some(call => call.key === key)) s.begin(key, `person-${step}`);
      else if (busy && what < 5) { const to = keys.filter(each => each !== key)[rand(2)]; const id = ++n; await s.peers.call(key, 'send', { to, message: `job${id}`, mode: ['steer', 'queue'][rand(2)] }).then(text => asked.set(/^a\d+/.exec(text)[0], key), () => n--); }
      else if (unread.length > 0 && what < 8) { const call = unread.splice(rand(unread.length), 1)[0]; if (call.mode && !s.sessions.get(call.key).busy) s.peers.dropped(call.key, call.id); else read(call); }
      else if (busy) await end(key, ['completed', 'stopped', 'failed'][rand(3)]);
    }
    for (let i = 0; i < 200; i++) {
      await settle(); pull();
      const call = unread.shift();
      if (call) { if (call.mode && !s.sessions.get(call.key).busy) s.peers.dropped(call.key, call.id); else read(call); continue; }
      const key = keys.find(each => s.sessions.get(each).busy);
      if (key) { await end(key, 'completed'); continue; }
      if (!keys.some(each => s.peers.expects(each))) break;
      // Who the person stopped is theirs to go on with.
      for (const each of keys) s.begin(each, 'person-last');
    }
    assert(keys.every(key => !s.peers.expects(key)), `round ${round} hangs`);
    assert([...reads.values()].every(count => count === 1), `round ${round}: read twice ${JSON.stringify([...reads])}`);
    for (const id of asked.keys()) assert.equal((ends.get(id) ?? 0) + (dropped.get(id) ?? 0), 1, `round ${round}: ${id} ended ${ends.get(id) ?? 0} times, dropped ${dropped.get(id) ?? 0} times`);
    sums.ended += ends.size; sums.dropped += dropped.size;
  }
  t.diagnostic(JSON.stringify(sums));
  assert(sums.ended > sums.dropped);
});

/** A member at work on something of the person's own when the room speaks to it; `then` is how that turn goes on. */
async function roomMeanwhile(t, then, answer = () => 'room answer') {
  let go, started;
  const begun = new Promise(resolve => { started = resolve; }), rest = new Promise(resolve => { go = resolve; });
  const s = await roomStage(t, ['a'], async turn => {
    if (turn.text !== 'private question') return turn.text.includes('now this') ? answer(turn) : 'ready';
    started(); await rest; return then(turn);
  });
  const id = await s.rooms.open({ title: 'Room', agents: ['a'], cwd: '/work', text: 'hello' }); await s.settle();
  const [key, session] = [...s.sessions][0]; session.modes = ['steer'];
  const talk = s.talk(key, 'private question'); await begun;
  await s.rooms.say({ room: id, to: 'a', text: 'now this' });
  for (let i = 0; i < 100 && !session.heard.some(text => text.includes('now this')); i++) await new Promise(resolve => setTimeout(resolve, 5));
  assert.match(session.heard.at(-1), /This came while you work.*now this/s);
  go(); await talk; await s.settle();
  return { ...s, id, key, session, last: () => s.said(id).at(-1), records: () => s.room(id).all() };
}

test('what an agent says last to the person alone does not go to a room that spoke meanwhile', async t => {
  const s = await roomMeanwhile(t, () => 'private answer');
  assert(!s.said(s.id).some(line => line.includes('private answer')));
  assert.match(s.session.heard.at(-1), /ended without an answer to it.*now this/s);
  assert.equal(s.last(), 'a: room answer');
});

test('who answers the room from within its turn is not reminded', async t => {
  const s = await roomMeanwhile(t, async ({ call }) => { const [, room] = /(room\/\w+)/.exec(await call('peers')); await call('send', { to: room, message: 'from within' }); return 'private answer'; });
  assert.equal(s.last(), 'a: from within'); assert.equal(s.session.turns, 2);
});

test('reminded once and still silent: the room can see that no answer comes', async t => {
  const s = await roomMeanwhile(t, () => 'private answer', () => '');
  assert.equal(s.session.turns, 3);
  const { by, kind, say } = s.records().at(-1);
  assert.deepEqual({ by, kind, say }, { by: 'a', kind: 'silent', say: 'It ended its turn without an answer to this.' });
});

test('the person stops their own turn: a room that only spoke into it goes on', async t => {
  const s = await roomMeanwhile(t, () => { throw Object.assign(new Error('stopped'), { outcome: 'stopped' }); });
  assert(!s.records().some(({ paused }) => paused)); assert.equal(s.session.turns, 2);
  await s.rooms.say({ room: s.id, to: 'a', text: 'and now this' }); await s.settle();
  assert.equal(s.last(), 'a: room answer');
});

test('a limit left from the turn before is not lifted by what comes in meanwhile', async () => {
  const s = stage(); s.add('c/1'); s.add('d/1'); s.begin('a/1'); s.begin('c/1');
  await s.send('a/1', { to: 'b/1', message: 'look', allow: 'look' }); await s.end('b/1', 'completed', 'seen');
  // It goes on by itself, as after a background command.
  s.sessions.get('b/1').busy = true; s.peers.started('b/1');
  await s.send('c/1', { to: 'b/1', message: 'ship', allow: 'publish', expect_reply: false });
  await assert.rejects(s.send('b/1', { to: 'd/1', message: 'x', allow: 'change' }), /as far as "look"/);
  await s.send('c/1', { to: 'b/1', message: 'ship it', allow: 'publish' });
  await assert.rejects(s.send('b/1', { to: 'd/1', message: 'x', allow: 'change' }), /as far as "look"/);
});

test('what the host adds to a message mid-turn stands before it, where the app does not take it for its words', async () => {
  const s = stage(); s.sessions.get('a/1').said = [{ id: '1', own: true, text: 'stop it' }]; s.begin('a/1'); s.begin('b/1');
  for (const more of [{}, { mode: 'interrupt', quote: 'stop it' }]) {
    await s.send('a/1', { to: 'b/1', message: 'the words', allow: 'publish', expect_reply: false, wake: true, ...more });
    assert.match(s.calls.at(-1).text, /\n\nA note from A \(a\/1\):\nthe words\n\nWith it:\n(- .*\n)?- Allowed: publish .*$/);
    await s.send('a/1', { to: 'b/1', message: 'the words', allow: 'publish', ...more });
    assert.match(s.calls.at(-1).text, /\n\na\d from A .*:\n\nthe words\n\nWith it:\n(- .*\n)?- Allowed: publish .*\n\nAnswer with send\(reply_to: "a\d"\) before you go on\.$/);
  }
});

test('what cannot be kept as handed over is not handed over, and waits where it was', async () => {
  const s = stage(), { given } = s.peers.post; s.begin('a/1');
  await s.send('a/1', { to: 'b/1', message: 'a note', expect_reply: false });
  s.peers.post.given = () => false;
  await s.send('a/1', { to: 'b/1', message: 'the ask' });
  assert.equal(s.calls.length, 0); assert(s.peers.expects('b/1'));
  s.peers.post.given = given; s.peers.rested('b/1'); await settle();
  assert.equal(s.calls.length, 1); assert.match(s.calls[0].text, /a note.*the ask/s);
});

test('the same mid-turn: it waits for the next turn, and what came with it goes in once', async () => {
  const s = stage(), b = s.sessions.get('b/1'), { given } = s.peers.post; s.begin('a/1'); s.begin('b/1'); b.modes = undefined;
  for (const message of ['first', 'second', 'third']) await s.send('a/1', { to: 'b/1', message });
  b.modes = ALL; s.peers.post.given = (key, delivery) => (/first/.test(delivery.text) ? false : given(key, delivery));
  s.peers.took('b/1', 'person-2'); await settle();
  const words = () => s.calls.map(({ text }) => /first|second|third/.exec(text)[0]);
  assert.deepEqual(words(), ['second', 'third']);
  s.peers.post.given = given; await s.send('b/1', { reply_to: 'a2', message: 'x' }); await s.send('b/1', { reply_to: 'a3', message: 'x' });
  await s.end('b/1'); assert.deepEqual(words().filter(word => word === 'first'), ['first']);
});
