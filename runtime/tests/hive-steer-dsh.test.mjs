// Another agent reaches a DSH session while it works: a real `dsh --profile acp` under a real hub, in a temporary
// DSH_HOME, with a model that only does what it is told (fixtures/dsh-fake-model.mjs). Skipped where there is no dsh.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as pause } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { DshLines } from '../agent-host/lib/agents/dsh-line.js';
import { createWebHive } from '../agent-host/lib/web-hive.js';

const dsh = (() => { try { return realpathSync(execFileSync('which', ['dsh'], { encoding: 'utf8' }).trim()); } catch { return undefined; } })();
const options = { skip: !dsh && 'no dsh here', timeout: 60_000 };
const vendor = await import('../agent-host/lib/vendor/agent-backends/agent-backends.mjs');

async function until(check, what, ms = 20_000) {
  for (const end = Date.now() + ms; Date.now() < end; await pause(20)) { const value = await check(); if (value) return value; }
  throw new Error(`timed out waiting for ${what}`);
}

async function stage(t, { wrap = '', idleMs } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'hive-steer-dsh-')), bin = join(root, 'bin'), log = join(root, 'log'), patch = join(root, 'fake.yml');
  const dirs = { HOME: join(root, 'home'), DSH_HOME: join(root, 'home', '.dsh') };
  for (const dir of [bin, dirs.HOME, join(root, 'work'), join(root, 'data')]) mkdirSync(dir, { recursive: true });
  writeFileSync(log, '');
  writeFileSync(patch, JSON.stringify([{ id: 'acp', config: { provider: 'fake', model: 'm' } },
    { insert: [{ id: 'fake-model', name: fileURLToPath(new URL('./fixtures/dsh-fake-model.mjs', import.meta.url)), config: { dsh, log } }] }]));
  writeFileSync(join(bin, 'dsh'), `#!/bin/sh\n${wrap}\n[ "$1" = --profile ] && { echo "$@" >> ${root}/args; exec ${dsh} "$@" --patch ${patch}; }\nexec ${dsh} "$@"\n`);
  chmodSync(join(bin, 'dsh'), 0o755);
  const delta = { ...dirs, PATH: `${bin}:${process.env.PATH}` }, env = { ...process.env, ...delta };
  const me = { asked: [], got: [] };
  const mine = {
    // As a WebDSH that is not open: DSH is run over ACP then.
    available: () => false,
    owns: key => key === 'dsh/me', agents: async () => [{ id: 'dsh', label: 'Me' }], sessions: () => [mine.describe()],
    describe: () => ({ key: 'dsh/me', agent: 'dsh', label: 'Me', cwd: root, busy: false }), idle: () => true,
    read: () => me.asked.map((text, id) => ({ id: `${id}`, who: 'asked', own: true, text })),
    async deliver(key, id, text) { me.got.push(text); setImmediate(() => { hub.peers.started(key); hub.peers.took(key, id); hub.peers.ended(key); }); return { accepted: true }; },
    stop() {},
  };
  const warnings = [], logger = { warn: text => warnings.push(text), debug() {}, info() {}, error: text => warnings.push(text) };
  const hub = new AgentHub({ dataRoot: join(root, 'data'), logger, peers: [mine], ...(idleMs === undefined ? {} : { idleMs }),
    load: async () => ({ ...vendor, ACP_PRESETS: [] }),
    cliEnv: { lastResolvedAt: 1, resolve: async () => ({ env }), cachedEnv: () => env, cachedDelta: () => delta, invalidate() {} } });
  t.after(async () => { await hub.dispose(); rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }); });
  const key = await hub.start({ backendId: 'acp:dsh', target: { kind: 'create', cwd: join(root, 'work') } });
  const events = [];
  const view = hub.attach(key, message => { if (message.op === 'events') events.push(...message.events); });
  // The last line may still be being written.
  const facts = () => readFileSync(log, 'utf8').split('\n').slice(0, -1).map(line => JSON.parse(line));
  const s = {
    root, hub, key, events, view, me, warnings, facts,
    row: () => hub.peers.describe(key),
    prompt: text => hub.submit(key, { text, clientMessageId: `own-${text}` }),
    fact: (what, check) => until(() => facts().find(check), what),
    async send(message, more = {}) {
      if (more.mode === 'interrupt') { me.asked.push('Stop it and ask at once.'); more = { ...more, quote: 'Stop it and ask at once.' }; }
      const said = await hub.peers.call('dsh/me', 'send', { to: key, message, ...more });
      hub.peers.ended('dsh/me'); hub.peers.rested('dsh/me'); // its turn is over: it waits for the answer
      return said;
    },
    answered: word => until(() => me.got.some(text => text.includes(`ANSWER[${word}]`)), `the answer ${word}`),
    idle: () => until(() => hub.peers.describe(key)?.busy === false && !events.slice(events.findLastIndex(({ type }) => type === 'turn.start')).every(({ type }) => type !== 'turn.end'), 'rest'),
    stop: () => { const { instanceId, activeTurn } = hub.attach(key, () => {}, { snapshot: true }); return hub.cancel(key, 'user', { instanceId, turnToken: activeTurn?.turnToken }); },
    at: check => facts().findIndex(check),
  };
  return s;
}
/** The same with a real `dsh web` instead, which the plugin of WebDSH (or of Desktop) joins to the host. */
async function webStage(t, { desktop = false } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'hive-steer-web-')), log = join(root, 'log'), home = join(root, 'home'), dataRoot = join(root, 'data'), patch = join(root, 'fake.yml');
  for (const dir of [home, join(root, 'work'), dataRoot]) mkdirSync(dir, { recursive: true });
  writeFileSync(log, '');
  const hive = createWebHive(dataRoot), me = { asked: [], got: [] };
  const mine = {
    owns: key => key === 'dsh-desktop/me', agents: async () => [{ id: 'me', label: 'Me' }], sessions: () => [mine.describe()],
    describe: () => ({ key: 'dsh-desktop/me', agent: 'me', label: 'Me', cwd: root, busy: false }), idle: () => true,
    read: () => me.asked.map((text, id) => ({ id: `${id}`, who: 'asked', own: true, text })),
    async deliver(key, id, text) { me.got.push(text); setImmediate(() => { hub.peers.started(key); hub.peers.took(key, id); hub.peers.ended(key); }); return { accepted: true }; },
    stop() {},
  };
  const hub = new AgentHub({ dataRoot, peers: [mine, hive.driver], load: async () => ({ ...vendor, ACP_PRESETS: [] }) });
  await hive.start(hub);
  const [{ insert: [plugin] }] = JSON.parse(readFileSync(hive.patch, 'utf8'));
  writeFileSync(patch, JSON.stringify([{ id: 'agent-default-model', config: { provider: 'fake', model: 'm' } },
    { insert: [{ ...plugin, config: { ...plugin.config, desktop } }, { id: 'fake-model', name: fileURLToPath(new URL('./fixtures/dsh-fake-model.mjs', import.meta.url)), config: { dsh, log } }] }]));
  const boot = () => spawn(dsh, ['web', '--patch', patch, '--host', '127.0.0.1', '--port', '0', '--no-open'],
    { cwd: join(root, 'work'), env: { ...process.env, HOME: home, DSH_HOME: join(home, '.dsh') }, stdio: 'ignore' });
  let web = boot();
  const end = async () => {
    const ending = web;
    if (ending.exitCode !== null || ending.signalCode !== null) return;
    const gone = new Promise(resolve => ending.once('exit', resolve)), force = setTimeout(() => ending.kill('SIGKILL'), 5000);
    ending.kill();
    await gone;
    clearTimeout(force);
  };
  t.after(async () => {
    await end();
    await hive.close(); await hub.dispose(); rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
  });
  const agent = desktop ? 'dsh-desktop' : 'dsh';
  await until(async () => (await hive.driver.agents()).some(({ id }) => id === agent), 'the plugin');
  const key = await hub.peers.open(agent, join(root, 'work'));
  const facts = () => readFileSync(log, 'utf8').split('\n').slice(0, -1).map(line => JSON.parse(line));
  return {
    root, hub, key, me, facts, row: () => hub.peers.describe(key),
    prompt: text => hive.driver.deliver(key, `own-${text}`, text, []),
    fact: (what, check) => until(() => facts().find(check), what),
    async send(message, more = {}) {
      if (more.mode === 'interrupt') { me.asked.push('Stop it and ask at once.'); more = { ...more, quote: 'Stop it and ask at once.' }; }
      await hub.peers.call('dsh-desktop/me', 'send', { to: key, message, ...more });
      hub.peers.ended('dsh-desktop/me'); hub.peers.rested('dsh-desktop/me');
    },
    answered: word => until(() => me.got.some(text => text.includes(`ANSWER[${word}]`)), `the answer ${word}`),
    idle: () => until(() => hub.peers.describe(key)?.busy === false, 'rest'),
    stop: () => hive.driver.stop(key), deliver: hive.driver.deliver, hive,
    async restart() {
      await end();
      await until(() => !hive.driver.available(), 'DSH gone');
      web = boot();
      await until(() => hive.driver.available(), 'the plugin');
    },
    /** As the page of WebDSH does when the person opens a conversation and writes to it. */
    async type(text) { writeFileSync(join(root, 'open'), JSON.stringify({ id: key.split('/')[1], text })); },
    at: check => facts().findIndex(check),
  };
}
/** What the App is shown over ACP: turns that open and close in order, and the message where it was read. */
function wellFormed({ events }, word) {
  if (!events) return;
  let open;
  for (const { type, turn, parentCallId } of events) {
    if (parentCallId !== undefined) continue;
    if (type === 'turn.start') { assert.equal(open, undefined, `turn ${turn} starts inside ${open}`); open = turn; }
    if (type === 'turn.end') { assert.equal(turn, open, `turn ${turn} ends, ${open} is open`); open = undefined; }
  }
  assert.equal(open, undefined, 'the last turn is over');
  const shown = events.filter(({ type, text }) => type === 'user.message' && text.includes(`PEER[${word}]`));
  assert.deepEqual(shown.map(({ id }) => id.startsWith('peer-')), [true]);
}
const opened = s => until(() => s.row()?.modes?.includes('steer'), 'the line');

for (const [host, open] of [['ACP', stage], ['WebDSH', webStage]]) {
  test(`${host}: a tool that is done is not shown as running while the turn goes on`, options, async t => {
    const s = await open(t);
    await opened(s);
    await s.prompt('LONG 1 THINK');
    await until(() => s.row().doing?.name, 'the tool');
    await s.fact('the end of the tool', ({ result }) => /root-slept/.test(result));
    await pause(500); // the model thinks for two seconds
    assert.equal(s.row().doing, undefined);
    assert.equal(s.row().busy, true);
    assert.equal(s.at(({ end }) => end), -1, 'the turn goes on');
    await s.idle();
  });
}

for (const [host, open] of [['ACP', stage], ['WebDSH', webStage]]) for (const mode of ['steer', 'interrupt']) {
  test(`${host}, ${mode}: root waits for a subagent; it is answered and the subagent goes on`, options, async t => {
    const s = await open(t);
    await opened(s);
    await s.prompt('SUBAGENT');
    await s.fact('the child at work', ({ who, call }) => who === 'child' && call === 'bash');
    await s.send('PEER[one]', { mode });
    await s.answered('one');
    assert.equal(s.at(({ result }) => /child-slept/.test(result)), -1, 'it was answered while the child still worked');
    await s.fact('the child done', ({ who, said }) => who === 'child' && said === 'child done');
    await s.idle();
    wellFormed(s, 'one');
  });

  test(`${host}, ${mode}: during a long tool call`, options, async t => {
    const s = await open(t);
    await opened(s);
    await s.prompt('LONG 3');
    await until(() => s.row().doing?.name, 'the tool');
    assert.ok(Date.now() - s.row().doing.since < 3000);
    await s.send('PEER[two]', { mode });
    await s.answered('two');
    await s.idle();
    wellFormed(s, 'two');
    assert.equal(s.row().doing, undefined);
    const slept = s.at(({ result }) => /root-slept/.test(result)), heard = s.at(({ heard: text }) => /PEER\[two\]/.test(text));
    if (mode === 'steer') assert.ok(slept >= 0 && slept < heard, 'the tool ran to its end'); else assert.equal(slept, -1, 'the tool was cut short');
  });

  test(`${host}, ${mode}: a goal runs round after round and goes on`, options, async t => {
    const s = await open(t);
    await opened(s);
    await s.prompt('GOAL');
    await s.fact('round two', ({ heard, from }) => from === 'goal' && /Round: 2/.test(heard));
    await s.send('PEER[three]', { mode });
    await s.answered('three');
    await s.fact('the last round', ({ heard, from }) => from === 'goal' && /Round: 5/.test(heard));
    await s.idle();
    wellFormed(s, 'three');
    assert.equal(s.facts().filter(({ goal }) => goal === 'resume').length, mode === 'interrupt' ? 1 : 0);
  });
}

test('the person stops it: what was not read comes back, and is not lost', options, async t => {
  const s = await stage(t);
  await opened(s);
  const dropped = [], { peers } = s.hub, was = peers.dropped.bind(peers);
  peers.dropped = (key, id, reason, unknown) => { dropped.push({ id, unknown }); return was(key, id, reason, unknown); };
  await s.prompt('LONG 20');
  await until(() => s.row().doing, 'the tool');
  await s.send('PEER[four]');
  await s.stop();
  await until(() => dropped.length === 1, 'the message back');
  assert.ok(!dropped[0].unknown, 'it is certain that it was not read');
  await s.idle();
  assert.equal(s.at(({ heard }) => /PEER\[four\]/.test(heard)), -1);
  assert.equal(s.events.filter(({ type }) => type === 'turn.end').at(-1).reason.kind, 'interrupted');
});

test('a goal that goes on after its prompt was answered is at work: not closed as idle, and it can be stopped', options, async t => {
  const s = await stage(t, { idleMs: 0 });
  await opened(s);
  await s.prompt('GOAL');
  await until(() => s.events.some(({ type }) => type === 'turn.end'), 'the answer to the prompt');
  s.view.detach();
  await s.fact('round two', ({ heard, from }) => from === 'goal' && /Round: 2/.test(heard));
  assert.equal(s.row()?.busy, true);
  assert.equal((await s.stop()).outcome, 'confirmed');
  await s.fact('the pause', ({ goal }) => goal === 'pause');
  const rounds = () => s.facts().filter(({ from }) => from === 'goal').length, then = rounds();
  await pause(2500);
  assert.equal(rounds(), then, 'no further round');
  assert.ok(!s.row()?.busy);
});

test('a stop during an interrupt stands: the goal stays paused', options, async t => {
  const s = await stage(t);
  await opened(s);
  await s.prompt('GOAL');
  await s.fact('round two', ({ heard, from }) => from === 'goal' && /Round: 2/.test(heard));
  await until(() => s.row().doing, 'the tool');
  await s.send('PEER[five]', { mode: 'interrupt' });
  await s.stop();
  await s.idle();
  await pause(1500);
  assert.equal(s.facts().filter(({ goal }) => goal === 'resume').length, 0);
});

const queues = async s => {
  assert.equal(s.row().modes, undefined);
  await s.prompt('LONG 1');
  await s.send('PEER[six]');
  await s.answered('six');
  const slept = s.at(({ result }) => /root-slept/.test(result)), heard = s.at(({ heard: text }) => /PEER\[six\]/.test(text));
  assert.ok(slept >= 0 && slept < heard, 'the tool ran to its end, and the message came after it');
};

test('a DSH that refuses --patch starts without it, and can only queue', options, async t => {
  const s = await stage(t, { wrap: '[ "$3" = --patch ] && { echo "unknown option --patch" >&2; exit 2; }' });
  await queues(s);
  assert.match(s.warnings.join(), /starts only without the hive's plugin/);
});

test('a plugin that does not load leaves a plain session, which can only queue', options, async t => {
  await queues(await stage(t, { wrap: 'unset DSH_GO_LINE' }));
});

test('a line that breaks leaves the session at work, which can only queue', options, async t => {
  const lines = [], { lend } = DshLines.prototype;
  DshLines.prototype.lend = async function () { const line = await lend.call(this); lines.push(line); return line; };
  t.after(() => { DshLines.prototype.lend = lend; });
  const s = await stage(t);
  await opened(s);
  lines[0].release(); // its token is not known any more, so it cannot come back
  lines[0].cut();
  await queues(s);
});

test('a line that breaks for a moment comes back, and what it carried is settled once', options, async t => {
  const lines = [], { lend } = DshLines.prototype;
  DshLines.prototype.lend = async function () { const line = await lend.call(this); lines.push(line); return line; };
  t.after(() => { DshLines.prototype.lend = lend; });
  const s = await stage(t), settled = [], { peers } = s.hub;
  for (const op of ['took', 'dropped']) { const was = peers[op].bind(peers); peers[op] = (key, id, ...rest) => { if (key === s.key && id?.startsWith('peer-')) settled.push(op); return was(key, id, ...rest); }; }
  await opened(s);
  await s.prompt('LONG 2');
  await until(() => s.row().doing, 'the tool');
  await s.send('PEER[nine]');
  await pause(200);
  lines[0].cut();
  assert.equal(s.row().modes, undefined);
  await opened(s);
  await s.answered('nine');
  await s.idle();
  assert.deepEqual(settled, ['took']);
});

test('a line is for its own session: an unknown token is turned away, and nothing secret is on the command line', options, async t => {
  const s = await stage(t);
  await opened(s);
  const args = readFileSync(join(s.root, 'args'), 'utf8').trim().split('\n').find(line => line.includes('--patch'));
  assert.match(args, /^--profile acp --patch \S+patch\.yml$/);
  const dir = join(s.root, 'data', 'dsh-line');
  assert.deepEqual(readFileSync(join(dir, 'patch.yml'), 'utf8').match(/token|port/g), null);
  await until(() => readdirSync(dir).length === 1, 'the private file gone');
  const lines = new DshLines(join(s.root, 'other')), line = await lines.lend();
  t.after(() => lines.close());
  const { port } = JSON.parse(readFileSync(line.file, 'utf8'));
  const socket = connect(port, '127.0.0.1', () => socket.write('{"token":"guess"}\n'));
  let said = '';
  socket.on('data', chunk => { said += chunk; }).on('error', () => {});
  await new Promise(resolve => socket.on('close', resolve));
  assert.equal(said, '');
  assert.equal(line.used, false);
});

test('Desktop: reached through its own plugin, and stopped by the person', options, async t => {
  const s = await webStage(t, { desktop: true });
  await opened(s);
  const dropped = [], { peers } = s.hub, was = peers.dropped.bind(peers);
  peers.dropped = (key, id, reason, unknown) => { dropped.push({ id, unknown }); return was(key, id, reason, unknown); };
  await s.prompt('LONG 3');
  await until(() => s.row().doing, 'the tool');
  await s.send('PEER[seven]');
  await s.answered('seven');
  await s.idle();
  await s.prompt('LONG 20');
  await until(() => s.row().doing, 'the tool');
  await s.send('PEER[eight]');
  await pause(300); // it is with DSH
  await s.stop();
  await until(() => dropped.length === 1, 'the message back');
  assert.ok(!dropped[0].unknown);
  await s.idle();
  assert.equal(s.at(({ heard }) => /PEER\[eight\]/.test(heard)), -1);
});

test('WebDSH: what reaches it while the person stops it does not start it again', options, async t => {
  const s = await webStage(t);
  await opened(s);
  await s.prompt('LONG 20');
  await until(() => s.row().doing, 'the tool');
  await Promise.all([s.send('PEER[ten]'), s.stop()]);
  await s.idle();
  await pause(1000);
  assert.equal(s.at(({ heard }) => /PEER\[ten\]/.test(heard)), -1);
});

test('WebDSH: what is taken back before it is submitted does not run', options, async t => {
  const s = await webStage(t);
  await opened(s);
  let asked = 0;
  for (const mode of [undefined, 'steer', 'interrupt']) {
    asked = 0;
    // Wanted when the host sends it on, and no more when DSH is about to take it.
    const result = await s.deliver(s.key, `peer-late-${mode}`, 'PEER[late]', [], () => asked++ === 0, mode);
    assert.equal(result.accepted, false);
    assert.equal(asked, 2);
  }
  await pause(500);
  assert.equal(s.at(({ heard }) => /PEER\[late\]/.test(heard)), -1);
});

test('WebDSH: after a restart a conversation is in the hive again once the person opens it, until it leaves', options, async t => {
  const s = await webStage(t);
  await opened(s);
  await s.prompt('before');
  await s.idle();
  await s.restart();
  await pause(1000);
  assert.equal(s.row(), undefined, 'nothing is opened for it');
  await s.type('LIST PEERS');
  await opened(s);
  await s.fact('the tool used', ({ result }) => result?.includes(`You are ${s.key}`));
  await s.idle();
  assert.ok((await s.hive.driver.read(s.key)).some(({ text }) => text === 'before'), 'readable from where it was');
  await s.hive.driver.leave(s.key);
  await s.type('LIST PEERS');
  await s.fact('no such tool', ({ said }) => said === 'no peers here');
  await s.restart();
  await s.type('LIST PEERS');
  await until(() => s.facts().filter(({ said }) => said === 'no peers here').length === 2, 'still no such tool');
  assert.equal(s.row(), undefined);
});
