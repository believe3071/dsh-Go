// What agents have said to each other and is not over: kept on disk before it is sent, so that it goes
// on after a restart of either host and after any time out of reach.
//
//   stored -> arrived -> given -> taken -> answered | failed | expired | interrupted | withdrawn
//
// `stored` is here, `arrived` on the host it is for, `given` handed to the session, `taken` once the
// session has it for sure; a note is over then. An answer goes back the same way, as `reply`.
//
// A host is another node in every run (two nodes under one id make one of them retire), so this is
// laid over the host ids: what is for a host goes to whichever node it is now, until that host says it
// has kept it. It may come twice, and is known by its id then (post-line.js). What was `taken` when this
// host went away may have been done, so it is `interrupted` and told, never given again; what was `given`
// goes on only when the record of the session shows that it never had it (post-mark.js).
import { join } from 'node:path';
import { newId } from '../hive/feed.js';
import { PostFile } from './post-file.js';
import { had, markOf } from './post-mark.js';

const MINUTE = 60_000, DAY = 24 * 60 * MINUTE;
const WAITS = 3 * DAY; // for a session to take it
const ANSWERS = 7 * DAY; // for another host to answer
const SHOWN = DAY, LONG = 4_000, BEGUN = 200;
const REMEMBERED = ANSWERS + DAY; // longer than anybody sends it again
const RESEND = 2 * MINUTE, RETRY = 1_000, RETRY_MOST = 5 * MINUTE, TRIES = 3;
const HOST = 'this host';
const RESTARTED = 'its host restarted before it was done; it may be done in part, so look at what is there before you ask again';
const FILES = 'the host restarted before its files were there; they have to be sent again';

const waits = ({ state }) => state === 'stored' || state === 'arrived';
const isOpen = ask => ask.state === 'open';
const stateOf = outcome => (['answered', 'expired', 'interrupted', 'withdrawn'].includes(outcome) ? outcome : 'failed');
const whyOf = ({ state, answer }) => (state === 'answered' ? undefined : answer || { unanswered: 'it ended its turn without answering', stopped: 'it was stopped' }[state]);
/** Under which a message from another host is kept: its id is that host's word. */
export const incoming = (host, id) => `${host}:${id}`;

export class Post {
  #peers;
  #node;
  #logger;
  #clock;
  #file;
  #rows = new Map(); // id -> what is known of a message; its words are kept apart, as `t/<id>`
  #asks = new Map(); // id -> the ask in peers.js
  #ctxs = new Map(); // id of a note that wakes -> what its turn is about
  #sent = new Map(); // id of what is on its way to another host -> when it was last sent
  #roots = new WeakMap(); // a request of the person's -> its name on disk
  #rousing = new Map(); // session -> { wait, timer }
  #hub; // what peers.js lends (see `keep` there)
  #restored = false;
  #disposed = false;
  #timer;
  #since; // when this run began
  #unkept = new Set(); // sessions whose messages wait for the disk
  #loose = new Set(); // id of what was shown as not kept
  #told = true; // whether other hosts were last told that they can rely on it
  /** How it goes between hosts (post-line.js). */
  line;
  /** Once what was kept is back in peers.js. */
  ready;

  constructor({ peers, node, dataRoot, logger, clock = { now: Date.now, set: setTimeout, clear: clearTimeout } }) {
    this.#peers = peers;
    this.#node = node;
    this.#logger = logger;
    this.#clock = clock;
    this.#since = clock.now();
    this.#file = new PostFile(join(dataRoot, 'hive', 'post.jsonl'), logger);
    for (const [key, value] of this.#file.values) if (key.startsWith('m/')) this.#rows.set(value.id, value);
    // The host may have been cut off between writing that something is over and letting go of the rest.
    for (const key of [...this.#file.values.keys()]) {
      const row = this.#rows.get(key.slice(2));
      if (key.startsWith('t/') ? !row || row.over : key.startsWith('o/') && row?.over) this.#file.set(key, undefined);
    }
  }

  attach(hub) {
    this.#hub = hub;
    hub.number(this.#file.values.get('n') ?? 0);
    // A room's budget is the room's own, which has to be there first.
    this.ready = Promise.resolve(this.#peers.rooms?.ready).then(() => this.#restore());
    this.#again();
  }

  dispose() {
    this.#disposed = true;
    this.#clock.clear(this.#timer);
    for (const { timer } of this.#rousing.values()) this.#clock.clear(timer);
    this.#file.close();
  }

  /** Whether other hosts can rely on it. */
  get kept() {
    return this.#file.kept;
  }

  // ── what is kept ───────────────────────────────────────────────────────────

  #of(ask) {
    return this.#rows.get(ask.origin ? incoming(ask.origin.host, ask.origin.id) : ask.wire);
  }

  #new(row, words, letter) {
    this.#rows.set(row.id, row);
    this.#turn(row, row.state, undefined, [...(words ? [[`t/${row.id}`, words]] : []), ...(letter ? [[`o/${row.id}`, letter]] : [])]);
    return row;
  }

  #became(row, state, why) {
    row.state = state;
    if (why) row.why = why.slice(0, 500);
    (row.at ??= {})[state] = this.#clock.now();
  }

  #turn(row, state, why, more) {
    this.#became(row, state, why);
    this.#save([row], more);
  }

  /** `more`: [key, value] of what is only true together with that. */
  #save(rows, more = []) {
    if (this.#disposed) return;
    for (const row of rows) {
      const ask = this.#asks.get(row.id);
      if (ask) row.root = this.#rootOf(ask.root);
    }
    this.#file.setAll([...rows.map(row => [`m/${row.id}`, row]), ...more]);
    for (const row of rows) this.#show(row);
  }

  /** Whether a message that is not over would be gone with this run. */
  unkept({ ask, id }) {
    const row = ask ? this.#of(ask) : this.#rows.get(id);
    return Boolean(row && !this.#disposed && !row.over && !row.reply && !this.#file.written(`m/${row.id}`));
  }

  /** Whether the disk does not say something older of it, which would count after a restart. */
  sure(id) {
    return !this.#file.stale(`m/${id}`);
  }

  #show(row) {
    const { id, kind, mode, wake, no, from, to, state, why, at, reply } = row, key = `p/${id}`;
    this.#node.feed('hive').append({ post: { id, kind, mode, wake, ask: no, from, to, state, why, at, reply, ...(this.unkept({ id }) ? { unkept: true } : {}) } }, { k: key, x: key });
    if (this.unkept({ id })) this.#loose.add(id); else this.#loose.delete(id);
  }

  #words(id) {
    return this.#file.values.get(`t/${id}`) ?? {};
  }

  #end(row, state, why, more = []) {
    if (state) this.#became(row, state, why);
    row.over = this.#clock.now();
    row.aside = row.mark = undefined;
    this.#save([row], [[`t/${row.id}`, undefined], [`o/${row.id}`, undefined], ...more]);
    this.#sent.delete(row.id);
    this.#peers.others?.bodies.release(row.id);
    this.#asks.delete(row.id);
    this.#ctxs.delete(row.id);
  }

  #rootOf(root) {
    if (!this.#roots.has(root)) this.#roots.set(root, newId());
    const { spent, limit, trace, later, room, with: along } = root;
    return { id: this.#roots.get(root), spent, limit, trace, later, room, with: along };
  }

  /** A turn that is about no ask, and not about all of a request either: what was asked in it belongs together. */
  #onOf(ctx) {
    if (!this.#roots.has(ctx)) this.#roots.set(ctx, newId());
    return { id: this.#roots.get(ctx), with: ctx.with };
  }

  #askRow(ask, more) {
    const { id: no, from, as, label, to, ctx, root, mode, lent } = ask;
    this.#file.set('n', Math.max(this.#file.values.get('n') ?? 0, Number(no.slice(1))));
    return {
      kind: 'ask', no, mode, from, as, label, to, lent, root: this.#rootOf(root),
      // What it is asked for, when that is an ask itself: one not kept here is gone after a restart.
      within: ctx === root || ctx.state === undefined ? undefined : this.#of(ctx)?.id ?? '-',
      on: ctx !== root && ctx.state === undefined ? this.#onOf(ctx) : undefined,
      fromCwd: this.#peers.describe(from)?.cwd, toLabel: this.#peers.describe(to)?.label, ...more,
    };
  }

  // ── what peers.js tells ────────────────────────────────────────────────────

  /** `item` is about to wait for the session `key`. */
  put(key, item) {
    if (this.#disposed) return;
    const { kind, ask } = item, toCwd = this.#peers.describe(key)?.cwd;
    if (kind === 'reply') {
      const row = this.#of(ask);
      if (!row) return;
      Object.assign(row, { outcome: ask.state, reply: 'stored', lent: undefined });
      this.#turn(row, stateOf(ask.state), whyOf(ask), [[`t/${row.id}`, { text: ask.answer, given: ask.given, lost: ask.lost, remote: ask.remote }]]);
      this.#rouse(key);
    } else if (kind === 'ask') {
      // An older host takes its question for lost as soon as this one restarts.
      if (ask.origin && !ask.origin.post) return;
      ask.wire ??= ask.origin ? undefined : newId();
      const known = this.#of(ask), more = this.#askRow(ask, { to: key, toCwd });
      if (known) { Object.assign(known, more, { in: undefined }); this.#asks.set(known.id, ask); this.#save([known]); this.#report(known); }
      else {
        this.#asks.set(ask.wire, ask);
        this.#new({ id: ask.wire, ...more, settled: ask.settled ? true : undefined, state: 'stored' }, { text: ask.text, with: ask.with });
      }
      this.#rouse(key);
    } else {
      const known = item.id && this.#rows.get(item.id), more = item.wake ? { wake: true, root: this.#rootOf(item.ctx.root), on: this.#onOf(item.ctx) } : {};
      if (known) { Object.assign(known, { to: key, toCwd, in: undefined, ...more }); this.#save([known]); }
      else this.#new({ id: item.id ??= newId(), kind, ...more, from: item.from, as: item.as, to: key, toCwd, mode: item.mode, toLabel: this.#peers.describe(key)?.label, state: 'stored' }, { text: item.text, with: item.with });
      if (!item.wake) return;
      this.#ctxs.set(item.id, item.ctx);
      this.#rouse(key);
    }
  }

  #each(items, change) {
    if (this.#disposed) return;
    for (const item of items ?? []) {
      const row = item.ask ? this.#of(item.ask) : this.#rows.get(item.id);
      if (row && !row.over) change(row, item.kind);
    }
  }

  /** False when it must not be handed over now: the disk goes on saying that it waits, so a restart would do it again. */
  given(key, { id, text, items }) {
    const mark = markOf({ id, text }), rows = [], before = [];
    // One it has and is only reminded of has come further already.
    this.#each(items?.filter(({ again }) => !again), (row, kind) => {
      rows.push(row);
      before.push({ state: row.state, reply: row.reply, mark: row.mark, at: row.at });
      Object.assign(row, { mark }, kind === 'reply' ? { reply: 'given' } : { state: 'given', at: { ...row.at, given: this.#clock.now() } });
    });
    if (rows.length === 0) return true;
    this.#save(rows);
    if (rows.every(row => this.sure(row.id))) {
      for (const row of rows) if (!row.reply) this.#report(row);
      return true;
    }
    rows.forEach((row, n) => Object.assign(row, before[n]));
    this.#save(rows);
    this.#unkept.add(key);
    return false;
  }

  took(key, { items, ctx }) {
    const about = ctx?.state !== undefined && this.#of(ctx);
    if (about && !about.over && about.aside) { about.aside = undefined; this.#save([about]); }
    this.#each(items, (row, kind) => {
      if (kind === 'reply') { row.reply = 'taken'; return this.#end(row); }
      row.aside = undefined;
      if (kind === 'note') this.#end(row, 'taken'); else this.#turn(row, 'taken');
      this.#report(row);
    });
  }

  /** `unknown`: it may have the message all the same. */
  failed({ id, items }, unknown) {
    if (!unknown) this.#file.set(`g/${id}`, undefined);
    this.#each(items?.filter(({ again }) => !again), (row, kind) => {
      if (kind === 'reply') {
        row.reply = unknown ? 'interrupted' : 'stored';
        return unknown ? this.#end(row) : this.#save([row]);
      }
      if (unknown && kind === 'ask') return; // peers.js ends it
      if (unknown) return this.#undone(row, 'interrupted', 'it is not known whether it was read');
      this.#turn(row, row.origin ? 'arrived' : 'stored');
      this.#report(row);
    });
  }

  /** A note that was to wake its session and will not come to it any more. */
  undelivered({ id }, why) {
    const row = this.#rows.get(id);
    if (!this.#disposed && row && !row.over) this.#undone(row, 'failed', why);
  }

  /** A turn of `key` is over: an ask it has and did not answer waits for what it asked for in turn. */
  turned(key) {
    if (this.#disposed) return;
    for (const row of this.#rows.values()) {
      if (row.kind === 'ask' && row.to === key && row.state === 'taken' && !row.over && !row.aside) { row.aside = true; this.#save([row]); }
    }
  }

  /** Nobody waits for this ask, or for its answer, any more. */
  over(ask) {
    const row = this.#of(ask);
    if (this.#disposed || !row || row.over) return;
    if (row.reply) this.#end(row);
    else this.#end(row, isOpen(ask) ? 'withdrawn' : stateOf(ask.state), whyOf(ask));
  }

  /** Whether the end of this ask, which its asker has not had, outlives the session that asked. */
  keeps(ask) {
    const row = this.#of(ask);
    if (this.#disposed) return true;
    if (row?.reply === 'stored') { queueMicrotask(() => this.#bring(ask.from)); return true; }
    this.over(ask);
    return false;
  }

  // ── what a room said, which a member may have had (rooms.js) ────────────────

  /** `ids` are about to be handed to the session `key`, as the member `seat`. */
  telling({ id, text }, rows) {
    if (!this.#disposed && rows.length > 0) this.#file.set(`g/${id}`, { mark: markOf({ id, text }), rows, time: this.#clock.now() });
  }

  told(id) {
    if (!this.#disposed) this.#file.set(`g/${id}`, undefined);
  }

  /** It is known of these `ids` of one member; the delivery may have had more, also for other rooms. */
  settled(id, { room, seat, ids }) {
    const held = this.#file.values.get(`g/${id}`);
    if (!held) return;
    const rows = held.rows.map(row => (row.room === room && row.seat === seat ? { ...row, ids: row.ids.filter(each => !ids.includes(each)) } : row)).filter(row => row.ids.length > 0);
    if (rows.length === 0) this.told(id); else if (!this.#disposed) this.#file.set(`g/${id}`, { ...held, rows });
  }

  /** Whether the session `key` has what this is the mark of (post-mark.js). */
  async had(key, mark) {
    const known = await had(() => this.#hub.read(key), mark);
    // DSH outlives this host, and may still have it in its queue.
    return known === 'no' && /^dsh(-desktop)?\//.test(key) ? undefined : known;
  }

  /** What was handed to this member and never confirmed: [id of the delivery, its mark, key, ids]. */
  unsure(room, seat) {
    return [...this.#file.values].flatMap(([name, value]) => (name.startsWith('g/')
      ? value.rows.filter(row => row.room === room && row.seat === seat).map(({ key, ids }) => ({ id: name.slice(2), mark: value.mark, key, ids })) : []));
  }

  // ── what peers.js had forgotten ────────────────────────────────────────────

  /** What is still waiting for this session. */
  left(key) {
    if (!this.#restored || this.#disposed) return [];
    const items = [];
    for (const row of this.#rows.values()) {
      if (row.over || row.in) continue;
      const ask = this.#asks.get(row.id);
      if (row.reply === 'stored' && row.from === key) items.push({ kind: 'reply', ask });
      else if (row.to !== key || row.host || !waits(row)) continue;
      else if (row.kind === 'ask') items.push({ kind: 'ask', ask });
      else items.push({ kind: 'note', id: row.id, from: row.from, as: row.as, mode: row.mode, ...(row.wake ? { wake: true, ctx: this.#ctxs.get(row.id) } : {}), ...this.#words(row.id) });
    }
    return items;
  }

  /** Whether something is on its way to `key`, for which it may be opened again. That another host names it (`in`) is no reason to. */
  holds(key) {
    return [...this.#rows.values()].some(row => !row.over && !row.in && (row.kind === 'ask' ? row.from === key || row.to === key : row.wake && row.to === key));
  }

  /** How far an ask to another host has come, for who waits for it. */
  words(ask) {
    const row = this.#of(ask);
    if (!row?.host || row.over || row.legacy) return undefined;
    const name = this.#peers.others.nameOf(row.host);
    if (row.state === 'stored') return this.#peers.others.reaches(row.host) ? `on its way to ${name}` : `kept here until ${name} can be reached again`;
    if (row.state === 'arrived') return `arrived at ${name}, which has not handed it over yet`;
    return row.state === 'given' ? 'handed to it, and not confirmed yet' : undefined;
  }

  // ── to other hosts (neighbours.js) ─────────────────────────────────────────

  /** What `host` is to be told, until it says that it has kept it. */
  #mail(host, id, body) {
    const row = this.#letter(host, id, body);
    this.#file.set(`o/${id}`, row);
    this.#carry(row);
  }

  #letter(host, id, body) {
    return { id, host, body, time: this.#clock.now(), ...(body.with?.files ? { run: this.#run(host) } : {}) };
  }

  #run(host) {
    return `${this.#node.id}/${this.#peers.others.nodeOf(host)}`;
  }

  #carry(row) {
    // Before it goes out, also after days switched off: later than this the other host may not know that it had it.
    const most = row.body.answer ? ANSWERS : WAITS;
    if (this.#clock.now() - row.time > most) return this.#lapse(row, 'expired', `${this.#peers.others.nameOf(row.host)} could not be reached for ${most / DAY} days`);
    // One that only cannot write just now still knows what an answer to its own ask is.
    if ((row.body.ask || row.body.note) && !this.#peers.others.supports(row.host, 'post')) return;
    // Files are offered by one run of this host to one of the other.
    if (row.run && row.run !== this.#run(row.host)) {
      if (!row.body.answer) return this.#lapse(row, 'failed', FILES);
      const { with: _files, ...body } = row.body;
      Object.assign(row, { run: undefined, body: { ...body, unfiled: FILES } });
      this.#file.set(`o/${row.id}`, row);
    }
    this.#sent.set(row.id, this.#clock.now());
    this.line.carry(row);
  }

  #letGo(id) {
    if (!this.#file.values.has(`o/${id}`)) return;
    this.#file.set(`o/${id}`, undefined);
    this.#sent.delete(id);
    this.#peers.others?.bodies.release(id);
  }

  *#mailTo(host) {
    for (const [key, row] of [...this.#file.values]) if (key.startsWith('o/') && (!host || row.host === host)) yield row;
  }

  ask(ask, host, body) {
    if (this.#disposed) return true;
    const legacy = !this.#peers.others.supports(host, 'post'), letter = legacy ? undefined : this.#letter(host, ask.wire, body);
    this.#asks.set(ask.wire, ask);
    this.#new({ id: ask.wire, ...this.#askRow(ask, { host, legacy: legacy || undefined, settled: ask.settled ? true : undefined }), state: 'stored' }, undefined, letter);
    if (legacy) return false;
    this.#carry(letter);
    return true;
  }

  note(item, host, body) {
    if (this.#disposed) return true;
    if (!this.#peers.others.supports(host, 'post')) return false;
    const id = item.id = newId(), letter = this.#letter(host, id, body);
    this.#new({ id, kind: 'note', from: item.from, as: item.as, to: item.to, mode: item.mode, wake: item.wake, toLabel: this.#peers.describe(item.to)?.label, host, state: 'stored' }, { text: item.text.slice(0, BEGUN) }, letter); // for #undone: the rest goes with the letter
    this.#carry(letter);
    return true;
  }

  /** False for an ask that went to an older host. */
  withdraw(wire, body) {
    const row = this.#rows.get(wire);
    if (!row || row.legacy) return false;
    this.#letGo(wire);
    this.#mail(row.host, `withdraw/${wire}`, body);
    return true;
  }

  /** The end of an ask that came from `host`. */
  answer({ host, id }, body) {
    if (this.#disposed) return;
    const row = this.#rows.get(incoming(host, id));
    if (!row || row.over) return this.#mail(host, `answer/${id}`, body);
    const letter = this.#letter(host, `answer/${id}`, body);
    this.#end(row, stateOf(body.state), whyOf({ state: body.state, answer: body.text }), [[`o/${letter.id}`, letter]]);
    this.#carry(letter);
  }

  /** `host` has kept it. */
  posted(host, id) {
    if (this.#file.values.get(`o/${id}`)?.host !== host) return;
    this.#letGo(id);
    const row = this.#rows.get(id);
    if (row && !row.over && row.state === 'stored') this.#turn(row, 'arrived');
  }

  /** The number of an ask of ours that `host` tells of. */
  numberOf(host, wire) {
    const row = this.#rows.get(wire);
    return row?.host === host && !row.over && !row.reply ? row.no : undefined;
  }

  /** How far something of ours has come at `host`. */
  became(host, { became, state, to, why }) {
    const row = this.#rows.get(became);
    if (!row || row.host !== host || row.over || row.reply) return;
    if (row.kind === 'ask') {
      if (typeof to === 'string') { row.to = `${to}@${host}`; this.#peers.opened(row.no, host, row.to); }
      if (state === 'taken') this.#peers.opened(row.no, host);
      if (['arrived', 'given', 'taken'].includes(state)) this.#turn(row, state);
    } else if (['failed', 'expired', 'interrupted'].includes(state)) this.#undone(row, state, String(why ?? state));
    else if (state === 'taken') this.#end(row, state);
    else if (['arrived', 'given'].includes(state)) this.#turn(row, state);
  }

  /** Tell the host something came from how far it is. */
  #report(row) {
    if (!row.origin) return;
    const { origin: { host, id }, state, why, there } = row;
    this.#peers.others.tell(host, { became: id, state, ...(there ? { to: there } : {}), ...(why ? { why } : {}) });
  }

  /** `host` is there, perhaps as another node than before. */
  met(host) {
    if (this.#disposed || !this.#restored) return;
    for (const row of this.#mailTo(host)) this.#carry(row);
    for (const row of this.#rows.values()) {
      if (row.origin?.host === host && (!row.over || (row.kind === 'note' && this.#clock.now() - row.over < SHOWN))) this.#report(row);
    }
  }

  /** The node `host` was is gone: with it what only its run knew. */
  lost(host, why) {
    if (this.#disposed) return;
    for (const row of this.#mailTo(host)) if (row.body.with?.files && !row.body.answer) this.#lapse(row, 'failed', why);
    for (const row of [...this.#rows.values()]) if (row.host === host && row.legacy && !row.over && !row.reply) this.#fail(row, 'failed', why);
    for (const ask of this.#hub.asks.values()) if (ask.origin?.host === host && !ask.origin.post) this.#peers.withdrawn(host, ask.origin.id);
  }

  // ── from other hosts (post-line.js) ────────────────────────────────────────

  knows(host, id) {
    return this.#rows.has(incoming(host, id));
  }

  /** A message of `host`, whole: it may be confirmed after this, and throws when it may not. `args` is what peers.js is to be told. */
  arrived(host, id, kind, { text, with: along, ...args }) {
    if (this.#disposed) throw new Error('this host is closing');
    const row = { id: incoming(host, id), kind, mode: args.mode, from: args.from, to: args.to, origin: { host, id }, in: args, state: 'arrived', at: { arrived: this.#clock.now() } };
    const [words, known] = [`t/${row.id}`, `m/${row.id}`];
    if (!this.#file.setAll([[words, { text, with: along }], [known, row]])) {
      this.#file.setAll([[words, undefined], [known, undefined]]);
      throw new Error('a message could not be kept; its host will send it again');
    }
    this.#rows.set(row.id, row);
    this.#show(row);
    return row;
  }

  /** Whether it has still to be brought to its session. */
  wants(row) {
    return !this.#disposed && !row.over;
  }

  argsOf(row) {
    return { ...row.in, ...this.#words(row.id) };
  }

  /** It went to this session, which `there` is called on its own host. */
  opened(row, there) {
    if (row.over) return;
    Object.assign(row, { there, in: undefined });
    this.#save([row]);
    this.#report(row);
  }

  /** Nobody here will have it. */
  refused(row, state, why) {
    if (row.over) return;
    if (row.kind === 'note') return this.#undone(row, state, why);
    this.answer(row.origin, { answer: row.origin.id, state, text: why, spent: 0 });
  }

  withdrawn(host, id) {
    const row = this.#rows.get(incoming(host, id));
    if (!row || row.over) return false;
    this.#end(row, 'withdrawn');
    return true;
  }

  // ── when it does not work out ──────────────────────────────────────────────

  /** A note that was not read, or may not have been: whoever left it learns it at the next thing it does. */
  #undone(row, state, why) {
    const { text } = this.#words(row.id);
    this.#end(row, state, why);
    if (row.origin) return this.#report(row);
    if (row.from === HOST || this.#peers.others?.owns(row.from)) return;
    this.#notice(row.from, `Your note to ${row.toLabel ? `${row.toLabel} (${row.to})` : row.to} ${state === 'interrupted' ? 'may not have been read' : 'was not delivered'}: ${why}.${text ? ` It began: ${JSON.stringify(text.slice(0, BEGUN))}` : ''}`);
  }

  #notice(key, text) {
    const party = this.#hub.party(key), item = { kind: 'note', from: HOST, text };
    this.put(key, item);
    party.inbox.push(item);
  }

  /** An ask of ours that will have no answer. */
  #fail(row, state, why) {
    const ask = this.#asks.get(row.id);
    if (!row.origin) this.#hub.party(row.from);
    if (row.host) return this.#peers.answered(row.no, row.host, { state, text: why, spent: 0 });
    for (const party of this.#hub.parties.values()) party.inbox = party.inbox.filter(item => item.kind !== 'ask' || item.ask !== ask);
    for (const child of [...this.#hub.asks.values()]) if (child.ctx === ask && isOpen(child)) this.#hub.withdraw(child);
    this.#hub.settle(ask, state, why);
  }

  /** What could not be brought to another host. */
  #lapse({ id, host, body }, state, why) {
    this.#letGo(id);
    const row = this.#rows.get(id);
    if (row?.over) return;
    if (row?.kind === 'note') return this.#undone(row, state, why);
    if (row) {
      // It may have arrived with only the word of that lost.
      if (state === 'expired') this.#mail(host, `withdraw/${id}`, { withdraw: id });
      return this.#fail(row, state, why);
    }
    const asked = body.answer && this.#rows.get(incoming(host, body.answer));
    if (asked) this.#notice(asked.to, `Your answer to ${asked.from} was not delivered: ${why}.`);
  }

  #again() {
    this.#timer = this.#clock.set(() => { this.#look(); this.#again(); }, MINUTE);
    this.#timer?.unref?.();
  }

  #look() {
    if (!this.#restored) return;
    const now = this.#clock.now(), { others } = this.#peers;
    for (const row of this.#mailTo()) {
      if (now - row.time > WAITS || (others.reaches(row.host) && now - (this.#sent.get(row.id) ?? 0) > RESEND)) this.#carry(row);
    }
    for (const [name, { time }] of [...this.#file.values]) if (name.startsWith('g/') && now - time > REMEMBERED) this.#file.set(name, undefined);
    this.#expire();
    this.#file.tidy();
    if (this.kept !== this.#told) { this.#told = this.kept; this.#peers.rooms?.look(); }
    if (!this.kept) return;
    for (const id of [...this.#loose]) if (this.#rows.has(id)) this.#show(this.#rows.get(id)); else this.#loose.delete(id);
    // Nothing else would bring up again what could not be handed over.
    const waiting = [...this.#unkept];
    this.#unkept.clear();
    for (const key of waiting) this.#bring(key);
  }

  #expire() {
    const now = this.#clock.now(), days = time => `${time / DAY} days`;
    for (const row of [...this.#rows.values()]) {
      if (row.over) {
        if (now - row.over > SHOWN && !row.faded) {
          row.faded = true;
          this.#node.feed('hive').append({ post: { id: row.id, gone: true } }, { k: `p/${row.id}`, x: `p/${row.id}` });
        }
        if (now - row.over > REMEMBERED) { this.#rows.delete(row.id); this.#file.set(`m/${row.id}`, undefined); }
        continue;
      }
      const age = now - (row.at.stored ?? row.at.arrived);
      if (row.reply) { if (now - Math.max(row.at[row.state], this.#since) > WAITS) this.#unheard(row, `its conversation could not be opened for ${days(WAITS)}`); continue; }
      if (row.host) {
        if (age <= ANSWERS) continue;
        if (row.kind === 'note') { this.#end(row); continue; }
        if (!row.legacy) this.#mail(row.host, `withdraw/${row.id}`, { withdraw: row.id });
        this.#fail(row, 'expired', `no answer came within ${days(ANSWERS)}`);
      } else if (waits(row) && age > WAITS) {
        const why = `nobody took it within ${days(WAITS)}`;
        if (row.in) this.refused(row, 'expired', why);
        else if (row.kind === 'ask') this.#fail(row, 'expired', why);
        else {
          const party = this.#hub.parties.get(row.to);
          if (party) party.inbox = party.inbox.filter(item => item.id !== row.id);
          this.#undone(row, 'expired', why);
        }
      }
    }
  }

  /** The conversation that asked cannot have the answer. */
  #unheard(row, why) {
    const ask = this.#asks.get(row.id), party = this.#hub.parties.get(row.from);
    if (party) party.inbox = party.inbox.filter(item => item.kind !== 'reply' || item.ask !== ask);
    this.#hub.asks.delete(ask.id);
    this.#logger?.warn?.(`post: ${row.from} could not be told how ${row.no} ended (${why})`);
    row.reply = 'failed';
    this.#end(row, 'failed', `it ended as ${row.outcome}, but that could not be brought back: ${why}`);
  }

  // ── after a restart ────────────────────────────────────────────────────────

  async #restore() {
    const rows = [...this.#rows.values()].filter(({ over }) => !over), seen = new Map();
    await Promise.all(rows.map(async row => {
      const key = row.reply ? row.from : row.to;
      if (row.mark && (row.reply ?? row.state) === 'given') seen.set(row, await this.had(key, row.mark));
    }));
    if (this.#disposed) return;
    // The session never had these: they wait as before.
    for (const [row, known] of seen) {
      if (known !== 'no' || (row.host && !row.reply)) continue;
      if (row.reply) row.reply = 'stored'; else row.state = row.origin ? 'arrived' : 'stored';
      this.#save([row]);
    }
    const roots = new Map();
    for (const row of rows) if ((row.kind === 'ask' || (row.wake && !row.host)) && !row.in) this.#revive(row, roots);
    for (const row of this.#rows.values()) if (!row.over || this.#clock.now() - row.over < SHOWN) this.#show(row);
    this.#restored = true;
    for (const [key, party] of this.#hub.parties) {
      const here = new Set(party.inbox.map(({ ask, id }) => ask ?? id));
      party.inbox.push(...this.left(key).filter(({ ask, id }) => !here.has(ask ?? id)));
    }
    // This host may have been off for days: nothing is done that should have been given up.
    this.#expire();
    // What an ask led to comes before the ask: whether that can go on depends on it.
    for (const row of rows.reverse()) if (!row.over && !row.in) this.#resume(row, seen.get(row));
    rows.reverse();
    for (const row of rows) if (row.in && !row.over) this.line.again(row);
    for (const row of this.#rows.values()) {
      if (row.over || row.in) continue;
      if (row.wake && !row.host) this.#bring(row.to);
      if (row.kind !== 'ask') continue;
      const ask = this.#asks.get(row.id);
      if (row.reply && ask.ctx.state !== undefined && !isOpen(ask.ctx)) { this.#hub.asks.delete(ask.id); this.#end(row); }
      else if (row.reply) this.#bring(row.from);
      else if (!row.host) this.#bring(row.to);
    }
    const hosts = new Set([...this.#mailTo(), ...[...this.#rows.values()].map(({ origin }) => origin)].map(each => each?.host));
    for (const host of hosts) if (host && this.#peers.others?.reaches(host)) this.met(host);
  }

  #revive(row, roots) {
    const { root: { id, room, ...kept }, origin } = row, words = this.#words(row.id);
    if (!roots.has(id)) {
      const root = (room && this.#peers.rooms.ctxOf(room)) || { ...kept, lent: 0, ...(room ? { room } : {}) };
      this.#roots.set(root, id);
      roots.set(id, root);
    }
    const root = roots.get(id);
    if (row.on && !roots.has(row.on.id)) {
      const ctx = { root, with: row.on.with };
      this.#roots.set(ctx, row.on.id);
      roots.set(row.on.id, ctx);
    }
    const ctx = row.within ? this.#asks.get(row.within) : row.on ? roots.get(row.on.id) : root;
    if (row.kind === 'note') {
      root.spent = Math.max(root.spent, kept.spent);
      return void this.#ctxs.set(row.id, ctx);
    }
    // later.js tells of its own; and what was asked for something that is gone is not needed.
    if (row.settled || !ctx) {
      if (row.host && !row.legacy && !row.reply) this.#mail(row.host, `withdraw/${row.id}`, { withdraw: row.id });
      return this.#end(row, 'interrupted');
    }
    root.spent = Math.max(root.spent, kept.spent);
    if (row.lent) root.lent = (root.lent ?? 0) + row.lent;
    const ask = {
      id: row.no, from: row.from, as: row.as, label: row.label, to: row.to, mode: row.mode, lent: row.lent, ctx, root,
      ...(origin ? { origin: this.line.origin(origin.host, origin.id) } : { wire: row.id }),
      ...(row.reply ? { state: row.outcome, answer: words.text, given: words.given, lost: words.lost, remote: words.remote }
        : { state: 'open', text: words.text, with: words.with, accepted: row.state === 'taken' }),
    };
    this.#asks.set(row.id, ask);
    this.#hub.asks.set(ask.id, ask);
    if (origin) this.#hub.remember(row.from, row.label);
    if (row.toLabel) this.#hub.remember(row.to, row.toLabel);
    if (!origin) this.#hub.party(row.from);
  }

  /** What may have been done is not done again. `known`: whether the session has what was handed to it. */
  #resume(row, known) {
    const ask = this.#asks.get(row.id), handed = (row.reply ?? row.state) === 'given';
    if (row.kind === 'note') {
      if (row.host || !handed) return;
      if (known === 'yes') this.#end(row, 'taken'); else this.#undone(row, 'interrupted', 'the host restarted just as it was handed over');
    } else if (row.reply) {
      if (!handed) return;
      this.#hub.asks.delete(ask.id);
      this.#hub.keepAnswer(ask, ask.remote ?? (ask.answer || ask.state));
      row.reply = known === 'yes' ? 'taken' : 'interrupted';
      const { no, toLabel, to, why } = row, { answer } = ask;
      this.#end(row);
      if (row.reply === 'taken') return;
      this.#notice(row.from, `The host restarted just as you were given the answer to ${no} from ${toLabel ?? to}, so you may have seen it already:\n\n${answer.slice(0, LONG) || why}${answer.length > LONG ? `\n\n… (cut; read(from: "${no}") gives the rest until the host restarts again)` : ''}`);
    } else if (row.host) {
      if (row.legacy) this.#fail(row, 'interrupted', 'this host restarted, and the other one is too old to go on with it after that');
    } else if (handed || (row.state === 'taken' && !(row.aside && this.#leadsOn(row)))) this.#fail(row, 'interrupted', RESTARTED);
  }

  #leadsOn({ id }) {
    return [...this.#rows.values()].some(row => row.within === id && !row.over);
  }

  /** What waits for `key` is in its inbox: hand it over, or open the session for it first. */
  #bring(key) {
    if (this.#disposed) return;
    if (!this.#peers.describe(key)) return this.#rouse(key);
    this.#clock.clear(this.#rousing.get(key)?.timer);
    this.#rousing.delete(key);
    this.#hub.deliver(this.#hub.party(key));
  }

  /** Open `key` again when something it has to see to waits for it. */
  #rouse(key) {
    const party = this.#hub.parties.get(key), known = this.#rousing.get(key);
    if (!this.#restored || this.#disposed || known?.busy || party?.parked || party?.turn || this.#peers.describe(key)) return;
    const ready = this.left(key).find(({ kind, ask, wake }) => kind === 'ask' || wake || (kind === 'reply'
      // Answers to what was asked together come together (peers.js).
      && (ask.state !== 'answered' || ![...this.#hub.asks.values()].some(other => isOpen(other) && other.from === key && other.ctx === ask.ctx))));
    if (!ready) return;
    const state = known ?? { wait: RETRY, tries: 0 }, row = ready.ask ? this.#of(ready.ask) : this.#rows.get(ready.id);
    this.#clock.clear(state.timer);
    state.busy = true;
    this.#rousing.set(key, state);
    this.#hub.reach(key, undefined, ready.kind === 'reply' ? row.fromCwd : row.toCwd).then(() => {
      this.#rousing.delete(key);
      if (!this.#disposed) this.#hub.deliver(this.#hub.party(key));
    }, error => {
      state.busy = false;
      if (this.#disposed) return;
      // Agents may say that a conversation is gone when they only cannot open it just now.
      if (error.passing || error.code || ++state.tries < TRIES) {
        state.timer = this.#clock.set(() => this.#bring(key), state.wait);
        state.timer?.unref?.();
        state.wait = Math.min(RETRY_MOST, state.wait * 2);
        return;
      }
      this.#rousing.delete(key);
      this.#logger?.warn?.(`post: ${key} could not be opened again (${error.message})`);
      for (const { kind, ask, wake, id } of this.left(key)) {
        if (wake) {
          const waiting = this.#hub.parties.get(key);
          if (waiting) waiting.inbox = waiting.inbox.filter(item => item.id !== id);
          this.undelivered({ id }, error.message);
        }
        if (kind === 'ask') this.#fail(this.#of(ask), 'failed', error.message);
        else if (kind === 'reply') this.#unheard(this.#of(ask), error.message);
      }
    });
  }
}
