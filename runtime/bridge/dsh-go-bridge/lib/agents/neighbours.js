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
//   `with` on any of these three                      what goes along with it (peer-with.js)
//   {stored: ref, sha256} | {unstored: ref, text}     a file that came with one is checked and kept, or why not
//   {read: id, share, count, before}                  what was said in this conversation you shared with us?
//   {readOf: id, text | content | failed}             that, or an error code
//   {menu: id, agent, refresh, lang}                  what can this agent of yours be set up with?
//   {menuOf: id, text | content | failed}             its option lists, or an error code
//   {room: {...}}                                     about a room both are in (rooms.js)
//   {event, text, from}                               somebody announced it (later.js)
//   {post: id, ...}                                   any of the first ones, kept on disk until it is {posted: id} (post-line.js)
// Between hosts that both know `post`, what is said goes on when one of them comes back as another
// node. An older host has forgotten it then, and whoever waits is told.
import { cleanCard } from './device-card.js';
import { AgentError } from './errors.js';
import { PeerBodies } from './peer-bodies.js';
import { shareError } from './peer-shares.js';
import { arrivedWith, plain } from './peer-with.js';
import { PeerError } from './peers.js';
import { PostLine } from './post-line.js';

const LOST = 30 * 60_000;
// A phone can join the mesh before it publishes its directory. As in HiveWatch,
// give it time to start, but stop asking pure relays for a directory.
const DIRECTORY_RETRY = [2_000, 5_000, 10_000];

// Longer than the other host allows its agent, so that its own answer arrives first.
const MENU_MS = 50_000, MENU_TEXT = 1024 * 1024, MENU_ROWS = 1000;
const READ_MS = 30_000;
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
  #handing = new Map(); // ref of a file on its way to another host -> { node, done, fail }
  #arriving = new Map(); // our ask -> stops the files that come with its answer
  #line; // what is kept on disk between us and hosts that do so too
  #hosts = new Map(); // host id -> what is known of it: { id, name, agents, at: the entry above }

  constructor({ node, peers, rooms, logger, menu }) {
    this.#node = node;
    this.bodies = new PeerBodies(node);
    this.#peers = peers;
    this.#rooms = rooms;
    this.#logger = logger;
    this.#menu = menu;
    peers.others = rooms.others = this;
    if (peers.post) this.#line = new PostLine({ post: peers.post, peers, others: this, logger, take: (...args) => this.#take(...args) });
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
      const entry = { node: id, reached: false, pending: new Map(), queues: new Map(), receipts: new Map(), menus: new Map(), reads: new Map() };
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
      if (entry.host) queueMicrotask(() => { this.#rooms.reachChanged(entry.host, reached); this.#peers.later?.look(); });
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
        this.#hosts.set(here.id, { id: here.id, name: here.name, agents: here.agents ?? [], sessions: nextSessions, features: here.features, card: cleanCard(here.card), at: entry });
        entry.inbox ??= this.#node.listen(entry.node);
        if (before !== entry) {
          this.#peers.post?.met(here.id);
          queueMicrotask(() => this.#rooms.reachChanged(here.id, true));
        }
        else if (freed) queueMicrotask(() => this.#rooms.hostIdle?.(here.id));
        this.#peers.later?.look();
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
    for (const { fail } of [...entry.menus.values(), ...entry.reads.values()]) fail('device-away');
  }

  /** It is away for good, or back as another node: what only its run knew is lost. */
  #forget(entry) {
    this.#stop(entry);
    this.#rooms.nodeGone?.(entry.node);
    this.bodies.forget(entry.node);
    this.#peers.files?.forget(entry.node);
    for (const [ref, { node }] of this.#handing) if (node === entry.node) this.#unhand(ref, 'the other device is out of reach');
    // The same boot must never send a position twice, even after a long absence.
    const feed = this.#node.feeds.get(`to/${entry.node}`);
    if (feed) feed.trim(feed.head);
    this.#seen.delete(entry.node);
    if (this.#hosts.get(entry.host)?.at !== entry) return;
    const { name } = this.#hosts.get(entry.host);
    this.#hosts.delete(entry.host);
    const why = `${name} is out of reach`;
    (this.#peers.post ?? this.#peers).lost(entry.host, why);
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

  /** What the devices that can be reached now are and can build, as far as they tell. */
  cards() {
    return [...this.#hosts.values()].filter(({ id, card }) => card && this.reaches(id)).map(({ id: host, card }) => ({ host, card }));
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
    const { busy, waiting, doing, still, mode, modes, model, effort, syntheticBypass } = session ?? {};
    return label && { key: address, ...(agent ? { agent } : {}), host, label: `${label} on ${known.name}`, ...(this.reaches(host) ? { busy, waiting, doing, still, ...(mode ? { mode } : {}), ...(Array.isArray(modes) ? { modes } : {}), ...(model ? { model } : {}), ...(effort ? { effort } : {}), ...(syntheticBypass ? { syntheticBypass } : {}) } : { out: true }) };
  }

  /** Our own sessions as others know them. */
  #ours(key) {
    return { from: `${key}@${this.#rooms.self}`, label: this.#peers.describe(key)?.label ?? this.#rooms.labelOf(key) };
  }

  ask(ask, folder) {
    const [to, host] = split(ask.to), body = words => ({ ask: ask.wire, root: ask.root.trace, parent: ask.ctx.origin?.id ?? ask.ctx.wire,
      ...this.#ours(ask.as ?? ask.from), ...(ask.label ? { label: ask.label } : {}), to, folder, ...words, limit: ask.lent, ...(ask.root.later ? { later: ask.root.later } : {}), ...(ask.with ? { with: ask.with } : {}), ...(ask.mode ? { mode: ask.mode } : {}) });
    if (this.#peers.post?.ask(ask, host, body({ text: ask.text }))) return;
    // Legacy hosts echo the ask field verbatim. Scope it to this run even on those links.
    const payload = this.supports(host, 'bodies') ? this.bodies.publish(this.nodeOf(host), ask.text, ask.wire) : { text: ask.text };
    this.tell(host, body(payload));
  }

  requestId(id) {
    return `${this.#node.id}.${id}`;
  }

  withdraw({ wire, to }, confirm) {
    const host = split(to)[1], entry = this.#hosts.get(host)?.at;
    const receipt = confirm && entry?.reached && this.supports(host, 'receipts');
    this.bodies.release(wire);
    this.#arriving.get(wire)?.abort();
    const body = { withdraw: wire, ...(receipt && { confirm: true }) };
    if (!this.#peers.post?.withdraw(wire, body)) this.tell(host, body);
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
    if (origin.post || origin.accepted || !this.supports(origin.host, 'receipts')) return;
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

  // ── files on their way, and conversations to read back ─────────────────────

  /** Resolves to true once the host at `node` has checked and kept all of these; rejects when it will not. */
  handed(node, files) {
    const all = Promise.all(files.map(({ ref }) => new Promise((done, fail) => this.#handing.set(ref, { node, done, fail })))).then(() => true);
    all.catch(() => {}); // not everybody waits for it
    return all;
  }

  /** Nobody needs these any more. */
  drop(files) {
    for (const { ref } of files) this.#unhand(ref, 'it was taken back');
  }

  #unhand(ref, why) {
    this.#peers.files.release(ref);
    this.#handing.get(ref)?.fail(new PeerError(why));
    this.#handing.delete(ref);
  }

  /** The files that came with a message, checked and kept. The other host learns of each, or why it is not. */
  async #take({ host, node }, files, signal) {
    const tell = body => { if (this.nodeOf(host) === node) this.tell(host, body); };
    try {
      const kept = await this.#peers.files.take(node, files, signal);
      for (const { ref, sha256 } of kept) tell({ stored: ref, sha256 });
      return kept;
    } catch (error) {
      for (const file of files) tell({ unstored: file?.ref, text: error.message });
      throw error;
    }
  }

  /** What was said in a conversation another host shared with this one. */
  async readShared({ id: share, host }, { count, before }, signal) {
    const address = `share/${share}@${host}`, entry = this.#hosts.get(host)?.at;
    if (!this.reaches(host)) throw new PeerError(`${address} is on ${this.nameOf(host)}, which is out of reach now; read it when that device is back`);
    if (!this.supports(host, 'with')) throw new PeerError(`${this.nameOf(host)} has to be updated before its conversations can be read`);
    const id = `r${++this.#asked}`;
    let timer, abort;
    try {
      const { text, content, failed } = await new Promise((done, reject) => {
        const fail = () => reject(new PeerError(`${this.nameOf(host)} went out of reach before it sent ${address}`));
        timer = setTimeout(() => reject(new PeerError(`${this.nameOf(host)} did not send ${address} in time; try again`)), READ_MS);
        abort = () => reject(signal.reason);
        signal?.addEventListener('abort', abort, { once: true });
        entry.reads.set(id, { done, fail });
        this.tell(host, { read: id, share, count, before });
      });
      if (failed) throw shareError(failed, address);
      return content ? await this.bodies.read(entry.node, content, signal) : String(text);
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener('abort', abort);
      entry.reads.delete(id);
    }
  }

  /** `host` is the one behind this link, whatever the message says. All devices linked here are the same person's. */
  async #tellShared({ host, node }, { read, share, count, before }) {
    let reply;
    try {
      const text = await this.#peers.shared(share, { host }, { count, before }), own = `read/${++this.#asked}`;
      if (this.nodeOf(host) !== node) return;
      reply = this.bodies.publish(node, text, own);
      if (reply.content) setTimeout(() => this.bodies.release(own), 2 * READ_MS).unref?.();
    } catch (error) {
      reply = { failed: error.code ?? 'gone' };
    }
    if (this.nodeOf(host) === node) this.tell(host, { readOf: read, ...reply });
  }

  /** An answer counts once the files that came with it are here, or will not be. */
  async #answered(entry, id, body) {
    const { host } = entry, wire = body.answer, stop = new AbortController(), { files: sent } = body.with ?? {};
    if (!sent || !this.#peers.awaits(id, host)) {
      if (Array.isArray(sent)) for (const file of sent) this.tell(host, { unstored: file?.ref, text: 'the answer is not needed any more' });
      return this.#peers.answered(id, host, body);
    }
    this.#arriving.set(wire, stop);
    let files, lost;
    try { files = await this.#take(entry, arrivedWith({ files: sent }, host).files ?? [], stop.signal); } catch (error) { lost = error.message; } finally { this.#arriving.delete(wire); }
    if (this.nodeOf(host) === entry.node) this.#peers.answered(id, host, { ...body, files, lost });
  }

  note(item, folder) {
    const { to, as, from, text, mode, wake, lent, root, with: along } = item, [there, host] = split(to);
    const body = { note: text, ...this.#ours(as ?? from), to: there, folder, ...(along ? { with: along } : {}), ...(mode ? { mode } : {}),
      ...(wake ? { wake: true, limit: lent, root: root.trace, ...(root.later ? { later: root.later } : {}) } : {}) };
    if (!this.#peers.post?.note(item, host, body)) this.tell(host, body);
  }

  /** To every host that knows events; how many. */
  announce(body) {
    const hosts = [...this.#hosts.keys()].filter(host => this.supports(host, 'later'));
    for (const host of hosts) this.tell(host, body);
    return hosts.length;
  }

  /** The end of an ask that came from there. */
  answer({ origin, state, answer, root, given }) {
    if (origin.post) return this.#peers.post.answer(origin, { answer: origin.id, state, text: answer, spent: root.spent, ...(given ? { with: { files: given } } : {}) });
    if (origin.node && origin.node !== this.nodeOf(origin.host)) return void (given && this.drop(given));
    const payload = state === 'answered' && this.supports(origin.host, 'bodies')
      ? this.bodies.publish(this.nodeOf(origin.host), answer) : { text: answer };
    this.#respond(origin, { answer: origin.id, state, ...payload, spent: root.spent, ...(given ? { with: { files: given } } : {}) });
  }

  tell(host, body) {
    const at = this.#hosts.get(host)?.at;
    if (at) this.#node.send(at.node, body);
  }

  // ── what they say ──────────────────────────────────────────────────────────

  #heard(from, body) {
    const entry = this.#seen.get(from), host = entry?.host;
    if (!host || this.nodeOf(host) !== from || this.#line?.heard(entry, body)) return;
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
    else if (body.event) this.#peers.later?.heard(host, body);
    else if (body.read) void this.#tellShared(entry, body);
    else if (body.readOf) entry.reads.get(body.readOf)?.done(body);
    else if (body.stored) {
      if (!this.#peers.files?.stored(from, body)) return;
      this.#handing.get(body.stored)?.done();
      this.#handing.delete(body.stored);
    } else if (body.unstored) { if (this.#handing.get(body.unstored)?.node === from) this.#unhand(body.unstored, plain(body.text)); }
    else {
      const wire = body.opened ?? body.accepted ?? body.answer;
      if (typeof wire !== 'string' || !wire.startsWith(`${this.#node.id}.`)) return;
      const id = wire.slice(this.#node.id.length + 1);
      if (body.answer) void this.#answered(entry, id, body);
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
      const along = body.with && arrivedWith(body.with, host);
      if (along?.files) {
        origin.transfer = new AbortController();
        along.files = await this.#take(entry, along.files, origin.transfer.signal);
        origin.transfer = undefined;
        if (!current()) return;
      }
      if (body.ask) {
        let text = body.text;
        if (body.content) {
          origin.transfer = new AbortController();
          text = await this.bodies.read(node, body.content, origin.transfer.signal);
          origin.transfer = undefined;
          if (!current()) return;
        }
        const to = await this.#peers.asked({ ...body, text, origin, current, with: along });
        if (to && current()) this.#respond(origin, { opened: body.ask, to });
      } else await this.#peers.noted({ ...body, current, with: along });
    } catch (error) {
      if (!current()) return;
      this.#logger?.warn?.(`neighbours: ${error.message}`);
      if (body.ask) this.#respond(origin, { answer: body.ask, state: 'failed', text: error.message, spent: 0 });
    } finally {
      if (body.ask) entry.pending.delete(body.ask);
    }
  }
}
