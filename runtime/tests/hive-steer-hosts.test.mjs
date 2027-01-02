// How the hub reaches a session that works, by what its agent can do, and whose goal an interrupt takes up again.
// Fake agents only; a real DSH is in hive-steer-dsh.test.mjs.
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { DshLines } from '../agent-host/lib/agents/dsh-line.js';
import { apply as linePlugin } from '../agent-host/lib/agents/dsh-line-plugin.js';
import { LINE_ENV } from '../agent-host/lib/agents/dsh-line-wire.js';
import { mountDshPeer } from '../agent-host/lib/agents/dsh-peer.js';
import { DshTurns } from '../agent-host/lib/agents/dsh-turns.js';
import { interrupt } from '../agent-host/lib/agents/dsh-steer.js';

const tick = () => new Promise(resolve => setImmediate(resolve));

async function hubWith(t) {
  const root = mkdtempSync(join(tmpdir(), 'hive-steer-hosts-')), sessions = new Map();
  const backend = id => ({ id, descriptor: { label: id }, detect: async () => ({ installed: true, auth: 'ok' }), async open() {
    const listeners = new Set(), session = {
      ref: { backendId: id, sessionId: 's' }, cwd: root, status: 'idle', capabilities: { native: {} }, got: [], history: async () => [],
      subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); }, emit: (...events) => { for (const fn of listeners) fn(events); },
      async submit({ text }, placement) { session.got.push([text, placement]); return await session.answers?.shift() ?? { accepted: true }; },
      cancel: async () => ({ outcome: 'confirmed' }), dispose: async () => {},
    };
    sessions.set(`${id}/s`, session);
    return session;
  } });
  const hub = new AgentHub({ dataRoot: root, peers: [], load: async () => ({ claudeBackend: backend('claude'), codexBackend: backend('codex'),
    ACP_PRESETS: [{ key: 'other', label: 'Other' }], createAcpBackend: spec => backend(`acp:${spec.key}`) }) });
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  return { hub, sessions, open: async backendId => {
    const key = await hub.start({ backendId, target: { kind: 'create', cwd: root } }), session = sessions.get(key);
    session.status = 'running';
    session.emit({ type: 'turn.start', turn: 1 });
    return { key, session };
  } };
}
/** The hub's own driver, as peers.js has it. */
const sendTo = async (hub, from, key, args) => hub.peers.call(from, 'send', { to: key, ...args });

test('Claude and Codex are steered and interrupted with what they have; another ACP agent can only queue', async t => {
  const s = await hubWith(t), codex = await s.open('codex'), claude = await s.open('claude'), other = await s.open('acp:other');
  assert.deepEqual(s.hub.peers.describe(claude.key).modes, ['steer', 'queue', 'interrupt']);
  assert.equal(s.hub.peers.describe(other.key).modes, undefined);
  await s.hub.submit(codex.key, { text: 'ask it now', clientMessageId: 'mine' });
  codex.session.emit({ type: 'user.message', id: 'mine', turn: 1, text: 'ask it now' });
  await sendTo(s.hub, codex.key, claude.key, { message: 'one' });
  await sendTo(s.hub, codex.key, claude.key, { message: 'two', mode: 'interrupt', quote: 'ask it now' });
  await tick(); await tick();
  assert.deepEqual(claude.session.got.map(([, placement]) => placement), ['steer', 'now']);
  await sendTo(s.hub, codex.key, other.key, { message: 'three' });
  await tick();
  assert.deepEqual(other.session.got, []);
  // The turn it broke off was not stopped by the person.
  const ended = [], { peers } = s.hub, was = peers.ended.bind(peers);
  peers.ended = (key, outcome, why) => { ended.push(outcome); return was(key, outcome, why); };
  claude.session.emit({ type: 'turn.end', turn: 1, reason: { kind: 'interrupted' } });
  assert.deepEqual(ended, ['interrupted']);
});

test('a running tool is described with the time it began, and no longer once it is done', async t => {
  const s = await hubWith(t), { key, session } = await s.open('codex');
  const before = Date.now();
  session.emit({ type: 'tool.call', turn: 1, callId: 'c', name: 'Bash', argsJson: '{}' });
  const { doing } = s.hub.peers.describe(key);
  assert.equal(doing.name, 'Bash');
  assert.ok(doing.since >= before && doing.since <= Date.now());
  session.emit({ type: 'tool.result', turn: 1, callId: 'c', content: [] });
  assert.equal(s.hub.peers.describe(key).doing, undefined);
});

/** DSH as far as an interrupt sees it. `meanwhile` happens between the interrupt and the end of the turn. */
async function goalAfter(meanwhile = () => {}) {
  const events = new EventEmitter(), resumed = [];
  let goal = { id: 'g', revision: 1, phase: 'active', activation: 'armed' };
  const change = (operation, next) => { goal = { ...goal, ...next, revision: goal.revision + 1 }; events.emit('goal/changed', { agent, change: { operation, goal } }); };
  const goals = { get: () => goal, resume: (_agent, ref) => { resumed.push(ref); change('resume', { phase: 'active', activation: 'armed' }); } };
  const agent = {
    status: 'running', woken: 0, cancels: [], inbox: { nextStep: [{ id: 'm', source: { kind: 'user', rpcId: 'peer-1' } }], nextTurn: [] },
    cancel(cause, { keepInbox } = {}) { this.cancels.push(Boolean(keepInbox)); }, wake() { this.woken++; },
  };
  const ctx = { get: () => goals, on: (name, fn) => { events.on(name, fn); return () => events.off(name, fn); } };
  const { cancel } = agent;
  interrupt(ctx, agent, 'peer-1');
  meanwhile({ agent, change });
  agent.status = 'idle';
  events.emit('agent/status', { agent, status: 'idle' });
  if (goal.phase === 'active') change('pause', { phase: 'paused', activation: 'disarmed' }); // DSH's own
  await tick();
  assert.equal(agent.cancel, cancel, 'the agent is as it was');
  assert.equal(events.listenerCount('goal/changed'), 0);
  assert.deepEqual([agent.cancels[0], agent.woken], [true, 1]);
  return resumed.length;
}

test('an interrupt takes up the goal it paused, and no goal the person touched meanwhile', async () => {
  assert.equal(await goalAfter(), 1);
  assert.equal(await goalAfter(({ change }) => change('pause', { phase: 'paused', activation: 'disarmed' })), 0, 'paused');
  assert.equal(await goalAfter(({ change }) => change('edit', { objective: 'another' })), 0, 'changed');
  assert.equal(await goalAfter(({ agent }) => agent.cancel({ kind: 'user' })), 0, 'stopped');
});

test('a message that came whole, without an attempt, passes as it is', () => {
  const turns = new DshTurns(), message = { type: 'assistant.message', turn: 1, blocks: [{ type: 'text', text: 'whole' }] };
  turns.pass([{ type: 'turn.start', turn: 1, origin: 'user' }]);
  assert.deepEqual(turns.pass([message]), [message]);
});

test('an interrupt the agent refused leaves the turn as it was; one it took beside it still counts', async t => {
  for (const [answers, outcome] of [[['no'], 'refused'], [['no', 'no'], 'refused'], [['yes', 'no'], 'interrupted'], [['no', 'yes'], 'interrupted']]) await t.test(`${answers}`, async t => {
    const s = await hubWith(t), { key, session } = await s.open('codex'), ended = [], { peers } = s.hub, was = peers.ended.bind(peers);
    peers.ended = (key, how, why) => { ended.push(how); return was(key, how, why); };
    const held = answers.map(() => Promise.withResolvers());
    session.answers = held.map(({ promise }) => promise);
    const asker = await s.open('claude');
    await s.hub.submit(asker.key, { text: 'ask it now', clientMessageId: 'mine' });
    asker.session.emit({ type: 'user.message', id: 'mine', turn: 1, text: 'ask it now' });
    for (const n of answers.keys()) await sendTo(s.hub, asker.key, key, { message: `${n}`, mode: 'interrupt', quote: 'ask it now' });
    await tick(); await tick();
    answers.forEach((answer, n) => held[n].resolve(answer === 'yes' ? { accepted: true } : { accepted: false, dropped: true, reason: 'sign in first' }));
    assert.equal(session.got.length, answers.length);
    await tick(); await tick();
    session.emit({ type: 'turn.end', turn: 1, reason: { kind: 'aborted' } });
    assert.deepEqual(ended, [outcome]);
  });
});

test('who has not said who it is cannot fill the memory; who has may send pictures', async t => {
  const root = mkdtempSync(join(tmpdir(), 'hive-line-')), lines = new DshLines(root);
  t.after(async () => { await lines.close(); rmSync(root, { recursive: true, force: true }); });
  const line = await lines.lend(), { port, token } = JSON.parse(readFileSync(line.file, 'utf8'));
  const call = first => new Promise(resolve => {
    const socket = connect(port, '127.0.0.1', () => socket.write(first)), began = Date.now();
    socket.on('error', () => {}).on('close', () => resolve(Date.now() - began)).resume();
    setTimeout(() => resolve(undefined), 1000).unref();
    t.after(() => socket.destroy());
  });
  assert.ok(await call('x'.repeat(200_000)) < 1000, 'cut off at once, not when its time is up');
  assert.equal(await call(`${JSON.stringify({ token })}\n${'x'.repeat(200_000)}`), undefined, 'a long frame of its own is waited for');
});

test('what Codex may have read already is not given to it again', async t => {
  const s = await hubWith(t), asker = await s.open('claude'), { key, session } = await s.open('codex'), got = [];
  const answer = Promise.withResolvers();
  session.submit = ({ clientMessageId }) => { got.push(clientMessageId); return answer.promise; };
  await sendTo(s.hub, asker.key, key, { message: 'do it once' });
  await tick(); await tick();
  // As it does when turn/steer times out.
  session.emit({ type: 'pending.changed', items: [], discarded: [got[0]] });
  answer.resolve({ accepted: false, reason: 'unconfirmed' });
  await tick(); await tick();
  session.status = 'idle';
  session.emit({ type: 'turn.end', turn: 1, reason: { kind: 'completed' } });
  await tick(); await tick();
  assert.equal(got.length, 1);
});

test('nothing comes between the last check and the submission when the check answers at once', () => {
  const steered = [], agent = { session: { id: 's', header: {} }, status: 'running', steer: message => steered.push(message), cancel() {}, wake() {}, inbox: { remove() {} } };
  const { driver } = mountDshPeer({ on() {}, get: name => (name === 'agents' ? { get: () => agent } : undefined) }, { getPeers() {}, wanted: () => false });
  void driver.deliver('dsh/s', 'peer-1', 'now', [], () => true, 'steer');
  assert.equal(steered.length, 1);
});

/** The line and the plugin at its other end, with a DSH that works. */
async function lineTo(t) {
  const root = mkdtempSync(join(tmpdir(), 'hive-stop-')), lines = new DshLines(root), events = new EventEmitter(), line = await lines.lend(), states = [];
  const agent = { session: { id: 's' }, status: 'running', cancels: 0, steer() {}, wake() {}, inbox: { nextStep: [], nextTurn: [], remove() {} }, cancel() { this.cancels++; } };
  let end;
  process.env[LINE_ENV] = line.file;
  linePlugin({ get: () => undefined, agents: { get: () => agent }, on: (name, fn) => events.on(name, fn), effect: setup => { end = setup(); } });
  t.after(async () => { end(); await lines.close(); rmSync(root, { recursive: true, force: true }); });
  line.bind('s', { state: () => states.push(line.running), took() {}, dropped() {} });
  while (!line.running && !t.signal.aborted) await new Promise(resolve => setTimeout(resolve, 10));
  return { line, agent, states, turn: async status => { agent.status = status; events.emit('agent/status', { agent, status }); await new Promise(resolve => setTimeout(resolve, 80)); } };
}

test('a stop while the line is down reaches DSH once it is back', { timeout: 5000 }, async t => {
  const { line, agent } = await lineTo(t);
  line.cut();
  await new Promise(resolve => setTimeout(resolve, 50));
  await line.stop();
  assert.equal(agent.cancels, 1);
});

test('a stop the line broke under is sent again, but does not stop what began after it', { timeout: 5000 }, async t => {
  const { line, agent, states, turn } = await lineTo(t);
  line.cut();
  const stopped = line.stop();
  await turn('idle'); await turn('running');
  states.length = 0;
  await stopped;
  assert.equal(agent.cancels, 0);
  assert.deepEqual(states, [false, true], 'the work it was meant for is over, other work is under way');
});
