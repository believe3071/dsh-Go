// Web and Desktop can share a DSH_HOME and session IDs. Route each handle only to its own process.
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { existsSync } from 'node:fs';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { missingPeerSession } from './agents/peers.js';
import { acceptUpgrade } from './ws.js';
import { createLink } from './web-hive-link.js';
import { Joined } from './web-hive-joined.js';

const events = new Set(['started', 'took', 'said', 'doing', 'planned', 'ended', 'rested', 'dropped']);
const MOST_LAPSED = 50;
const labelOf = key => (key.startsWith('dsh-desktop/') ? 'DSH Desktop' : 'DSH');
const OLD = {
  dsh: "WebDSH runs a hive plugin older than this host; start WebDSH again",
  'dsh-desktop': "DSH Desktop runs a hive plugin older than this host; run `dsh-go-agents desktop-hive on` and start Desktop again",
};
const secret = () => randomBytes(32).toString('base64url');

export function createWebHive(dataRoot, { logger } = {}) {
  const dir = join(dataRoot, 'dsh');
  const discovery = join(dir, 'hive.json');
  const patch = join(dir, 'hive.yml');
  const sessions = new Map(), sockets = new Set();
  // Every conversation that was in the hive in this run, also once it is closed.
  const invited = new Set();
  const server = createServer((_req, res) => res.writeHead(404).end());
  const sources = new Map();
  const delivering = new Map(); // message id -> whether it may still be submitted
  const lapsed = new Map(); // conversation -> why it is not in the hive any more
  const inviting = new Map(); // conversation -> the person's invitation under way
  let hub, kept;
  const out = key => kept.left(key) && !inviting.has(key);
  const discoveryWindow = Promise.withResolvers();

  async function request(op, ...args) {
    const id = op === 'open' ? args[0] : args[0].split('/', 1)[0];
    const current = sources.get(id)?.link;
    if (!current) throw new Error(id + ' is offline');
    if (!['open', 'join', 'leave', 'menu'].includes(op) && out(args[0])) throw new Error('this conversation is not in the hive');
    return current.request(op, args, AbortSignal.timeout(65_000));
  }

  const driver = {
    owns: key => key.startsWith('dsh/') || key.startsWith('dsh-desktop/'),
    available: () => sources.has('dsh'),
    agents: async () => [
      ...(sources.has('dsh') ? [{ id: 'dsh', label: 'DSH' }] : []),
      ...(sources.has('dsh-desktop') ? [{ id: 'dsh-desktop', label: 'DSH Desktop' }] : []),
    ],
    sessions: () => [...sessions.values()],
    describe: key => sessions.get(key),
    idle: key => sessions.get(key)?.busy === false,
    join: async key => {
      const invitation = {};
      inviting.set(key, invitation);
      try {
        const joined = await request('join', key);
        if (!inviting.has(key)) throw new Error('this conversation was taken out of the hive');
        kept.welcome(key);
        return joined;
      } finally { if (inviting.get(key) === invitation) inviting.delete(key); }
    },
    /** The person takes it out of the hive. What others still wait for from it fails, and no agent can bring it back. */
    async leave(key) {
      const id = key.split('/', 1)[0];
      if (!kept.has(key) && !kept.left(key) && !sessions.has(key) && !inviting.has(key)) throw new Error('this conversation is not in the hive');
      // Before its plugin is told: what is under way for it there must not count any more.
      inviting.delete(key);
      const saved = kept.leave(key);
      invited.delete(key);
      if (sessions.delete(key)) hub.peers.gone(key);
      await Promise.all([
        // At once, ahead of an invitation that follows. With DSH away, its plugin is told when it is back.
        sources.has(id) && request('leave', key),
        // The mark above keeps it out, also of a seat that could not be saved as given up.
        hub.rooms.forgetSession(key).catch(error => logger?.warn?.(`hive: the seats of ${key} are not saved as given up (${error.message})`)),
      ]);
      if (!saved) {
        throw Object.assign(new Error('it is out of the hive for now, but that could not be saved: after a restart of this host it may be in again. Check the disk, then leave once more'), { code: 'not-saved' });
      }
    },
    /** Conversations that were in the hive and cannot be brought back, and why. */
    lapsed: () => [
      ...[...lapsed].map(([key, why]) => ({ key, label: labelOf(key), why })),
      ...[...sources].filter(([, { source }]) => !source.joined).flatMap(([id]) => kept.of(id)).filter(([key]) => !sessions.has(key))
        .map(([key]) => ({ key, label: labelOf(key), why: OLD[key.split('/', 1)[0]] })),
    ],
    // Opened again and joined as it was. Only what was in the hive, has a seat in a room or is owed
    // something it set for later (later.js) can be: `join` opens any conversation it is given, and the others are the person's own.
    async resume(key) {
      if (kept.left(key)) return undefined;
      if (!invited.has(key) && !kept.has(key) && !hub.rooms.hasLocalSeat(key) && !hub.peers.later?.holds(key) && !hub.peers.post?.holds(key)) return undefined;
      try {
        const joined = await request('join', key);
        return kept.left(key) ? undefined : joined;
      } catch (error) {
        if (kept.left(key)) return undefined;
        if (!missingPeerSession(key, error)) throw error;
        await lost(key);
        return undefined;
      }
    },
    async open(agent, cwd, id, options) {
      if (id && kept.left(`${agent}/${id}`)) throw new Error(`session "${id}" not found`);
      const defaults = id ? {} : await hub.peerDefaults.of(agent);
      return request('open', agent, cwd, id, { ...defaults, ...options });
    },
    // A plugin installed before this could be asked says nothing of it.
    menu: async agent => (sources.get(agent)?.source.menus ? request('menu', agent) : undefined),
    async deliver(key, id, text, images, canSubmit = () => true, mode) {
      if (!canSubmit()) return { accepted: false, reason: 'it was taken back' };
      delivering.set(id, canSubmit);
      try {
        return await request('deliver', key, id, text,
          images.map(({ name, mediaType, bytes }) => ({ name, mediaType, bytes: bytes.toString('base64') })), mode ?? '');
      } finally { delivering.delete(id); }
    },
  };
  for (const op of ['read', 'recall', 'stop', 'answer', 'setMode', 'setModel', 'setEffort']) {
    driver[op] = (...args) => request(op, ...args);
  }

  async function lost(key) {
    if (kept.left(key)) return;
    invited.delete(key);
    if (kept.has(key)) lapsed.set(key, 'it was deleted in DSH');
    kept.forget(key);
    if (lapsed.size > MOST_LAPSED) lapsed.delete(lapsed.keys().next().value);
    await hub.rooms.forgetSession(key);
  }

  /** A DSH is here: both sides tell who was let in, and those of them that are open are in again. */
  async function restore(id, link, theirs) {
    for (const [key, since, home] of theirs) {
      if (kept.left(key)) await link.request('leave', [key], AbortSignal.timeout(65_000));
      else if (key.startsWith(id + '/') && Number.isSafeInteger(since)) kept.add(key, since, home);
    }
    for (const key of await link.request('rejoin', [kept.of(id)], AbortSignal.timeout(65_000))) await lost(key);
    hub.rooms.look();
  }

  function update(id, rows) {
    const next = new Map(rows.filter(({ key }) => !out(key)).map(row => [row.key, row]));
    for (const key of sessions.keys()) {
      if (key.startsWith(id + '/') && !next.has(key)) {
        sessions.delete(key);
        hub.peers.gone(key);
      }
    }
    for (const [key, row] of next) {
      if (!key.startsWith(id + '/') || row.agent !== id) throw new Error('Wrong DSH host');
      const fresh = !sessions.has(key);
      sessions.set(key, row);
      invited.add(key);
      if (!fresh) continue;
      kept.seen(key);
      lapsed.delete(key);
      hub.rooms.resumed(key);
    }
    // A phone that joined while WebDSH was online hasn't seen the ACP fallback yet.
    hub.rooms.look({ discover: id === 'dsh' && !sources.has(id) && hub.node.links.size > 0 });
  }

  async function start(owner) {
    hub = owner;
    kept = new Joined(dataRoot, logger);
    const client = secret(), host = secret();
    server.on('upgrade', (req, socket, head) => {
      if (req.headers.origin || req.url !== '/') return socket.destroy();
      const ws = acceptUpgrade(req, socket, head, { maxMessage: 64 * 1024 * 1024 });
      if (!ws) return;
      sockets.add(ws);
      const deadline = setTimeout(() => ws.close(), 5000).unref();
      let link, id;
      function handle(op, args, signal) {
        if (op === 'ready') {
          const [source, rows] = args;
          const agent = source.agentId ?? 'dsh';
          if (id || !['dsh', 'dsh-desktop'].includes(agent) || sources.has(agent)) return ws.close();
          clearTimeout(deadline);
          id = agent;
          sources.set(id, { link, source });
          if (id === 'dsh') discoveryWindow.resolve();
          update(id, rows);
          if (source.joined) void restore(id, link, source.joined).catch(error => logger?.warn?.(`hive: ${id} may lack conversations it had (${error.message})`));
          else if (kept.of(id).length > 0) logger?.warn?.(`hive: ${kept.of(id).length} conversations stay out: ${OLD[id]}`);
          return;
        }
        if (sources.get(id)?.link !== link) return ws.close();
        if (op === 'sessions') return update(id, args[0]);
        const [key, tool, input] = args;
        if (['admitted', 'lapsed'].includes(op)) {
          if (!key.startsWith(id + '/')) throw new Error('Wrong DSH host');
          if (op === 'lapsed') {
            lapsed.set(key, 'DSH could not give it the hive tools again');
            logger?.warn?.(`hive: ${key} could not be taken back (${tool})`);
          }
          else if (!out(key)) { kept.welcome(key); kept.add(key, tool, input); }
          return;
        }
        // It may say more before it learns that it is out.
        if (events.has(op) && key.startsWith(id + '/') && out(key)) return;
        if (!key.startsWith(id + '/') || !sessions.has(key)) throw new Error('Unknown DSH conversation');
        if (op === 'wanted') return delivering.get(tool)?.() ?? false;
        if (op === 'call') return hub.peers.call(key, tool, input, signal);
        if (events.has(op)) return hub.peers[op](...args);
        throw new Error('Unknown WebDSH event');
      }
      const send = frame => ws.send(JSON.stringify(frame));
      ws.on('message', text => {
        try {
          const frame = JSON.parse(text);
          if (link) return void link.receive(frame).catch(() => ws.close());
          if (frame.v !== 1 || frame.auth !== client) return ws.close();
          link = createLink(send, handle);
          send({ auth: host });
        } catch { ws.close(); }
      });
      ws.on('close', () => {
        clearTimeout(deadline);
        sockets.delete(ws);
        link?.close();
        if (!id || sources.get(id)?.link !== link) return;
        sources.delete(id);
        update(id, []);
      });
    });
    await mkdir(dir, { recursive: true, mode: 0o700 });
    const installed = existsSync(patch);
    const plugin = fileURLToPath(new URL('./web-hive-plugin.js', import.meta.url)).replaceAll('\\', '/');
    const overlay = [{ insert: [{ id: 'dsh-go-hive', name: plugin, config: { dataRoot } }] }];
    await writeFile(patch, JSON.stringify(overlay) + '\n', { mode: 0o600 });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    await rm(discovery, { force: true });
    await writeFile(discovery, JSON.stringify({ port: server.address().port, client, host }), { mode: 0o600, flag: 'wx' });
    // A previously launched Web process polls for a new host every 1.5 s.
    if (installed) setTimeout(discoveryWindow.resolve, 2000).unref();
    else discoveryWindow.resolve();
  }

  async function close() {
    for (const ws of sockets) ws.close();
    kept?.close();
    if (!server.listening) return;
    server.close();
    await rm(discovery, { force: true });
  }

  return {
    driver, start, close, patch, discovered: discoveryWindow.promise,
    running() {
      const instance = sources.get('dsh')?.source;
      return instance?.endpoint && { ...instance.endpoint, pid: instance.pid, managed: false };
    },
  };
}
