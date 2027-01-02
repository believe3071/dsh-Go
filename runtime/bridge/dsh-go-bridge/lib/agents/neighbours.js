// The other hosts this one can reach (hive/node.js): usually over the phone, which is
// linked to both. A host is whoever publishes a feed `hive` with a name in it.
//
// Their agents have addresses like ours with the host behind them: `codex@k3f9a` starts
// something new there, `codex/<session>@k3f9a` goes on with it, `room/<room>/<seat>@k3f9a`
// is a member of a room. What hosts tell each other are the node's messages, which wait
// while there is no way through, so a phone that is away for a while loses nothing:
//   {ask: id, from, label, to, folder, text, limit}   somebody here asks somebody there
//   {opened: id, to}                                  its session, once it has one
//   {accepted: id}                                    its driver took the question
//   {answer: id, state, text, spent}                  how it ended
//   {withdraw: id}                                    nothing is needed any more
//   {note, from, label, to, folder}                   a note
//   {menu: id, agent, refresh, lang}                  what can this agent of yours be set up with?
//   {menuOf: id, text | content | failed}             its option lists, or an error code
//   {room: {...}}                                     about a room both are in (rooms.js)
// Sessions do not outlive their host's run, and neither do asks: a host that comes back
// as another node has forgotten them, and whoever waits is told.
import { AgentError } from './errors.js';
import { PeerBodies } from './peer-bodies.js';

const LOST = 30 * 60_000;
// A phone can join the mesh before it publishes its directory. As in HiveWatch,
// give it time to start, but stop asking pure relays for a directory.
const DIRECTORY_RETRY = [2_000, 5_000, 10_000];

// Longer than the other host allows its agent, so that its own answer arrives first.
const MENU_MS = 50_000, MENU_TEXT = 1024 * 1024, MENU_ROWS = 1000;
const MENU_FAILURES = new Set(['login-required', 'not-installed', 'model-list-timeout', 'model-list-failed', 'unsupported', 'unknown-backend']);

const cut = (value, max) => (typeof value === 'string' ? value.slice(0, max) : undefined);
const rowsOf = (rows, deep = false) => (Array.isArray(rows) ? rows : []).slice(0, MENU_ROWS)
  // A cut id would name another model.
  .filter(row => typeof row?.id === 'string' && row.id && row.id.length <= 256)
  .map(row => ({
    id: row.id, label: cut(row.label, 200) ?? row.id, description: cut(row.description, 500),
    group: cut(row.group, 200), groupName: cut(row.groupName, 200),
    ...(deep && Array.isArray(row.efforts) ? { efforts: rowsOf(row.efforts.slice(0, 32)) } : {}),
  }));
/** Only option lists go between hosts, and only so much of them. */
const menuRows = menu => ({
  models: { options: rowsOf(menu?.models?.options, true) },
  modes: { options: rowsOf(menu?.modes?.options?.slice?.(0, 64)) },
  effort: { levels: rowsOf(menu?.effort?.levels?.slice?.(0, 32)) },
});

/** As much as the other host takes: without descriptions if need be, and then with fewer models. */
function menuText(menu) {
  const rows = menuRows(menu), { options } = rows.models;
  let text = JSON.stringify(rows);
  while (text.length > MENU_TEXT) {
    text = JSON.stringify(rows, (key, value) => (key === 'description' ? undefined : value));
    if (text.length > MENU_TEXT) options.length = Math.floor(options.length * MENU_TEXT / text.length);
  }
  return text;
}

const split = address => { const at = address.lastIndexOf('@'); return [address.slice(0, at), address.slice(at + 1)]; };

export class Neighbours {
  #node;
  #peers;
  #rooms;
  #logger;
  #menu;
  #asked = 0;
  #seen = new Map(); // node id -> { node, host, feed, inbox, reached, timer }
  #hosts = new Map(); // host id -> what is known of it: { id, name, agents, at: the entry above }

  constructor({ node, peers, rooms, logger, menu }) {
    this.#node = node;
    this.bodies = new PeerBodies(node);
    this.#peers = peers;
    this.#rooms = rooms;
    this.#logger = logger;
    this.#menu = menu;
    peers.others = rooms.others = this;
    node.onMessage = (from, body) => void this.#heard(from, body);
    node.onNodes = cards => this.#look(cards);
  }

  dispose() {
    this.#node.onNodes = () => {};
    for (const entry of this.#seen.values()) this.#stop(entry);
    this.#seen.clear();
    this.#hosts.clear();
    this.bodies.dispose();
  }

  // ── who is there ───────────────────────────────────────────────────────────

  #look(cards) {
    for (const id of cards.keys()) {
      if (id === this.#node.id || this.#seen.has(id)) continue;
      const entry = { node: id, reached: false, pending: new Map(), queues: new Map(), receipts: new Map(), menus: new Map() };
      this.#seen.set(id, entry);
      this.#rooms.look?.({ discover: true });
    }
    for (const entry of this.#seen.values()) {
      const reached = this.#node.reaches(entry.node);
      const boot = cards.get(entry.node)?.boot;
      if (reached === entry.reached && (!reached || entry.boot === boot)) continue;
      entry.reached = reached;
      entry.boot = boot;
      clearTimeout(entry.timer);
      if (!reached) {
        this.#away(entry);
        entry.timer = setTimeout(() => this.#forget(entry), LOST).unref?.();
      }
      else if (!entry.feed) this.#watch(entry);
      if (entry.host) queueMicrotask(() => this.#rooms.reachChanged(entry.host, reached));
    }
  }

  #watch(entry, attempt = 0) {
    let gone = false;
    const feed = this.#node.subscribe(`${entry.node}/hive`, {}, entries => this.#told(entry, entries), {
      onGone: () => {
        gone = true;
        entry.feed = undefined;
        const delay = DIRECTORY_RETRY[attempt];
        if (delay) entry.timer = setTimeout(() => this.#watch(entry, attempt + 1), delay).unref();
      },
    });
    // A local link can reply synchronously inside subscribe().
    if (!gone) entry.feed = feed;
  }

  #told(entry, entries) {
    for (const [, { here, room, nodes, deleted, sync }] of entries) {
      if (here?.id && here.id !== this.#rooms.self) {
        const prev = this.#hosts.get(here.id), before = prev?.at;
        if (before && before !== entry) this.#forget(before);
        entry.host = here.id;
        const nextSessions = here.sessions ?? [];
        const freed = before === entry && prev?.sessions?.some(old => old.room && (old.busy || old.waiting)
          && !nextSessions.some(cur => cur.room === old.room && cur.seat === old.seat && (cur.busy || cur.waiting)));
        this.#hosts.set(here.id, { id: here.id, name: here.name, agents: here.agents ?? [], sessions: nextSessions, features: here.features, at: entry });
        entry.inbox ??= this.#node.listen(entry.node);
        if (before !== entry) queueMicrotask(() => this.#rooms.reachChanged(here.id, true));
        else if (freed) queueMicrotask(() => this.#rooms.hostIdle?.(here.id));
      }
      if (room && deleted) this.#rooms.joinIfKnown?.(room, entry.node);
      else if (room && nodes?.includes(this.#rooms.self)) this.#rooms.join(room, entry.node, sync === 1);
    }
  }

  #stop(entry) {
    clearTimeout(entry.timer);
    for (const done of entry.receipts.values()) done('unknown');
    this.#away(entry);
    entry.feed?.close();
    entry.inbox?.close();
  }

  #away(entry) {
    for (const { fail } of entry.menus.values()) fail('device-away');
  }

  /** It is away for good, or back as another node: what was asked there is lost. */
  #forget(entry) {
    this.#stop(entry);
    this.#rooms.nodeGone?.(entry.node);
    this.bodies.forget(entry.node);
    // The same boot must never send a position twice, even after a long absence.
    const feed = this.#node.feeds.get(`to/${entry.node}`);
    if (feed) feed.trim(feed.head);
    this.#seen.delete(entry.node);
    if (this.#hosts.get(entry.host)?.at !== entry) return;
    const { name } = this.#hosts.get(entry.host);
    this.#hosts.delete(entry.host);
    const why = `${name} is out of reach`;
    this.#peers.lost(entry.host, why);
    this.#rooms.hostLost?.(entry.host, why);
  }

  reaches(host) {
    const at = this.#hosts.get(host)?.at;
    return at !== undefined && this.#node.reaches(at.node);
  }

  supports(host, feature) {
    return this.#hosts.get(host)?.features?.[feature] === 1;
  }

  nameOf(host) {
    return this.#hosts.get(host)?.name ?? 'another device';
  }

  /** The node currently serving `host`, for on-demand feed subscription before `hive` catches up. */
  nodeOf(host) {
    return this.#hosts.get(host)?.at?.node;
  }

  // ── as peers.js sees them ──────────────────────────────────────────────────

  owns(address) {
    return address.includes('@');
  }

  /** Who can be asked for something new on a host that can be reached now. */
  agents() {
    return [...this.#hosts.values()].filter(({ id }) => this.reaches(id))
      .flatMap(({ id: host, name, agents }) => agents.map(({ id, label }) => ({ id: `${id}@${host}`, agent: id, label, host, on: name })));
  }

  /** Known conversations on reachable hosts, for `peers` discovery. */
  sessions() {
    return [...this.#hosts.values()].filter(({ id }) => this.reaches(id))
      .flatMap(({ id: host, name, sessions }) => sessions.map(({ key, label, title, cwd, busy, room, seat }) => ({
        key: `${key}@${host}`, label, title, cwd, busy, on: name, ...(room ? { room, seat } : {}),
      })));
  }

  describe(address) {
    const [there, host] = split(address), known = this.#hosts.get(host);
    if (!known) return undefined;
    const agent = there.startsWith('room/') ? this.#rooms.agentOf?.(there) : there.split('/')[0];
    const label = there.startsWith('room/') ? this.#rooms.labelOf(there) : known.agents.find(({ id }) => id === agent)?.label;
    // What its host last told of it, as far as it tells: whether it works, and on what.
    const [, room, seat] = /^room\/([^/]+)\/(.+)$/.exec(there) ?? [], session = known.sessions.find(each => (room ? each.room === room && each.seat === seat : each.key === there));
    const { busy, waiting, doing, still, mode, model, effort, syntheticBypass } = session ?? {};
    return label && { key: address, ...(agent ? { agent } : {}), host, label: `${label} on ${known.name}`, ...(this.reaches(host) ? { busy, waiting, doing, still, ...(mode ? { mode } : {}), ...(model ? { model } : {}), ...(effort ? { effort } : {}), ...(syntheticBypass ? { syntheticBypass } : {}) } : { out: true }) };
  }

  /** Our own sessions as others know them. */
  #ours(key) {
    return { from: `${key}@${this.#rooms.self}`, label: this.#peers.describe(key)?.label ?? this.#rooms.labelOf(key) };
  }

  ask(ask, folder) {
    const [to, host] = split(ask.to);
    // Legacy hosts echo the ask field verbatim. Scope it to this run even on those links.
    const payload = this.supports(host, 'bodies') ? this.bodies.publish(this.nodeOf(host), ask.text, ask.wire) : { text: ask.text };
    this.tell(host, { ask: ask.wire, root: ask.root.trace, parent: ask.ctx.origin?.id ?? ask.ctx.wire,
      ...this.#ours(ask.as ?? ask.from), to, folder, ...payload, limit: ask.lent });
  }

  requestId(id) {
    return `${this.#node.id}.${id}`;
  }

  withdraw({ wire, to }, confirm) {
    const host = split(to)[1], entry = this.#hosts.get(host)?.at;
    const receipt = confirm && entry?.reached && this.supports(host, 'receipts');
    this.bodies.release(wire);
    this.tell(host, { withdraw: wire, ...(receipt && { confirm: true }) });
    if (!receipt) return 'unknown';
    return new Promise(resolve => {
      const done = status => {
        clearTimeout(timer);
        entry.receipts.delete(wire);
        resolve(status);
      };
      const timer = setTimeout(() => done('unknown'), 1500);
      entry.receipts.set(wire, done);
    });
  }

  accepted(origin) {
    if (origin.accepted || !this.supports(origin.host, 'receipts')) return;
    origin.accepted = true;
    this.#respond(origin, { accepted: origin.id });
  }

  #respond(origin, body) {
    if (origin.node && origin.node !== this.nodeOf(origin.host)) return;
    this.tell(origin.host, body);
  }

  /** What an agent there can be set up with, from that host; it asks the agent if it has to. */
  menu(address, { refresh, locale } = {}) {
    const [agent, host] = split(address), entry = this.#hosts.get(host)?.at;
    if (!this.reaches(host)) throw new AgentError('device-away', 'this device is out of reach');
    if (!this.supports(host, 'menus')) throw new AgentError('unsupported', `${this.nameOf(host)} cannot list models yet`);
    return new Promise((resolve, reject) => {
      const id = `m${++this.#asked}`, stop = new AbortController();
      const end = (settle, value) => { clearTimeout(timer); entry.menus.delete(id); stop.abort(); settle(value); };
      const fail = code => end(reject, new AgentError(code, `${agent} on ${this.nameOf(host)} did not list its models`));
      const timer = setTimeout(() => fail('model-list-timeout'), MENU_MS);
      entry.menus.set(id, { fail, done: menu => end(resolve, menu), signal: stop.signal });
      this.tell(host, { menu: id, agent, refresh, lang: locale });
    });
  }

  async #tellMenu({ host, node }, { menu: id, agent, refresh, lang }) {
    let text, reply;
    try {
      if (typeof agent !== 'string' || this.owns(agent)) throw new AgentError('unknown-backend', 'not an agent of this host');
      text = menuText(await this.#menu(agent, { refresh: refresh === true, locale: lang }));
    } catch (error) {
      // Codes only: a diagnostic may name paths or accounts of this host.
      reply = { failed: MENU_FAILURES.has(error.code) ? error.code : 'model-list-failed' };
    }
    // That host may have restarted meanwhile, and ask something else under the same id.
    if (this.nodeOf(host) !== node) return;
    if (text) {
      // Not under the id it sent: a repeated one would take the first list out of reach of its release.
      const own = `menu/${++this.#asked}`;
      reply = this.bodies.publish(node, text, own);
      if (reply.content) setTimeout(() => this.bodies.release(own), MENU_MS).unref?.();
    }
    this.tell(host, { menuOf: id, ...reply });
  }

  async #menuTold({ node, menus }, { menuOf, text, content, failed }) {
    const waiting = menus.get(menuOf);
    if (!waiting) return;
    if (failed) return waiting.fail(MENU_FAILURES.has(failed) ? failed : 'model-list-failed');
    try {
      if (content && !(content.length <= MENU_TEXT)) throw new Error('the list is too long');
      waiting.done(menuRows(JSON.parse(content ? await this.bodies.read(node, content, waiting.signal) : text)));
    } catch { waiting.fail('model-list-failed'); }
  }

  note({ to, as, from, text }, folder) {
    const [there, host] = split(to);
    this.tell(host, { note: text, ...this.#ours(as ?? from), to: there, folder });
  }

  /** The end of an ask that came from there. */
  answer({ origin, state, answer, root }) {
    if (origin.node && origin.node !== this.nodeOf(origin.host)) return;
    const payload = state === 'answered' && this.supports(origin.host, 'bodies')
      ? this.bodies.publish(this.nodeOf(origin.host), answer) : { text: answer };
    this.#respond(origin, { answer: origin.id, state, ...payload, spent: root.spent });
  }

  tell(host, body) {
    const at = this.#hosts.get(host)?.at;
    if (at) this.#node.send(at.node, body);
  }

  // ── what they say ──────────────────────────────────────────────────────────

  #heard(from, body) {
    const entry = this.#seen.get(from), host = entry?.host;
    if (!host || this.nodeOf(host) !== from) return;
    if (body.ask || body.note) {
      // Queue only preparation and admission. Waiting for the model here would deadlock counter-asks.
      // A bare agent name opens a fresh session for every request.
      if (typeof body.to !== 'string' || !body.to.includes('/')) return void this.#admit(entry, body);
      const dest = body.to, previous = entry.queues.get(dest);
      const job = this.#admit(entry, body, previous);
      entry.queues.set(dest, job);
      void job.finally(() => { if (entry.queues.get(dest) === job) entry.queues.delete(dest); });
      return;
    }
    if (body.withdraw) {
      const pending = entry.pending.get(body.withdraw);
      if (pending) { pending.cancelled = true; pending.transfer?.abort(); }
      const status = this.#peers.withdrawn(host, body.withdraw) ?? (pending ? 'cancelled' : 'finished');
      if (body.confirm) this.tell(host, { withdrawn: body.withdraw, status });
    } else if (body.withdrawn) entry.receipts.get(body.withdrawn)?.(body.status);
    else if (body.room) this.#rooms.told(host, body.room);
    else if (body.menu) void this.#tellMenu(entry, body);
    else if (body.menuOf) void this.#menuTold(entry, body);
    else {
      const wire = body.opened ?? body.accepted ?? body.answer;
      if (typeof wire !== 'string' || !wire.startsWith(`${this.#node.id}.`)) return;
      const id = wire.slice(this.#node.id.length + 1);
      if (body.answer) this.#peers.answered(id, host, body);
      else this.#peers.opened(id, host, body.opened ? `${body.to}@${host}` : undefined);
    }
  }

  async #admit(entry, body, previous) {
    const { host, node } = entry;
    const origin = { host, node, id: body.ask };
    const current = () => !origin.cancelled && this.#seen.get(node) === entry;
    if (body.ask) entry.pending.set(body.ask, origin);
    try {
      if (previous) await previous;
      if (!current()) return;
      if (body.ask) {
        let text = body.text;
        if (body.content) {
          origin.transfer = new AbortController();
          text = await this.bodies.read(node, body.content, origin.transfer.signal);
          origin.transfer = undefined;
          if (!current()) return;
        }
        const to = await this.#peers.asked({ ...body, text, origin, current });
        if (to && current()) this.#respond(origin, { opened: body.ask, to });
      } else await this.#peers.noted({ ...body, current });
    } catch (error) {
      if (!current()) return;
      this.#logger?.warn?.(`neighbours: ${error.message}`);
      if (body.ask) this.#respond(origin, { answer: body.ask, state: 'failed', text: error.message, spent: 0 });
    } finally {
      if (body.ask) entry.pending.delete(body.ask);
    }
  }
}
