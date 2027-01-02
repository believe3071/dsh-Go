// A Cordis host plugin. Only the Web process owns its sessions, tools and approval chain.
import { createHash, randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { mountDshPeer } from './agents/dsh-peer.js';
import { createLink } from './web-hive-link.js';

export const name = 'dsh-go-hive';

function localEndpoint(ctx) {
  const web = ctx.get('webServer');
  if (!web || !ctx.get('webApp')) return;
  const origin = new URL(web.getOrigin());
  if (origin.protocol !== 'http:' || !['127.0.0.1', 'localhost', '0.0.0.0'].includes(origin.hostname)) return;
  const entries = [];
  ctx.emit(web, 'webserver/entry-url', origin.origin, entries);
  const entry = entries.find(item => item.label === 'dsh web');
  if (!entry) return;
  const token = new URL(entry.url).searchParams.get('token');
  if (token) return { port: Number(origin.port), token };
}

export function apply(ctx, config) {
  const agentId = config?.desktop ? 'dsh-desktop' : 'dsh';
  const dataRoot = config?.dataRoot ?? join(homedir(), '.dsh-go', 'agents');
  const file = join(dataRoot, 'dsh', 'hive.json');
  const joined = new Map();
  const left = new Map(); // closed ones, so that opening one again shares what it did before
  const elsewhere = new Map(); // closed ones the host says belong to another DSH home -> which, if it knows
  let socket, link, timer, disposed = false;
  let keeps = false; // this host keeps the list of who was let in; an older one breaks the connection over what it does not know
  const home = () => {
    const id = ctx.get('sessionPersistence')?.persistenceId;
    return id && createHash('sha256').update(String(id)).digest('hex').slice(0, 16);
  };
  const snapshot = () => link?.notify('sessions', driver.sessions());
  const offline = () => { throw new Error('DSH Go hive is offline'); };
  const reports = {
    knows: key => joined.has(key),
    asking: snapshot,
    alive: () => {},
    call: (key, tool, args, signal) => link ? link.request('call', [key, tool, args], signal) : offline(),
    gone(key) {
      if (!joined.has(key)) return;
      left.set(key, joined.get(key));
      elsewhere.delete(key);
      joined.delete(key);
      snapshot();
    },
  };
  for (const op of ['started', 'took', 'said', 'doing', 'planned', 'ended', 'rested', 'dropped']) {
    reports[op] = (key, ...args) => {
      if (!joined.has(key)) return;
      if (op === 'started' || op === 'doing' || op === 'ended' || op === 'rested') snapshot();
      if (op !== 'dropped' || keeps) link?.notify(op, key, ...args);
    };
  }
  const peer = mountDshPeer(ctx, {
    agentId,
    wanted: () => false,
    getPeers: () => reports,
    skips: agent => !link || !joined.has(agentId + '/' + agent.session.id),
  });
  const { driver } = peer;
  peer.use(reports);

  const keyOf = agent => agentId + '/' + agent.session.id;
  const taken = new Map(); // conversation -> how often it was taken out
  const entering = new Map(); // conversation -> the last of what lets it in, one after the other
  const inTurn = (key, work) => {
    const run = Promise.resolve(entering.get(key)).then(work), tail = run.catch(() => {}).then(() => { if (entering.get(key) === tail) entering.delete(key); });
    entering.set(key, tail);
    return run;
  };
  /** In, with its tools; false if it was taken out after `times`. `since` unless it was in before. */
  const enter = (key, times, since) => inTurn(key, async () => {
    const agent = joined.has(key) ? undefined : await peer.join(key);
    if (taken.get(key) !== times) {
      if (agent) await peer.leave(key);
      return false;
    }
    if (agent) joined.set(key, left.get(key) ?? since?.(agent));
    left.delete(key);
    return true;
  });
  /** One that was let in before is open again. */
  async function back(agent) {
    const key = keyOf(agent);
    if (!link || !left.has(key) || joined.has(key)) return;
    try {
      await enter(key, taken.get(key));
    } catch (error) {
      if (!left.has(key)) return;
      const why = String(error?.message ?? error);
      link?.notify('lapsed', key, why);
      agent.inject?.({ id: randomUUID(), role: 'user', source: { kind: 'user', rpcId: `peer-lapsed-${randomUUID()}` },
        content: [{ type: 'text', text: `This conversation was in the hive, but could not be taken back into it: its tools could not be added again. The peers tools are not available here. Nothing needs to be done about it now.` }] });
    }
    snapshot();
  }
  ctx.on('agent/created', ({ agent }) => { void back(agent); });

  /** What the host has kept; the answer names those that are no more. Nothing is opened for it. */
  async function rejoin(entries) {
    keeps = true;
    for (const [key, since, where] of entries) {
      if (joined.has(key)) continue;
      left.set(key, Math.max(since, left.get(key) ?? since));
      if (where === home()) elsewhere.delete(key); else elsewhere.set(key, where);
    }
    // Let in before this host had said that it keeps them.
    for (const [key, since] of joined) if (!entries.some(([other]) => other === key)) link?.notify('admitted', key, since, home());
    await Promise.all(ctx.get('agents').list().map(back));
    // Another DSH_HOME does not have them, which says nothing of them.
    const mine = home(), closed = mine ? entries.filter(([key, , where]) => where === mine && !joined.has(key)).map(([key]) => key) : [];
    if (closed.length === 0) return [];
    const idOf = key => key.slice(agentId.length + 1);
    const found = new Set((await ctx.get('sessionQuery').listSessions(undefined, new Set(closed.map(idOf)))).map(({ header }) => header.id));
    const missing = closed.filter(key => !found.has(idOf(key)) && !joined.has(key));
    for (const key of missing) left.delete(key);
    return missing;
  }

  async function handle(op, args) {
    if (op === 'rejoin') return rejoin(args[0]);
    let [key] = args;
    if (op === 'menu') return driver.menu();
    if (op === 'open' || op === 'join') {
      if (op === 'open' && args[2]) key = `${agentId}/${args[2]}`;
      const times = taken.get(key);
      if (op === 'open') key = await driver.open(...args);
      // An invitation shares future work, not the chat that preceded it.
      if (!await enter(key, times, agent => agent.session.snapshotEvents().at(-1)?.seq ?? -1)) throw new Error('this conversation was taken out of the hive');
      if (keeps) link?.notify('admitted', key, joined.get(key), home());
      snapshot();
      return key;
    }
    // Also for one that is closed and, after a restart, no longer known here: the host has checked what its
    // person's agent shared (peer-shares.js). Nothing before `since` leaves, so without one nothing does.
    if (op === 'recall') {
      if (!Number.isSafeInteger(args[1])) throw new Error('recall needs the position it was shared from');
      return driver.recall(...args);
    }
    if (op === 'leave') {
      taken.set(key, (taken.get(key) ?? 0) + 1);
      left.delete(key);
      if (joined.has(key)) {
        const leaving = peer.leave(key);
        joined.delete(key);
        // Who lets it in again waits until its tools are gone.
        void inTurn(key, () => leaving).catch(() => {});
        await leaving;
      }
      return snapshot();
    }
    if (!joined.has(key)) throw new Error('DSH conversation is not in the hive');
    if (op === 'read') return driver.read(key)?.filter(item => Number(item.id) > joined.get(key));
    if (op === 'deliver') {
      const [, id, , images, mode] = args;
      args[3] = images.map(image => ({ ...image, bytes: Buffer.from(image.bytes, 'base64') }));
      // An older host leaves out the mode, and is not asked what it would not understand.
      args.splice(4, 1, mode === undefined ? undefined : () => link.request('wanted', [key, id]), mode || undefined);
    } else if (!['stop', 'answer', 'setMode', 'setModel', 'setEffort'].includes(op)) {
      throw new Error('Unknown hive operation');
    }
    const result = await driver[op](...args);
    snapshot();
    return result;
  }

  function later() {
    if (!disposed) timer = setTimeout(connect, 1500).unref();
  }

  async function connect() {
    let discovery;
    try {
      // The Web listener can already be bound while the login plugin is still loading.
      await ctx.get('loader')?.await();
      discovery = JSON.parse(await readFile(file, 'utf8'));
      if (disposed) return;
      socket = new WebSocket(`ws://127.0.0.1:${discovery.port}/`);
    } catch { return later(); }
    const ws = socket;
    const send = frame => ws.send(JSON.stringify(frame));
    ws.onopen = () => send({ v: 1, auth: discovery.client });
    ws.onmessage = event => {
      try {
        const frame = JSON.parse(event.data);
        if (link) return void link.receive(frame).catch(() => ws.close());
        // Never disclose an entry URL to a stale port reused by a different service.
        if (!discovery.host || frame.auth !== discovery.host) return ws.close();
        // Electron owns authentication for Desktop. Never advertise it as a browser endpoint.
        const endpoint = config?.desktop ? undefined : localEndpoint(ctx);
        link = createLink(send, handle);
        link.notify('ready', { agentId, pid: process.pid, endpoint, menus: true, joined: [...joined, ...left].map(([key, since]) => [key, since, !joined.has(key) && elsewhere.has(key) ? elsewhere.get(key) : home()]) }, driver.sessions());
      } catch { ws.close(); }
    };
    ws.onerror = () => ws.close();
    ws.onclose = () => {
      keeps = false;
      link?.close();
      link = undefined;
      later();
    };
  }

  ctx.inject(['agents', 'sessionController'], scope => {
    disposed = false;
    void connect();
    scope.effect(() => () => {
      disposed = true;
      clearTimeout(timer);
      socket?.close();
    }, 'dsh-go-hive: local agent host');
  });
}
