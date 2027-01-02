// Listing what an agent can be set up with before anybody has opened it: no prompt, no
// login, no conversation left behind, here and on a device behind another one.
//   node --test runtime/tests/agent-host-model-discovery.test.mjs
import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { createAgentCommands, runAgentCommand } from '../agent-host/lib/agents/commands.js';
import { mountDshPeer } from '../agent-host/lib/agents/dsh-peer.js';
import { ModelMenus } from '../agent-host/lib/agents/model-menus.js';
import { PeerBodies } from '../agent-host/lib/agents/peer-bodies.js';
import { Node } from '../agent-host/lib/hive/node.js';
import * as vendor from '../agent-host/lib/vendor/agent-backends/agent-backends.mjs';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';

const option = id => ({ id, label: id.toUpperCase() });
const ids = rows => rows.map(row => row.id);

async function until(check) {
  for (let n = 0; n < 500; n++) { if (check()) return; await delay(10); }
  assert.fail(`timed out: ${check}`);
}

/** Backends that count what is done to them; `over[id]` changes one of them. */
function fixture(t, { Hub = HostHub, over = {}, peers, ...options } = {}) {
  const dataRoot = mkdtempSync(join(tmpdir(), 'agent-discovery-'));
  const opened = [], log = [];
  const backend = (id, label) => ({
    id, descriptor: { label },
    detect: async () => ({ installed: true, auth: 'ok' }),
    async open(target, host) {
      const session = {
        ref: { backendId: id, sessionId: `s${opened.length + 1}` }, cwd: target.cwd, status: 'idle', target, host, disposed: false,
        capabilities: {
          native: {}, permissions: { respond() {}, pending: () => [] },
          models: { list: async () => [option('big'), option('small')], current: () => ({ model: 'big' }), set: async ({ model }) => { log.push(['set', id, model]); return { kind: 'switched' }; } },
          modes: { list: () => [option('plan')], current: () => 'plan' },
          effort: { levels: () => [option('low')], current: () => 'low', ...(id.startsWith('acp:') ? {} : { forModel: ({ model }) => ({ levels: model === 'big' ? [option('low'), option('high')] : [] }) }) },
          auth: { status: async () => ({}), login: async () => { log.push(['login', id]); } },
        },
        history: async () => [], subscribe: () => () => {},
        async submit() { log.push(['submit', id]); return { accepted: true }; },
        async dispose() { session.disposed = true; },
      };
      opened.push(session);
      return session;
    },
    ...over[id],
  });
  const module = {
    claudeBackend: backend('claude', 'Claude Code'), codexBackend: backend('codex', 'Codex'),
    ACP_PRESETS: [{ key: 'gemini', label: 'Gemini', command: 'gemini', args: [] }, { key: 'pi', label: 'Pi', command: 'pi-acp', args: [] }],
    createAcpBackend: spec => backend(`acp:${spec.key}`, spec.label), closeAllCodexHubs() {},
  };
  const hub = new Hub({ dataRoot, load: async () => module, ...(peers ? { peers } : {}), ...options });
  t.after(async () => { await hub.dispose(); rmSync(dataRoot, { recursive: true, force: true }); });
  // As it arrives over a channel.
  const ask = async (backend, more) => JSON.parse(JSON.stringify(
    await runAgentCommand(createAgentCommands(hub), { op: 'model-menu', backend, discover: true, ...more })));
  return { hub, dataRoot, opened, log, module, ask };
}

for (const [variant, Hub] of [['host', HostHub], ['bridge', BridgeHub]]) {
  test(`${variant}: an agent nobody opened lists its options; the old request still only remembers`, async t => {
    const { hub, opened, log, ask } = fixture(t, { Hub });
    for (const backend of ['claude', 'codex', 'acp:gemini', 'acp:pi']) {
      assert.deepEqual(await hub.modelMenu(backend), {});
      const { ok, result } = await ask(backend);
      assert.equal(ok, true);
      assert.deepEqual(Object.keys(result).sort(), ['effort', 'models', 'modes']);
      assert.deepEqual(ids(result.models.options), ['big', 'small']);
      // The synthetic bypass is offered where the agent asks for permission but has no such mode.
      assert.deepEqual(ids(result.modes.options), ['plan', 'bypassPermissions']);
      assert.deepEqual(result.effort, { levels: [option('low')] });
      if (!backend.startsWith('acp:')) assert.deepEqual(result.models.options.map(row => ids(row.efforts)), [['low', 'high'], []]);
      assert.doesNotMatch(JSON.stringify(result), /current/);
      assert.deepEqual((await ask(backend)).result, result);
      assert.deepEqual(await hub.modelMenu(backend), result);
    }
    assert.equal(opened.length, 4, 'a known menu opens nothing');
    await until(() => opened.every(session => session.disposed));
    assert.deepEqual(hub.liveSessions(), []);
    assert.deepEqual(log, [], 'nothing was prompted, switched or signed in');
    assert.ok(opened.every(session => session.host.mcpServers === undefined));
    await ask('codex', { refresh: true });
    assert.equal(opened.length, 5);
  });
}

test('everybody asking at once shares one session, and an open chat is asked instead of a new one', async t => {
  const { hub, opened, ask } = fixture(t);
  const replies = await Promise.all([ask('codex'), ask('codex', { refresh: true }), ask('codex')]);
  assert.ok(replies.every(({ result }) => result.models.options.length === 2));
  assert.equal(opened.length, 1);
  await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: '/w' } });
  assert.equal((await ask('claude')).result.models.options.length, 2);
  assert.equal(opened.length, 2);
});

test('every failure has its own code, and none of them opens a login', async t => {
  const { ask, opened, log } = fixture(t, {
    menuTimeoutMs: 2_000,
    over: {
      claude: { detect: async () => ({ installed: true, auth: 'missing' }) },
      codex: { detect: async () => ({ installed: false }) },
      'acp:gemini': { open: async () => { throw new Error('The agent requires authentication. Sign in outside this session using its CLI, then open it again.'); } },
      'acp:pi': { open: async () => { throw new Error('/home/someone/.pi is broken'); } },
    },
  });
  const code = async backend => { const { error } = await ask(backend); assert.doesNotMatch(error.message, /someone/); return error.code; };
  assert.equal(await code('claude'), 'login-required');
  assert.equal(await code('codex'), 'not-installed');
  assert.equal(await code('acp:gemini'), 'login-required');
  assert.equal(await code('acp:pi'), 'model-list-failed');
  assert.equal(await code('nobody'), 'unknown-backend');
  assert.equal(await code('dsh'), 'unsupported');
  assert.deepEqual([opened.length, log.length], [0, 0]);
});

test('a chat that hangs does not keep the agent from being asked', async t => {
  const { hub, ask, opened } = fixture(t);
  await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: '/w' } });
  opened[0].capabilities.models.list = () => new Promise(() => {});
  assert.equal((await ask('claude')).ok, true);
  assert.equal(opened.length, 2);
});

test('what a host killed while asking left behind is removed once, before anything new is put there', async t => {
  const { hub, dataRoot, ask } = fixture(t), left = join(dataRoot, 'menu-probe', 'job-old');
  mkdirSync(left, { recursive: true });
  await hub.recover();
  assert.ok(!existsSync(left));
  mkdirSync(left, { recursive: true });
  await ask('codex');
  await until(() => readdirSync(join(dataRoot, 'menu-probe')).length === 1);
  assert.ok(existsSync(left), 'a folder of this run is left alone');
});

test('after a sign-in the list of the previous account is not served', async t => {
  const { hub, ask, opened } = fixture(t);
  await ask('codex');
  const key = await hub.start({ backendId: 'codex', target: { kind: 'create', cwd: '/w' } });
  await hub.auth(key, 'login');
  await ask('codex');
  await ask('codex');
  assert.equal(opened.length, 3);
});

test('a sign-in while the agent answers, or an older chat afterwards, never brings the previous account back', async t => {
  const { hub, ask, opened, module } = fixture(t);
  const { open } = module.codexBackend, gate = Promise.withResolvers();
  let account = 'old';
  module.codexBackend.open = async (...args) => {
    const session = await open(...args), mine = account, held = opened.length === 2;
    session.capabilities.models.list = async () => { if (held) await gate.promise; return [option(mine)]; };
    return session;
  };
  const chat = await hub.start({ backendId: 'codex', target: { kind: 'create', cwd: '/w' } });
  const first = ask('codex', { refresh: true });
  await until(() => opened.length === 2);
  account = 'new';
  await hub.auth(chat, 'login');
  const second = ask('codex');
  await until(() => opened.length === 3);
  gate.resolve();
  for (const reply of [await first, await second, await ask('codex')]) assert.deepEqual(ids(reply.result.models.options), ['new']);
  const before = opened.length;
  assert.deepEqual(ids((await hub.capabilities(chat)).models.options), ['old']);
  assert.deepEqual(ids((await ask('codex')).result.models.options), ['new']);
  assert.equal(opened.length, before);
});

test('a list from before a sign-in does not count after a restart either, except for the old request', async t => {
  const root = mkdtempSync(join(tmpdir(), 'agent-menus-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const menus = new ModelMenus(root), caps = { models: { options: [option('old')] } };
  menus.keep('codex', 'route', caps, true);
  assert.equal((await menus.known('codex', 'route')).asked, true);
  menus.expire('codex');
  await menus.pending;
  const later = new ModelMenus(root);
  assert.equal(await later.known('codex', 'route'), undefined);
  assert.deepEqual(ids((await later.get('codex', 'route')).models.options), ['old']);
  later.keep('codex', 'route', caps);
  assert.equal((await later.known('codex', 'route')).asked, false);
});

test('a model whose switch hangs costs its levels, not the list', async t => {
  const { ask, opened, module } = fixture(t, { menuTimeoutMs: 1000 });
  module.ACP_PRESETS.push({ key: 'opencode', label: 'OpenCode', command: 'opencode', args: [] });
  const create = module.createAcpBackend;
  module.createAcpBackend = spec => {
    const backend = create(spec), { open } = backend;
    return { ...backend, open: async (...args) => {
      const session = await open(...args), { set } = session.capabilities.models;
      session.capabilities.models.set = pick => (pick.model === 'small' ? new Promise(() => {}) : set(pick));
      return session;
    } };
  };
  const { result } = await ask('acp:opencode');
  assert.deepEqual(result.models.options.map(row => row.efforts && ids(row.efforts)), [['low'], undefined]);
  await until(() => opened[0].disposed);
});

test('an agent whose route keeps changing is given up within one time limit', async t => {
  const { hub, ask, module } = fixture(t, { menuTimeoutMs: 2_000 });
  const { open } = module.codexBackend;
  let changing = true, n = 0;
  module.codexBackend.open = async (...args) => {
    await delay(40);
    if (changing) await hub.setBackendPath('codex', n++ % 2 ? null : process.execPath);
    return open(...args);
  };
  const started = Date.now();
  assert.equal((await ask('codex')).error.code, 'model-list-timeout');
  assert.ok(Date.now() - started < 3_500);
  assert.ok(n > 1);
  changing = false;
});

test('once the time is over the agent is not started again, but the last start is still closed', async t => {
  const { hub, ask, opened, module } = fixture(t, { menuTimeoutMs: 1000 });
  const { open } = module.codexBackend, gate = Promise.withResolvers();
  let starts = 0;
  module.codexBackend.open = async (...args) => {
    // The second start has longer to go than the request that caused it.
    if (++starts === 1) await delay(400); else await gate.promise;
    await hub.setBackendPath('codex', starts % 2 ? process.execPath : null);
    return open(...args);
  };
  assert.equal((await ask('codex')).error.code, 'model-list-timeout');
  const before = starts;
  gate.resolve();
  await until(() => opened.length === before && opened.every(session => session.disposed));
  await delay(200);
  assert.equal(starts, before);
});

test('a session opened for its list is hidden however its CLI spells the folder', async t => {
  const dirs = [];
  const { hub, dataRoot, module } = fixture(t, { over: { 'acp:agy': { catalog: { list: async () => dirs.map((cwd, n) => ({ id: `s${n}`, cwd })) } } } });
  module.ACP_PRESETS.push({ key: 'agy', label: 'Antigravity', command: 'agy', args: [] });
  for (const name of ['menu-probe', 'my-work']) mkdirSync(join(dataRoot, name));
  // Antigravity reports URI paths.
  dirs.push(join(dataRoot, 'menu%2Dprobe'), join(dataRoot, 'menu-probe'), join(dataRoot, 'my%2Dwork'));
  assert.deepEqual((await hub.sessions('acp:agy')).map(row => row.cwd), [join(dataRoot, 'my-work')]);
});

test('an agent that offers nothing says so with empty lists, and is not asked again', async t => {
  const { ask, opened, module } = fixture(t);
  const { open } = module.codexBackend;
  module.codexBackend.open = async (...args) => Object.assign(await open(...args), { capabilities: { native: {} } });
  const none = { models: { options: [] }, modes: { options: [] }, effort: { levels: [] } };
  assert.deepEqual((await ask('codex')).result, none);
  assert.deepEqual((await ask('codex')).result, none);
  assert.equal(opened.length, 1);
});

test('a hanging agent times out, is not started twice, and is closed when it finally opens', async t => {
  const gate = Promise.withResolvers();
  const { ask, opened, module, dataRoot } = fixture(t, { menuTimeoutMs: 1_000 });
  const { open } = module.codexBackend;
  let starts = 0;
  module.codexBackend.open = async (...args) => { starts++; await gate.promise; return open(...args); };
  assert.equal((await ask('codex')).error.code, 'model-list-timeout');
  await until(() => starts);
  assert.equal((await ask('codex')).error.code, 'model-list-timeout');
  assert.equal(starts, 1);
  gate.resolve();
  await until(() => opened[0]?.disposed);
  // Until its folder is gone too, whoever asks still gets the answer of that time.
  await until(() => readdirSync(join(dataRoot, 'menu-probe')).length === 0);
  await delay(20);
  assert.equal((await ask('codex')).ok, true);
});

test('a CLI or channel changed while the agent answers never yields the previous models', async t => {
  const { hub, ask, opened, module } = fixture(t);
  const { open } = module.codexBackend;
  module.codexBackend.open = async (...args) => {
    const session = await open(...args), n = opened.length;
    session.capabilities.models.list = async () => {
      if (n === 1) await hub.setBackendPath('codex', process.execPath);
      return [option(`route-${n}`)];
    };
    return session;
  };
  assert.deepEqual(ids((await ask('codex')).result.models.options), ['route-2']);
  await hub.setBackendPath('codex', null);
  assert.deepEqual(ids((await ask('codex')).result.models.options), ['route-3']);
  await hub.setBackendPath('codex', process.execPath);
  assert.deepEqual(ids((await ask('codex')).result.models.options), ['route-4'], 'only the latest route is kept');
});

// The real ACP client against a CLI that keeps every session it opens, as DSH and OpenCode do.
const CLI = String.raw`#!/usr/bin/env node
const fs = require('node:fs'), { join, dirname } = require('node:path');
const at = process.argv.indexOf('--patch'), log = row => fs.appendFileSync(join(__dirname, 'log'), JSON.stringify(row) + '\n');
const store = at > 0 ? JSON.parse(fs.readFileSync(process.argv[at + 1], 'utf8'))[0].config.root : join(__dirname, 'sessions');
fs.mkdirSync(store, { recursive: true });
if (process.argv.includes('--version')) { console.log('1.0.0'); process.exit(); }
if (process.argv[2] === 'session') { log(process.argv.slice(2)); fs.rmSync(join(store, process.argv[4])); process.exit(); }
log(['start', process.env.NO_BROWSER ?? '']);
if (at > 0) log(['patch', ...JSON.parse(fs.readFileSync(process.argv[at + 1], 'utf8')).filter(row => row.disabled).map(row => row.id)]);
let model = 'a';
const levels = { a: ['low', 'max'], b: ['off'], c: [] };
const select = (id, category, currentValue, values) => ({ id, category, type: 'select', name: id, currentValue, options: values.map(value => ({ value, name: value })) });
const configOptions = () => [select('model', 'model', model, ['a', 'b', 'c']), ...(levels[model].length ? [select('effort', 'thought_level', levels[model][0], levels[model])] : [])];
require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
  const { id, method, params } = JSON.parse(line);
  log([method]);
  let result = {};
  if (method === 'initialize') result = { protocolVersion: 1, agentCapabilities: { sessionCapabilities: { list: {} } } };
  if (method === 'session/new') { fs.writeFileSync(join(store, 'one'), params.cwd); result = { sessionId: 'one', configOptions: configOptions() }; }
  if (method === 'session/set_config_option') { model = params.value; result = { configOptions: configOptions() }; }
  if (method === 'session/list') result = { sessions: fs.readdirSync(store).map(sessionId => ({ sessionId, cwd: fs.readFileSync(join(store, sessionId), 'utf8') })) };
  if (id !== undefined) process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, result }) + '\n');
});
`;

for (const backend of ['acp:dsh', 'acp:opencode', 'acp:custom']) {
  test(`${backend}: levels of every model where trying them is safe, and no session left in the list`, { skip: process.platform === 'win32' }, async t => {
    const dataRoot = mkdtempSync(join(tmpdir(), 'agent-discovery-cli-')), cli = join(dataRoot, 'cli.cjs');
    const hub = new HostHub({ dataRoot, load: async () => vendor, peers: [] });
    t.after(async () => { await hub.dispose(); rmSync(dataRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }); });
    writeFileSync(cli, CLI);
    chmodSync(cli, 0o755);
    let id = backend;
    if (backend === 'acp:custom') ({ id } = await hub.addCustomAgent({ label: 'Mine', command: cli, args: [] }));
    else await hub.setBackendPath(id, cli);
    const menu = await hub.discoverMenu(id);
    assert.deepEqual(ids(menu.models.options), ['a', 'b', 'c']);
    assert.deepEqual(menu.models.options.map(row => row.efforts && ids(row.efforts)),
      backend === 'acp:custom' ? [undefined, undefined, undefined] : [['low', 'max'], ['off'], []]);
    const log = () => readFileSync(join(dataRoot, 'log'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.ok(!log().some(([method]) => /prompt|authenticate/.test(method)));
    assert.deepEqual(log().find(([what]) => what === 'start'), ['start', 'true']);
    await until(() => readdirSync(join(dataRoot, 'menu-probe')).length === 0);
    if (backend === 'acp:opencode') assert.ok(!existsSync(join(dataRoot, 'sessions', 'one')));
    if (backend === 'acp:dsh') assert.deepEqual(log().find(([what]) => what === 'patch'), ['patch', 'session-projection-cache']);
    if (backend === 'acp:dsh') assert.ok(!existsSync(join(dataRoot, 'sessions', 'one')), 'never in the person\'s own store');
    await hub.list({ only: [id], refresh: true });
    assert.deepEqual(await hub.sessions(id), []);
  });
}

function nativeDsh(llm) {
  const { driver } = mountDshPeer({ on() {}, get: name => ({ llm, sessionController: { create() { throw new Error('opened a session'); } } })[name] }, { getPeers: () => ({}), wanted: () => false });
  return driver;
}

test('native DSH answers from its own registry with provider/model ids and levels per model', async t => {
  const llm = {
    listProviders: () => [{ id: 'official', name: 'DeepSeek' }, { id: 'down', name: 'Down' }],
    listModels: async provider => { if (provider === 'down') throw new Error('offline'); return [{ id: 'lab/one', name: 'One' }, { id: 'two', name: 'Two' }]; },
    resolveModelInfo: async (_provider, id) => (id === 'two' ? {} : { reasoning: { efforts: [{ id: 'max', name: 'Max' }] } }),
  };
  const { ask } = fixture(t, { peers: [nativeDsh(llm)] });
  const { result } = await ask('dsh');
  assert.deepEqual(result.models.options, [
    { id: 'official/lab/one', label: 'One', group: 'official', groupName: 'DeepSeek', efforts: [{ id: 'max', label: 'Max' }] },
    { id: 'official/two', label: 'Two', group: 'official', groupName: 'DeepSeek', efforts: [] },
  ]);
  assert.deepEqual(ids(result.modes.options), ['default', 'bypassPermissions']);
  llm.listModels = async () => { throw new Error('offline'); };
  assert.equal((await ask('dsh')).error.code, 'model-list-failed');
  llm.listProviders = () => [];
  assert.equal((await ask('dsh')).error.code, 'login-required');
});

test('one DSH provider that hangs, or a model without details, does not cost the other models', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const asked = nativeDsh({
    listProviders: () => [{ id: 'stuck', name: 'Stuck' }, { id: 'ok', name: 'OK' }],
    listModels: provider => (provider === 'stuck' ? new Promise(() => {}) : Promise.resolve([{ id: 'one', name: 'One' }, { id: 'two', name: 'Two' }])),
    resolveModelInfo: async (_provider, id) => { if (id === 'two') throw new Error('gone'); return {}; },
  }).menu();
  await new Promise(resolve => setImmediate(resolve));
  t.mock.timers.tick(10_000);
  const { models } = await asked;
  assert.deepEqual(models.options.map(({ id, efforts }) => [id, efforts]), [['ok/one', []], ['ok/two', undefined]]);
});

/** Two hubs that only know each other through a phone; `cut(n)` takes one off it. */
async function mesh(t, here = {}, there = {}) {
  const a = fixture(t, { peers: [], ...here }), b = fixture(t, { peers: [], Hub: BridgeHub, ...there }), phone = new Node('phone');
  const cuts = [a, b].map(({ hub }) => {
    let up = true, mine, theirs;
    const over = to => frame => { const text = JSON.stringify(frame); setImmediate(() => up && to().receive(JSON.parse(text))); };
    mine = phone.link(hub.node.id, over(() => theirs));
    theirs = hub.node.link(phone.id, over(() => mine));
    return () => { up = false; mine.down(); theirs.down(); };
  });
  t.after(() => cuts.forEach(cut => cut()));
  await b.hub.list();
  await until(() => a.hub.rooms.others.agents().length > 0);
  return { a, b, cut: n => cuts[n](), at: `@${b.hub.rooms.self}` };
}

test('an agent behind another device answers with the same lists, long ones too', async t => {
  const { a, b, at } = await mesh(t);
  const direct = (await b.ask('codex')).result;
  assert.deepEqual((await a.ask('codex' + at)).result, direct);
  assert.equal(b.opened.length, 1);
  assert.equal(a.opened.length, 0);
  const open = b.module.claudeBackend.open;
  const many = Array.from({ length: 900 }, (_, n) => ({ ...option(`model-${n}`), description: 'd'.repeat(600), secret: '/home/someone' }));
  b.module.claudeBackend.open = async (...args) => { const session = await open(...args); session.capabilities.models.list = async () => many; return session; };
  const { result } = await a.ask('claude' + at);
  assert.deepEqual(ids(result.models.options), ids(many));
  assert.equal(result.models.options[0].description.length, 500);
  assert.doesNotMatch(JSON.stringify(result), /someone/);
});

test('a list too long for the other device loses its descriptions first, then its last models', async t => {
  const { a, b, at } = await mesh(t);
  const serve = (backend, count, levels) => {
    const { open } = b.module[backend];
    b.module[backend].open = async (...args) => {
      const session = await open(...args);
      session.capabilities.models.list = async () => Array.from({ length: count }, (_, n) => option(`model-${n}`));
      session.capabilities.effort.forModel = () => ({ levels });
      return session;
    };
  };
  serve('codexBackend', 1000, [1, 2, 3, 4].map(n => ({ ...option(`l${n}`), description: 'd'.repeat(300) })));
  const { models } = (await a.ask('codex' + at)).result;
  assert.equal(models.options.length, 1000);
  assert.deepEqual(models.options[999].efforts, [1, 2, 3, 4].map(n => option(`l${n}`)));
  serve('claudeBackend', 1000, Array.from({ length: 32 }, (_, n) => ({ id: `l${n}`, label: 'x'.repeat(200) })));
  const cut = (await a.ask('claude' + at)).result.models.options;
  assert.ok(cut.length > 50 && cut.length < 1000, `${cut.length} models`);
  assert.equal(cut.at(-1).id, `model-${cut.length - 1}`);
  assert.equal(cut.at(-1).efforts.length, 32);
});

test('a request id used again leaves no list behind once the device is forgotten', async t => {
  const { a, b } = await mesh(t);
  b.module.codexBackend.open = (open => async (...args) => {
    const session = await open(...args);
    session.capabilities.models.list = async () => Array.from({ length: 200 }, (_, n) => ({ ...option(`model-${n}`), description: 'd'.repeat(200) }));
    return session;
  })(b.module.codexBackend.open);
  const held = () => [...b.hub.node.feeds.keys()].filter(name => name.includes('/body/')).length;
  for (let n = 0; n < 3; n++) a.hub.node.send(b.hub.node.id, { menu: 'same', agent: 'codex' });
  await until(() => held() === 3);
  b.hub.rooms.others.dispose();
  assert.equal(held(), 0);
});

test('a failure is not told to the run that took the place of the one that asked', async t => {
  const { a, b, at } = await mesh(t), gate = Promise.withResolvers(), told = [];
  let asked = false;
  b.module.codexBackend.open = async () => { asked = true; await gate.promise; };
  const waiting = a.ask('codex' + at);
  await until(() => asked);
  const { others } = b.hub.rooms, { node } = b.hub, { send } = node;
  others.nodeOf = () => 'its-next-run';
  node.send = (to, body) => { told.push(body); return send.call(node, to, body); };
  const here = assert.rejects(b.hub.discoverMenu('codex'), { code: 'model-list-failed' });
  gate.reject(new Error('broken'));
  await here;
  await delay(50);
  assert.deepEqual(told.filter(body => body.menuOf), []);
  a.hub.rooms.others.dispose();
  assert.equal((await waiting).error.code, 'device-away');
});

test('a device behind another one passes on only the code of a failure', async t => {
  const { a, at } = await mesh(t, {}, { over: { codex: { open: async () => { throw new Error('/home/someone is broken'); } } } });
  const { error } = await a.ask('codex' + at);
  assert.equal(error.code, 'model-list-failed');
  assert.doesNotMatch(error.message, /someone/);
  assert.equal((await a.ask('nobody' + at)).error.code, 'unknown-backend');
  assert.equal((await a.ask('codex@gone')).error.code, 'device-away');
});

test('an older device is refused at once, and one that leaves ends the wait', async t => {
  const gate = Promise.withResolvers();
  const { a, b, cut, at } = await mesh(t);
  const asked = b.module.codexBackend.open;
  b.module.codexBackend.open = async (...args) => { await gate.promise; return asked(...args); };
  const waiting = a.ask('codex' + at);
  await delay(50);
  cut(1);
  assert.equal((await waiting).error.code, 'device-away');
  gate.resolve();
});

test('a device without the feature is never sent the request', async t => {
  const { a, b, at } = await mesh(t);
  const { others } = a.hub.rooms, supports = others.supports;
  others.supports = (host, feature) => feature !== 'menus' && supports.call(others, host, feature);
  assert.equal((await a.ask('codex' + at)).error.code, 'unsupported');
  assert.equal(b.opened.length, 0);
});

test('what another device sends is cut to size and shape', async t => {
  const { a, b, at } = await mesh(t);
  const reply = async text => {
    const send = b.hub.node.send;
    b.hub.node.send = (to, body) => send.call(b.hub.node, to, body.menuOf ? { menuOf: body.menuOf, ...text } : body);
    try { return await a.ask('codex' + at); } finally { b.hub.node.send = send; }
  };
  const rows = Array.from({ length: 5000 }, (_, n) => ({ id: `m${n}`, label: 7, current: true }));
  const { result } = await reply({ text: JSON.stringify({ models: { options: [null, { id: 'x'.repeat(300) }, ...rows], current: 'm1' }, modes: 'no', account: 'someone' }) });
  assert.ok(result.models.options.length <= 1000);
  assert.deepEqual(result.models.options[0], { id: 'm0', label: 'm0' });
  assert.deepEqual([result.modes, result.effort, Object.keys(result).length], [{ options: [] }, { levels: [] }, 3]);
  assert.equal((await reply({ text: 'not json' })).error.code, 'model-list-failed');
  assert.equal((await reply({ failed: 'rm -rf' })).error.code, 'model-list-failed');
  assert.equal((await reply({ content: { ref: 'abc', length: 1e9 } })).error.code, 'model-list-failed');
});

test('a long text that exceeds what it announced is dropped while it arrives', async t => {
  const a = new Node('a'), b = new Node('b');
  let there; const here = a.link('b', frame => setImmediate(() => there.receive(frame)));
  there = b.link('a', frame => setImmediate(() => here.receive(frame)));
  const reader = new PeerBodies(a), feed = b.feed('to/a/body/x');
  t.after(() => { reader.dispose(); here.down(); there.down(); });
  for (let n = 0; n < 50; n++) feed.append('y'.repeat(4000));
  await assert.rejects(reader.read('b', { ref: 'x', length: 5000 }), /something else than the text/);
  for (let n = 0; n < 5; n++) b.feed('to/a/body/odd').append({ n });
  await assert.rejects(reader.read('b', { ref: 'odd', length: 5000 }), /something else than the text/);
});
