// Files that go along with a message (peer-files.js): between real nodes, directly and over a relay
// that only passes frames on. What arrives is what was offered, or nothing is kept.
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { appendFile, mkdir, readdir, readFile, rename, rm, symlink, utimes, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { createAgentCommands, runAgentCommand } from '../agent-host/lib/agents/commands.js';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { HAND_LIMITS, PeerFiles, safeName } from '../agent-host/lib/agents/peer-files.js';
import { sizeOf } from '../agent-host/lib/hive/feed.js';
import { Node } from '../agent-host/lib/hive/node.js';

const MiB = 1024 * 1024;
const tick = () => new Promise(resolve => setImmediate(resolve));
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
async function until(check) {
  for (const end = Date.now() + 10_000; !check();) {
    assert(Date.now() < end, `timed out waiting for ${check}`);
    await tick();
  }
}

/** A wire that carries JSON, in order; `change(frame, from)` may alter what passes, or drop it by returning nothing. */
function connect(a, b, change = frame => frame) {
  let up = true;
  const out = (from, other) => frame => {
    const sent = JSON.stringify(frame);
    setImmediate(() => {
      const arrived = up && change(JSON.parse(sent), from.id);
      if (arrived) other().receive(arrived);
    });
  };
  const left = a.link(b.id, out(a, () => right)), right = b.link(a.id, out(b, () => left));
  return () => { up = false; left.down(); right.down(); };
}

function folder(t) {
  const root = mkdtempSync(join(tmpdir(), 'hive-files-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}

async function host(t, id) {
  const root = folder(t), dataRoot = join(root, 'data'), work = join(root, 'work');
  await mkdir(dataRoot);
  await mkdir(work);
  const node = new Node(id), files = new PeerFiles({ node, dataRoot });
  t.after(() => files.dispose());
  const put = async (name, bytes) => { await writeFile(join(work, name), bytes); return name; };
  return { node, files, dataRoot, work, put, kept: () => readdir(join(dataRoot, 'handoff')).catch(() => []) };
}

/** A and B, which only know each other over R. */
async function relayed(t, change) {
  const a = await host(t, 'A'), b = await host(t, 'B'), relay = new Node('R', { may: (_, feed) => /^[^/]+\/(hive$|talk$|t\/|to\/)/.test(feed) });
  const cutA = connect(a.node, relay, change), cutB = connect(b.node, relay);
  await until(() => b.node.reaches('A') && a.node.reaches('B'));
  return { a, b, relay, cutA, cutB };
}
const heldBy = feeds => [...feeds].reduce((sum, feed) => sum + [...feed.entries.values()].reduce((bytes, entry) => bytes + sizeOf(entry), 0), 0);
/** Every `data` frame of a file window, with its entries. */
const pieces = change => (frame, from) => (frame[0] === 'data' && from === 'A' && frame[2]?.some(([, body]) => typeof body === 'string') ? change(frame) : frame);

test('files of every size arrive over a relay as they were, with their path, and the sender learns it', async t => {
  const { a, b } = await relayed(t);
  const sent = { 'empty.txt': Buffer.alloc(0), 'small.md': Buffer.from('# 你好\n'), 'edge.bin': randomBytes(256 * 1024), '成果 报告.zip': randomBytes(300_001) };
  for (const [name, bytes] of Object.entries(sent)) await a.put(name, bytes);
  const offered = await a.files.offer('B', Object.keys(sent), a.work);
  assert.deepEqual(offered.map(({ name, size, sha256 }) => [name, size, sha256]), Object.entries(sent).map(([name, bytes]) => [name, bytes.length, sha(bytes)]));
  assert.deepEqual(offered.map(({ mediaType }) => mediaType), ['text/plain', 'text/markdown', 'application/octet-stream', 'application/zip']);
  const taken = await b.files.take('A', JSON.parse(JSON.stringify(offered)));
  for (const { ref, name, path, ...rest } of taken) {
    assert.equal(path, join(b.dataRoot, 'handoff', ref, name));
    assert.deepEqual(await readFile(path), sent[name]);
    assert.equal(a.files.stored('C', { stored: ref, sha256: rest.sha256 }), undefined, 'not the host it went to');
    assert.equal(a.files.stored('B', { stored: ref, sha256: sha('other') }), undefined, 'not what was sent');
    assert.equal(a.files.stored('B', { stored: ref, sha256: rest.sha256 })?.name, name);
  }
  assert.equal([...a.node.feeds.keys()].filter(name => name.includes('/body/')).length, 0, 'nothing stays offered');
  assert.equal((await b.kept()).length, 4);
});

test('20 MiB over a relay: nobody on the way holds more than a part, and messages do not wait for it', async t => {
  const { a, b, relay } = await relayed(t), bytes = randomBytes(20 * MiB);
  const heard = [];
  b.node.onMessage = (_, body) => { heard.push(body); };
  b.node.listen('A');
  await a.put('big.bin', bytes);
  const offered = await a.files.offer('B', ['big.bin'], a.work);
  let most = { relay: 0, sender: 0 }, over = false, sent = 0, during = 0;
  const taking = b.files.take('A', offered).finally(() => { over = true; });
  while (!over) {
    most = {
      relay: Math.max(most.relay, heldBy([...relay.copies.values()].map(copy => copy.feed))),
      sender: Math.max(most.sender, heldBy(a.node.feeds.values())),
    };
    if (most.relay && sent === heard.length) { during = heard.length; a.node.send('B', { n: ++sent }); }
    await tick();
  }
  const [{ path }] = await taking;
  assert.equal(sha(await readFile(path)), sha(bytes));
  assert(most.relay > 0 && most.relay < 1.5 * MiB, `the relay held ${most.relay} bytes`);
  assert(most.sender < 1.5 * MiB, `the sender held ${most.sender} bytes`);
  assert(during > 20, `only ${during} messages went through meanwhile`);
  await until(() => relay.copies.size === 1); // the mailbox
  assert.equal(heldBy(a.node.feeds.values()) < 1024, true, 'the sender lets go of the last part too');
});

test('a file gives way to a long text on the same link', async () => {
  const node = new Node('A'), frames = [];
  const link = node.link('B', frame => frames.push(frame));
  node.feed('to/B/body/f/0').append('file');
  node.feed('to/B/body/text').append('text');
  link.receive(['open', 1, 'A/to/B/body/f/0', {}]);
  link.receive(['open', 2, 'A/to/B/body/text', {}]);
  await tick();
  assert.deepEqual(frames.filter(([type]) => type === 'data').map(([, ch]) => ch), [2, 1]);
});

test('whatever differs from what was announced is refused, and nothing of it is kept', async t => {
  const flip = body => { const bytes = Buffer.from(body, 'base64'); bytes[0] ^= 1; return bytes.toString('base64'); };
  const cases = {
    'one bit': ([op, ch, [[pos, body, ...notes], ...rest], ...more]) => [op, ch, [[pos, flip(body), ...notes], ...rest], ...more],
    'a piece left out': ([op, ch, entries, ...more]) => [op, ch, entries.slice(1), ...more],
    'two pieces swapped': ([op, ch, [one, two, ...rest], ...more]) => [op, ch, two ? [[one[0], two[1]], [two[0], one[1]], ...rest] : [one], ...more],
    'another order': ([op, ch, entries, ...more]) => [op, ch, [...entries].reverse(), ...more],
    'no base64': ([op, ch, [[pos, body], ...rest], ...more]) => [op, ch, [[pos, `${body}!`], ...rest], ...more],
    'a huge piece': ([op, ch, [[pos]], ...more]) => [op, ch, [[pos, 'A'.repeat(4 * MiB)]], ...more],
    'something else': ([op, ch, [[pos]], ...more]) => [op, ch, [[pos, { text: 1 }]], ...more],
  };
  for (const [what, change] of Object.entries(cases)) {
    const { a, b } = await relayed(t, pieces(change));
    await a.put('a.bin', randomBytes(300_000));
    await assert.rejects(b.files.take('A', await a.files.offer('B', ['a.bin'], a.work)), /did not arrive as it was sent|something else/, what);
    assert.deepEqual(await b.kept(), [], what);
  }
});

test('more than was announced ends the transfer at once; less never counts as all', async t => {
  const { a, b } = await relayed(t);
  await a.put('a.bin', randomBytes(600_000));
  const [file] = await a.files.offer('B', ['a.bin'], a.work);
  let windows = 0;
  const subscribe = b.node.subscribe;
  b.node.subscribe = (...args) => { windows++; return subscribe.apply(b.node, args); };
  await assert.rejects(b.files.take('A', [{ ...file, size: 1000 }]), /something else than the file it announced/);
  assert.equal(windows, 1);
  await a.put('b.bin', randomBytes(2 * 256 * 1024));
  const [even] = await a.files.offer('B', ['b.bin'], a.work);
  await assert.rejects(b.files.take('A', [{ ...even, size: even.size + 1 }]), /no longer has/);

  t.mock.timers.enable({ apis: ['setTimeout'] });
  let why;
  const short = b.files.take('A', [{ ...file, size: file.size + 1 }]).catch(error => { why = error.message; });
  await until(() => windows >= 7);
  for (let n = 0; n < 400; n++) await tick();
  assert.equal(why, undefined);
  t.mock.timers.tick(60_000);
  await short;
  assert.match(why, /stopped arriving/);
  assert.deepEqual(await b.kept(), []);
});

test('a line that breaks halfway: it goes on when it is back, else nothing stays and it can be fetched anew', async t => {
  let passed = 0;
  const { a, b, relay, cutA } = await relayed(t, pieces(frame => { passed++; return frame; }));
  const bytes = randomBytes(2 * MiB);
  await a.put('a.bin', bytes);
  const offered = await a.files.offer('B', ['a.bin'], a.work);
  const first = b.files.take('A', offered);
  await until(() => passed > 20);
  cutA();
  for (let n = 0; n < 50; n++) await tick();
  const cutAgain = connect(a.node, relay, pieces(frame => { passed++; return frame; }));
  assert.equal(sha(await readFile((await first)[0].path)), sha(bytes));

  const [other] = await a.files.offer('B', ['a.bin'], a.work);
  passed = 0;
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const lost = b.files.take('A', [other]);
  await until(() => passed > 20);
  cutAgain();
  for (let n = 0; n < 50; n++) await tick();
  assert.equal((await b.kept()).filter(name => name.endsWith('.new')).length, 1);
  t.mock.timers.tick(60_000);
  await assert.rejects(lost, /stopped arriving/);
  assert.deepEqual(await b.kept(), [offered[0].ref]);
  await assert.rejects(b.files.take('A', [other]), /offline/);
  connect(a.node, relay);
  await until(() => b.node.reaches('A'));
  assert.equal(sha(await readFile((await b.files.take('A', [other]))[0].path)), sha(bytes));
});

test('the same file fetched twice at once is one file, also when the sender lets go of it in between', async t => {
  const { a, b } = await relayed(t), bytes = randomBytes(MiB);
  await a.put('a.bin', bytes);
  const offered = await a.files.offer('B', ['a.bin'], a.work);
  const take = () => b.files.take('A', offered).then(files => { a.files.stored('B', { stored: files[0].ref, sha256: files[0].sha256 }); return files; });
  const [one, two] = await Promise.all([take(), take()]);
  assert.deepEqual(one, two);
  assert.deepEqual(await take(), one, 'and again later');
  assert.equal(sha(await readFile(one[0].path)), sha(bytes));
  assert.deepEqual(await b.kept(), [offered[0].ref]);
});

test('a ref that is taken cannot be given another content', async t => {
  const { a, b } = await relayed(t);
  await a.put('a.txt', 'first');
  await a.put('b.txt', 'other');
  const [one, two] = await a.files.offer('B', ['a.txt', 'b.txt'], a.work);
  const [{ path }] = await b.files.take('A', [one]);
  await assert.rejects(b.files.take('A', [{ ...two, ref: one.ref }]), /already received/);
  await assert.rejects(b.files.take('A', [{ ...one, sha256: two.sha256 }]), /already received/);
  assert.equal(await readFile(path, 'utf8'), 'first');
});

test('cancelling, losing the host and closing leave nothing behind', async t => {
  let passed = 0;
  const { a, b } = await relayed(t, pieces(frame => { passed++; return frame; }));
  await a.put('a.bin', randomBytes(4 * MiB));
  const offered = await a.files.offer('B', ['a.bin'], a.work);
  for (const stop of [({ abort }) => abort(), () => b.files.forget('A'), () => b.files.dispose()]) {
    passed = 0;
    const control = new AbortController(), taking = b.files.take('A', offered, control.signal);
    await until(() => passed > 10);
    await Promise.all([assert.rejects(taking, /cancelled/), stop({ abort: () => control.abort() })]);
    assert.deepEqual(await b.kept(), []);
    assert.equal([...b.node.subscriptions].filter(({ feed }) => feed.includes('/body/')).length, 0);
  }
  await assert.rejects(b.files.take('A', offered, AbortSignal.abort()), /cancelled/);
  a.files.forget('B');
  await assert.rejects(b.files.take('A', offered), /no longer has/);
});

test('a file changed after it was offered fails: before it goes out, and halfway', async t => {
  let passed = 0;
  const { a, b } = await relayed(t, pieces(frame => { passed++; return frame; }));
  await a.put('a.txt', 'as it was');
  const before = await a.files.offer('B', ['a.txt'], a.work);
  await a.put('a.txt', 'as it is!');
  await assert.rejects(b.files.take('A', before), /changed or removed/);

  const bytes = randomBytes(4 * MiB);
  await a.put('b.bin', bytes);
  const during = await a.files.offer('B', ['b.bin'], a.work);
  const taking = b.files.take('A', during);
  await until(() => passed > 10);
  bytes[bytes.length - 1] ^= 1;
  await a.put('b.new', bytes);
  await rename(join(a.work, 'b.new'), join(a.work, 'b.bin'));
  await assert.rejects(taking, /changed or removed/);

  await a.put('c.bin', randomBytes(1000));
  const gone = await a.files.offer('B', ['c.bin'], a.work);
  await rm(join(a.work, 'c.bin'));
  await assert.rejects(b.files.take('A', gone), /changed or removed/);
  assert.deepEqual(await b.kept(), []);
});

test('a file changed while the line was broken is noticed by a reader that goes on halfway', async t => {
  let passed = 0;
  const few = pieces(frame => (++passed > 3 ? undefined : frame)); // the rest is lost with the line
  const { a, b, relay, cutA } = await relayed(t, few);
  await a.put('a.bin', randomBytes(200_000));
  const taking = b.files.take('A', await a.files.offer('B', ['a.bin'], a.work));
  await until(() => passed > 3);
  for (let n = 0; n < 50; n++) await tick();
  cutA();
  await a.put('a.bin', randomBytes(200_000));
  connect(a.node, relay);
  await assert.rejects(taking, /changed or removed/);
});

test('cancelling does not wait for a transfer that is stuck', async t => {
  let asked = 0;
  const { a, b } = await relayed(t, pieces(() => { asked++; }));
  await a.put('a.bin', randomBytes(1000));
  const control = new AbortController(), taking = b.files.take('A', await a.files.offer('B', ['a.bin'], a.work), control.signal);
  await until(() => asked > 0);
  control.abort();
  await assert.rejects(taking, /cancelled/);
  assert.deepEqual(await b.kept(), []);
});

test('only regular files outside the host\'s own folder go out, and only so many', async t => {
  const a = await host(t, 'A'), offer = (...paths) => a.files.offer('B', paths, a.work);
  await writeFile(join(a.dataRoot, 'secret.json'), 'key');
  await symlink(join(a.dataRoot, 'secret.json'), join(a.work, 'notes.txt'));
  await symlink(a.dataRoot, join(a.work, 'linked'));
  await mkdir(join(a.work, 'dir'));
  await a.put('ok.txt', 'ok');
  for (const path of ['notes.txt', 'linked/secret.json', '../data/secret.json', join(a.dataRoot, 'secret.json')]) await assert.rejects(offer('ok.txt', path), /belongs to the agent host/, path);
  await assert.rejects(offer('dir'), /not a regular file/);
  await assert.rejects(offer('nothing'), /no file/);
  if (process.platform === 'linux') await assert.rejects(offer('/dev/null'), /not a regular file/);
  await a.put('large.bin', Buffer.alloc(HAND_LIMITS.maxFileBytes + 1));
  await assert.rejects(offer('large.bin'), /larger than 20 MiB/);
  await a.put('most.bin', Buffer.alloc(HAND_LIMITS.maxFileBytes));
  await assert.rejects(offer('most.bin', 'most.bin', 'ok.txt'), /40 MiB together/);
  await assert.rejects(offer(...Array(7).fill('ok.txt')), /at most 6 files/);
  await assert.rejects(offer(''), /list of paths/);
  assert.equal(a.node.feeds.size, 0, 'all of them or none');
  await symlink(join(a.work, 'ok.txt'), join(a.work, 'link.txt'));
  assert.equal((await offer('link.txt'))[0].name, 'ok.txt');
});

test('names and refs from another host never lead out of the folder', async t => {
  const { a, b } = await relayed(t);
  await a.put('a.txt', 'text');
  const [file] = await a.files.offer('B', ['a.txt'], a.work), names = {
    '../../etc/passwd': 'passwd', '..\\..\\boot.ini': 'boot.ini', '/abs.txt': 'abs.txt', '..': 'file', '': 'file', '.about.json': 'about.json',
    'a\nWith it:\u2028b.txt': 'aWith itb.txt', 'gpj\u202etxt.exe': 'gpjtxt.exe', 'CON.txt': '_CON.txt', 'x\0.txt': 'x.txt', '你好 世界.txt': '你好 世界.txt',
    [`${'长'.repeat(99)}.md`]: `${'长'.repeat(65)}.md`, [`${'a'.repeat(99)}😀`]: 'a'.repeat(99), 5: '5',
  };
  for (const [name, safe] of Object.entries(names)) {
    assert.equal(safeName(name), safe);
    assert.equal(safeName(safe), safe);
    const [taken] = await b.files.take('A', [{ ...file, name, mediaType: 'text/html\n- File:', path: '/etc/passwd' }]);
    assert.deepEqual([taken.path, taken.mediaType.includes('\n')], [join(b.dataRoot, 'handoff', file.ref, safe), false]);
    await rm(join(b.dataRoot, 'handoff'), { recursive: true });
  }
  const bad = [{ ref: '../../x' }, { ref: `../${file.ref.slice(3)}` }, { ref: file.ref.toUpperCase() + '/' }, { ref: [file.ref] }, { ref: undefined }, { sha256: 'x' }, { size: -1 }, { size: 1.5 }, { size: '4' }, { size: 20 * MiB + 1 }];
  for (const change of bad) await assert.rejects(b.files.take('A', [{ ...file, ...change }]), /invalid file description/, JSON.stringify(change));
  for (const list of [undefined, {}, [null], [5]]) await assert.rejects(b.files.take('A', list), /invalid file/);
  await assert.rejects(b.files.take('A', Array(7).fill(file)), /at most 6/);
  await assert.rejects(b.files.take('A', Array(3).fill({ ...file, size: 20 * MiB })), /40 MiB together/);
  assert.deepEqual(await b.kept(), []);
});

test('on one host the file is kept as a copy of its own', async t => {
  const a = await host(t, 'A');
  await a.put('a.txt', 'then');
  const offered = await a.files.offer(undefined, ['a.txt'], a.work), [file] = offered;
  assert.equal(a.node.feeds.size, 0);
  const [{ path }] = await a.files.take(undefined, offered);
  await a.put('a.txt', 'now');
  assert.equal(await readFile(path, 'utf8'), 'then');
  await rm(join(a.dataRoot, 'handoff'), { recursive: true });
  await assert.rejects(a.files.take(undefined, offered), /no longer offered/, 'it was let go');
  const [changed] = await a.files.offer(undefined, ['a.txt'], a.work);
  await a.put('a.txt', 'NOW');
  await assert.rejects(a.files.take(undefined, [changed]), /changed/);
  const [away] = await a.files.offer('B', ['a.txt'], a.work);
  await assert.rejects(a.files.take(undefined, [away]), /no longer offered/, 'it was for another host');
  assert.notEqual(file.ref, changed.ref);
});

test('hand-read: windows of a received file, also after a restart, and of nothing else', async t => {
  const a = await host(t, 'A'), bytes = randomBytes(MiB + 10);
  await a.put('图.png', bytes);
  const [{ ref, path }] = await a.files.take(undefined, await a.files.offer(undefined, ['图.png'], a.work));
  const files = new PeerFiles({ node: new Node('A2'), dataRoot: a.dataRoot });
  const read = (ref, more) => runAgentCommand(createAgentCommands({ peers: { files } }), { id: 1, op: 'hand-read', ref, offset: 0, length: MiB, ...more });
  const info = (await read(ref, { length: 0 })).result;
  assert.deepEqual([info.name, info.mediaType, info.size, info.offset, info.data], ['图.png', 'image/png', bytes.length, 0, '']);
  const parts = [await read(ref), await read(ref, { offset: MiB })];
  assert.deepEqual(Buffer.concat(parts.map(({ result }) => Buffer.from(result.data, 'base64'))), bytes);
  assert.deepEqual(new Set(parts.map(({ result }) => result.version)), new Set([info.version]));

  for (const wrong of ['../data', `${ref}/图.png`, `${ref}/..`, '..', '', undefined, [ref], ref.toUpperCase().replace(/^./, 'G')]) assert.equal((await read(wrong)).error.code, 'bad-request', String(wrong));
  assert.equal((await read('0'.repeat(32))).error.code, 'not-found');
  for (const range of [{ offset: -1 }, { offset: 0.5 }, { length: MiB + 1 }, { length: undefined }]) assert.equal((await read(ref, range)).error.code, 'bad-request');

  // Agents can write in that folder: it must not become a way to the host's own files.
  await writeFile(join(a.dataRoot, 'secret.json'), 'key');
  const about = join(a.dataRoot, 'handoff', ref, '.about.json'), said = await readFile(about, 'utf8');
  for (const name of ['../../secret.json', '.about.json', '']) {
    await writeFile(about, JSON.stringify({ name }));
    assert.equal((await read(ref)).error.code, 'not-found', name);
  }
  await writeFile(about, said);
  await rm(path);
  await symlink(join(a.dataRoot, 'secret.json'), path);
  assert.equal((await read(ref)).error.code, 'not-found');
  await rm(join(a.dataRoot, 'handoff', ref), { recursive: true });
  await mkdir(join(a.dataRoot, 'other'));
  await writeFile(join(a.dataRoot, 'other', '.about.json'), said);
  await writeFile(join(a.dataRoot, 'other', '图.png'), 'x');
  await symlink(join(a.dataRoot, 'other'), join(a.dataRoot, 'handoff', ref));
  assert.equal((await read(ref)).error.code, 'not-found');
});

test('what is older than 30 days and what was left half done goes; a transfer under way stays', async t => {
  let passed = 0;
  const { a, b } = await relayed(t, pieces(frame => { passed++; return frame; }));
  await a.put('a.txt', 'text');
  await a.put('b.bin', randomBytes(4 * MiB));
  const [old, young] = await b.files.take('A', await a.files.offer('B', ['a.txt', 'a.txt'], a.work));
  const age = (ref, days) => { const at = new Date(Date.now() - days * 86_400_000); return utimes(join(b.dataRoot, 'handoff', ref, '.about.json'), at, at); };
  await age(old.ref, 30.1);
  await age(young.ref, 29.9);
  await mkdir(join(b.dataRoot, 'handoff', 'dead.new'));
  passed = 0;
  const [big] = await a.files.offer('B', ['b.bin'], a.work), taking = b.files.take('A', [big]);
  await until(() => passed > 10);
  await b.files.clean();
  assert.equal((await b.kept()).filter(name => name.endsWith('.new')).length, 1);
  await taking;
  assert.deepEqual((await b.kept()).sort(), [young.ref, big.ref].sort());
});

test('a host has them under peers.files, cleans at the start and answers hand-read', async t => {
  const root = folder(t), dataRoot = join(root, 'data');
  await mkdir(join(dataRoot, 'handoff', 'dead.new'), { recursive: true });
  const hub = new AgentHub({ dataRoot, peers: [{ owns: key => key.startsWith('dsh/'), sessions: () => [], agents: async () => [] }] });
  t.after(() => hub.dispose());
  await writeFile(join(root, 'a.txt'), 'text');
  const names = () => readdir(join(dataRoot, 'handoff'));
  for (const end = Date.now() + 5000; (await names()).length && Date.now() < end;) await tick();
  assert.deepEqual(await names(), []);
  const [{ ref }] = await hub.peers.files.take(undefined, await hub.peers.files.offer(undefined, ['a.txt'], root));
  const { ok, result } = await runAgentCommand(createAgentCommands(hub), { id: 1, op: 'hand-read', ref, offset: 1, length: 2 });
  assert.deepEqual([ok, Buffer.from(result.data, 'base64').toString(), result.size], [true, 'ex', 4]);
  const without = new AgentHub({ dataRoot: join(root, 'plain') });
  t.after(() => without.dispose());
  assert.equal((await runAgentCommand(createAgentCommands(without), { op: 'hand-read', ref, offset: 0, length: 0 })).error.code, 'unsupported');
});
