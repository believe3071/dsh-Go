// A conversation another host lists must be one it can go on with. Reproduces a Mac whose
// `here.sessions` named a WebDSH conversation that it then said was not there: a room seat stays
// listed while its conversation is closed, and the DSH driver could not open it again.
// The real loopback protocol, plugin and links; only the DSH engine is a stand-in.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { mountDshPeer } from '../agent-host/lib/agents/dsh-peer.js';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { Node } from '../agent-host/lib/hive/node.js';
import { createWebHive } from '../agent-host/lib/web-hive.js';
import { apply } from '../agent-host/lib/web-hive-plugin.js';
import { stage } from './fixtures/room-stage.mjs';

async function until(check, what = check) {
  for (let i = 0; i < 300; i++) {
    const value = await check();
    if (value) return value;
    await delay(10);
  }
  assert.fail(`timed out waiting for ${what}`);
}

/** DSH as a plugin sees it: `disk` outlives the process, `agents` are what it has loaded. */
function engine(cwd, disk = new Map()) {
  const callbacks = {}, agents = new Map(), prompts = [], asked = [];
  let numbered = disk.size;
  function load(id) {
    const { origin, history } = disk.get(id);
    const agent = {
      session: { id, header: { cwd, origin }, snapshotEvents: () => history },
      ctx: { plugin: plugin => plugin.apply({ tools: { register() {} } }) },
      status: 'idle',
      emit(type, data = {}) {
        const event = { seq: history.length + 1, type, data };
        history.push(event);
        callbacks['session/event'](agent.session, event);
      },
    };
    agents.set(id, agent);
    callbacks['agent/created']({ agent });
    return agent;
  }
  const create = (id, origin) => { disk.set(id, { origin, history: [] }); return load(id); };
  const services = {
    loader: { await: async () => {} },
    agents: { get: id => agents.get(id), list: () => [...agents.values()] },
    sessionController: {
      create: () => ({ sessionId: create(`new-${++numbered}`).session.id }),
      async resolveAgent(id) {
        asked.push(id);
        if (agents.has(id)) return { agent: agents.get(id) };
        if (!disk.has(id)) return { error: Object.assign(new Error(`session "${id}" not found`), { code: 'session/not-found' }) };
        if (disk.get(id).presetGone) return { error: Object.assign(new Error('agent preset "mine" not found'), { code: 'agent-preset/not-found' }) };
        if (disk.get(id).origin === 'subagent') return { error: Object.assign(new Error('owned by subagent routing'), { code: 'session/agent-busy' }) };
        return { agent: load(id) };
      },
      async prompt({ sessionId, requestId, content }) {
        const agent = agents.get(sessionId);
        prompts.push({ sessionId, text: content[0].text });
        agent.status = 'running';
        agent.emit('turn/start');
        agent.emit('user/message', { source: { kind: 'user', rpcId: requestId }, content });
        agent.emit('assistant/message', { message: { content: [{ type: 'text', text: `answer of ${sessionId}` }] } });
        agent.status = 'idle';
        agent.emit('turn/end', { reason: { kind: 'completed' } });
        callbacks['agent/status']({ agent, status: 'idle' });
      },
    },
  };
  let dispose = () => {};
  return {
    disk, prompts, asked, create, services, agents,
    ctx: {
      emit() {}, get: key => services[key],
      on: (event, callback) => { callbacks[event] = callback; },
      inject: (_, fn) => fn({ effect: setup => { dispose = setup(); } }),
    },
    exit: () => dispose(),
    close(id) {
      const agent = agents.get(id);
      agents.delete(id);
      callbacks['agent/disposed']({ agent });
    },
  };
}

function link(a, b) {
  const over = other => frame => { const text = JSON.stringify(frame); setImmediate(() => other().receive(JSON.parse(text))); };
  const here = a.link(b.id, over(() => there)), there = b.link(a.id, over(() => here));
}

/** A Mac with WebDSH, and a server whose agent asks it, linked by a phone. */
async function two(t) {
  const dataRoot = await mkdtemp(join(tmpdir(), 'hive-stale-'));
  const none = id => ({ id, descriptor: { label: id }, detect: async () => ({ installed: false }) });
  const load = async () => ({ claudeBackend: none('claude'), codexBackend: none('codex'), ACP_PRESETS: [], createAcpBackend: spec => none(`acp:${spec.key}`) });
  const mac = {};
  mac.start = async () => {
    mac.hive = createWebHive(dataRoot);
    mac.hub = new AgentHub({ dataRoot, peers: [mac.hive.driver], load });
    await mac.hive.start(mac.hub);
  };
  mac.stop = async () => { await mac.hive.close(); await mac.hub.dispose(); };
  mac.open = disk => {
    mac.page = engine(dataRoot, disk);
    apply(mac.page.ctx, { dataRoot });
    return until(() => mac.hive.driver.available(), 'WebDSH');
  };
  // First: a start that fails must not keep this process alive.
  t.after(async () => { mac.page?.exit(); await mac.stop(); await rm(dataRoot, { recursive: true, force: true }); });
  await mac.start();
  await mac.open();

  const server = await stage(t, ['claude'], async () => 'ok', undefined, 'n-server');
  const phone = new Node('phone');
  link(phone, server.node);
  link(phone, mac.hub.node);
  await until(() => server.rooms.others.agents().some(({ agent }) => agent === 'dsh'), 'the Mac to be known');
  const me = await server.open('claude');
  return {
    mac, server, phone, me,
    at: key => `${key}@${mac.hub.rooms.self}`,
    listed: () => server.rooms.others.sessions().map(({ key }) => key.split('@')[0]),
    async list() {
      const text = await server.peers.call(me, 'peers');
      server.peers.ended(me);
      return text;
    },
    async ask(to, message = 'go on') {
      await server.peers.call(me, 'send', { to, message });
      const text = await server.peers.call(me, 'wait', { seconds: 5 });
      server.peers.ended(me);
      return text;
    },
  };
}

test('a room seat whose WebDSH conversation is closed is listed by other hosts, and can be gone on with', async t => {
  const s = await two(t), { mac } = s;
  mac.page.create('session-old');
  await mac.hub.rooms.open({ title: 'review', members: [{ agent: 'dsh', session: 'dsh/session-old' }] });
  assert.match(await s.ask(s.at('dsh/session-old')), /answer of session-old/);

  mac.page.close('session-old');
  await until(() => !mac.hub.peers.describe('dsh/session-old'));
  await delay(200);
  assert.ok(s.listed().includes('dsh/session-old'), 'the seat is still listed');
  assert.match(await s.ask(s.at('dsh/session-old'), 'after it was closed'), /answer of session-old/);
  assert.equal(mac.page.prompts.at(-1).sessionId, 'session-old');
});

test('a conversation whose preset cannot be loaded is not taken for a deleted one: its seat waits for it', async t => {
  const s = await two(t), { mac } = s;
  mac.page.create('session-old');
  await mac.hub.rooms.open({ title: 'review', members: [{ agent: 'dsh', session: 'dsh/session-old' }] });
  mac.page.close('session-old');
  await until(() => !mac.hub.peers.describe('dsh/session-old'));
  mac.page.disk.get('session-old').presetGone = true;
  assert.match(await s.ask(s.at('dsh/session-old')), /agent preset "mine" not found/);
  assert.ok(mac.hub.rooms.hasLocalSeat('dsh/session-old'));
  mac.page.disk.get('session-old').presetGone = false;
  assert.match(await s.ask(s.at('dsh/session-old'), 'once more'), /answer of session-old/);
});

test('the list follows at once when a conversation closes or its WebDSH exits', async t => {
  const s = await two(t), { mac } = s;
  for (const id of ['one', 'two']) { mac.page.create(id); await mac.hub.peers.join(`dsh/${id}`); }
  await until(() => s.listed().length === 2, 'both conversations');
  mac.page.close('one');
  await until(() => s.listed().join() === 'dsh/two', 'the closed one to leave');
  await mac.hub.rooms.open({ title: 'seat', members: [{ agent: 'dsh', session: 'dsh/two' }] });
  await until(async () => /dsh\/two@/.test(await s.list()), 'the seat in the list');
  mac.page.exit();
  await until(async () => !/dsh\/two@/.test(await s.list()), 'the rest to leave with WebDSH, a seat too');
});

test('a conversation that was in the hive is opened again with what it did there; one that never was stays private', async t => {
  const s = await two(t), { mac } = s;
  mac.page.create('mine');
  mac.page.create('private').emit('assistant/message', { message: { content: [{ type: 'text', text: 'a secret' }] } });
  mac.page.create('child', 'subagent');
  for (const id of ['private', 'child']) mac.page.close(id);
  await mac.hub.peers.join('dsh/mine');
  await until(() => s.listed().includes('dsh/mine'));
  await s.ask(s.at('dsh/mine'), 'first question');
  mac.page.close('mine');
  await until(() => s.listed().length === 0);
  assert.match(await s.ask(s.at('dsh/mine'), 'second question'), /answer of mine/);
  assert.match(JSON.stringify(await mac.hive.driver.read('dsh/mine')), /first question.*second question/);

  const prompts = mac.page.prompts.length;
  mac.page.asked.length = 0;
  for (const id of ['private', 'child', 'never']) {
    assert.match(await s.ask(s.at(`dsh/${id}`)), new RegExp(`there is no dsh/${id} any more; to start a new conversation, send to "${s.at('dsh')}"`));
  }
  assert.deepEqual(mac.page.asked, [], 'DSH is not even asked to open them');
  assert.equal(mac.page.prompts.length, prompts);
});

test('a seat is gone on with after the host and WebDSH restarted; a deleted one leaves the list and says what to do', async t => {
  const s = await two(t), { mac } = s;
  for (const id of ['kept', 'deleted']) mac.page.create(id);
  for (const id of ['kept', 'deleted']) await mac.hub.rooms.open({ title: id, members: [{ agent: 'dsh', session: `dsh/${id}` }] });
  mac.page.exit();
  await mac.stop();
  const disk = new Map(mac.page.disk);
  await mac.start();
  await mac.open(disk);
  link(s.phone, mac.hub.node);
  await until(() => s.listed().filter(key => /kept|deleted/.test(key)).length === 2, 'both seats to be listed');
  await until(async () => /dsh\/kept@/.test(await s.list()), 'WebDSH to be back');
  assert.match(await s.ask(s.at('dsh/kept')), /answer of kept/);
  disk.delete('deleted');
  assert.match(await s.ask(s.at('dsh/deleted')), /there is no dsh\/deleted any more; to start a new conversation, send to "dsh@/);
  await until(() => !s.listed().includes('dsh/deleted'), 'the deleted one to leave');
  assert.match(await s.ask(s.at('dsh')), /answer of new-/);
});

test('an ask taken back on its way into WebDSH is stopped there as soon as its turn begins', async t => {
  const { mac } = await two(t), stopped = [];
  mac.page.create('one'); mac.page.create('two');
  for (const id of ['one', 'two']) await mac.hub.peers.join(`dsh/${id}`);
  const { sessionController } = mac.page.services, held = Promise.withResolvers(), agent = mac.page.agents.get('two');
  // DSH has the input, its turn has still to begin, and then takes a while.
  sessionController.prompt = async ({ requestId, content }) => {
    agent.status = 'running';
    void held.promise.then(() => { agent.emit('turn/start'); agent.emit('user/message', { source: { kind: 'user', rpcId: requestId }, content }); });
  };
  sessionController.cancel = ({ sessionId }) => { stopped.push(sessionId); };
  mac.hub.peers.started('dsh/one');
  await mac.hub.peers.call('dsh/one', 'send', { to: 'dsh/two', message: 'delete it' });
  await until(() => agent.status === 'running', 'the input to be there');
  await mac.hub.peers.call('dsh/one', 'send', { cancel: 'a1' });
  await until(() => stopped.length, 'the first stop, for nothing');
  stopped.length = 0;
  held.resolve();
  await until(() => stopped.includes('two'), 'the turn to be stopped');
});

test('WebDSH gives nothing of a shared conversation without the position it was shared from', async t => {
  const { mac } = await two(t);
  mac.page.create('private').emit('assistant/message', { message: { content: [{ type: 'text', text: 'a secret' }] } });
  for (const since of [undefined, null, '1', NaN]) await assert.rejects(mac.hive.driver.recall('dsh/private', since), /needs the position/);
});

test('DSH in the same process (a phone) goes on with its own peers, never with a subagent, the companion or a private chat', async () => {
  const page = engine('/work'), rooms = { hasLocalSeat: () => false, forgetSession: async () => 0 };
  const { driver, use } = mountDshPeer(page.ctx, { getPeers: () => ({}), wanted: () => false, skips: agent => agent.session.header.origin === 'companion' });
  use({ rooms, later: { holds: key => key === 'dsh/owed' }, gone() {}, asking() {}, knows: () => false, rested() {} });
  page.create('mine');
  page.create('her', 'companion');
  page.create('child', 'subagent');
  for (const id of ['private', 'owed']) page.disk.set(id, { history: [] });
  for (const id of ['mine', 'her', 'child']) page.close(id);
  for (const id of ['her', 'child', 'private']) assert.equal(await driver.resume(`dsh/${id}`), undefined, id);
  assert.deepEqual(page.asked, []);
  for (const id of ['mine', 'owed']) assert.equal(await driver.resume(`dsh/${id}`), `dsh/${id}`);
  page.close('mine');
  page.disk.delete('mine');
  assert.equal(await driver.resume('dsh/mine'), undefined);
});
