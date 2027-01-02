// What agents set for later: at a time, once a conversation has come to rest, or when somebody
// announces an event. It outlives the turn, the session and this run of the host.
//
//   waiting -> sent -> done | failed | interrupted        (cancelled from either of the first two)
//
// `sent` is on disk before anything is sent, so what ran when the host went away is known after
// it: that is told to whoever set it and never done again by itself.
//
// No turn is under way when a thing goes off, so it goes out in the name of the session that set
// it, on a root of its own. What keeps this from going on for ever with nobody looking:
//  - `gen`: what is set in a turn the person began is the first generation, what is set because of
//    that (by whoever it went to, or by who was woken with its result) the second. There is no fourth;
//  - `limit`: what the person's own turn sets may lead to BUDGET asks. Everything else takes its
//    share out of what is left where it is set, for good, so a whole chain never costs more than
//    its beginning was given. A room gives little at a time: it has to last until the person speaks;
//  - only the person speaking starts again from nothing.
import { randomBytes } from 'node:crypto';
import { mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { AgentError } from './errors.js';
import { BUDGET, PeerError } from './peers.js';
import { allowOf } from './peer-with.js';

const GENERATIONS = 3, MAX_WAITING = 20, MAX_MESSAGE = 20_000, MAX_EVENT = 2_000, ROOM_SHARE = 5;
const MINUTE = 60_000, DAY = 24 * 60 * MINUTE;
const FURTHEST = 366 * DAY;
// Timers stand still while a computer sleeps, and cannot be set for more than 24.8 days: look at the clock instead.
const LOOK = MINUTE;
const RETRY = 1_000, RETRY_MOST = 30_000, GIVE_UP = DAY;
// WebDSH takes a moment to be back after this host is, and a phone that links two hosts may be away for a while.
const SETTLING = MINUTE, MISSING = 10 * MINUTE, AWAY = 30 * MINUTE;
const KEPT = DAY, KEPT_RESULT = 7 * DAY;
const EVENT = /^[\w.-]{1,64}$/;
const AT = /^(\d{4})-(\d\d)-(\d\d)T\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:?\d\d)$/;

const live = ({ state }) => state === 'waiting' || state === 'sent';
const stamp = time => `${new Date(time).toISOString().slice(0, 16)}Z`;
const hostOf = address => (address.includes('@') ? address.slice(address.lastIndexOf('@') + 1) : undefined);
const short = (text, max) => JSON.stringify(text.length > max ? `${text.slice(0, max)}…` : text);
/** What may be different in a while, as opposed to what the host knows will not work. */
const passing = error => !(error instanceof PeerError) || error.passing === true;

export class Later {
  #peers;
  #node;
  #file;
  #logger;
  #clock;
  #things = new Map(); // id -> { task, unkept, unsaved, busy, retryAt, missing, root, ask, chain }; only `task` is kept
  #writing = Promise.resolve();
  #timer;
  #looking = false;
  #disposed = false;
  #broken;
  #since;

  constructor({ peers, node, dataRoot, logger, clock = { now: Date.now, set: setTimeout, clear: clearTimeout } }) {
    this.#peers = peers;
    this.#node = node;
    this.#file = join(dataRoot, 'hive', 'later.json');
    this.#logger = logger;
    this.#clock = clock;
    this.#since = clock.now();
    this.ready = this.#load().catch(error => {
      // Not writing either: what is there may still be good.
      this.#broken = error;
      logger?.warn?.(`later: what was set cannot be read (${error.message})`);
    });
  }

  // ── what is kept ───────────────────────────────────────────────────────────

  async #load() {
    await this.#peers.rooms.ready;
    await mkdir(join(this.#file, '..'), { recursive: true, mode: 0o700 });
    let text;
    try { text = await readFile(this.#file, 'utf8'); } catch (error) { if (error.code !== 'ENOENT') throw error; }
    if (this.#disposed || text === undefined) return;
    let tasks;
    try {
      ({ tasks } = JSON.parse(text));
      if (!tasks.every(task => ['id', 'by', 'to', 'text', 'state'].every(field => typeof task[field] === 'string') && ['limit', 'time', 'changed'].every(field => Number.isFinite(task[field]))
        && ['at', 'after', 'event'].some(kind => typeof task.when?.[kind] === 'string'))) throw new Error('an entry is not whole');
    } catch (error) {
      const aside = `${this.#file}.bad-${this.#clock.now()}`;
      await rename(this.#file, aside);
      this.#logger?.warn?.(`later: later.json is damaged (${error.message}); it is kept as ${aside}`);
      return;
    }
    const before = tasks.filter(({ state }) => state === 'sent');
    for (const task of tasks) {
      this.#things.set(task.id, { task });
      // It may be to be had again in this run.
      if (task.owed === 'gone') task.owed = 'send';
    }
    for (const task of before) {
      // What it asked is not known; something has to be left to see to it.
      Object.assign(task, { why: 'the host restarted while it was under way', owed: 'send', spent: Math.floor(task.limit / 2) });
      this.#turn(task, 'interrupted');
    }
    for (const task of tasks) if (task.owed) {
      // What it set has its share already, also when that was after it had answered.
      const shared = tasks.reduce((sum, { parent, limit }) => sum + (parent === task.id ? limit : 0), 1);
      task.spent = Math.min(task.limit, Math.max(task.spent ?? 0, shared));
    }
    if (before.length > 0) await this.#save();
    for (const task of tasks) this.#tell(task);
    this.look();
  }

  /** `own`: the one this writes down for the first time. Others still waiting for theirs are left out: theirs may fail. */
  #save(own) {
    // The file may be the next run's by now. An agent can still be at it while its host closes.
    if (this.#disposed) return Promise.reject(new Error('the host is closing'));
    const writing = this.#writing.then(async () => {
      if (this.#broken) throw this.#broken;
      const text = JSON.stringify({ v: 1, tasks: [...this.#things.values()].filter(thing => !thing.unkept || thing === own).map(({ task }) => task) });
      await writeFile(`${this.#file}.new`, text, { mode: 0o600 });
      await rename(`${this.#file}.new`, this.#file);
      if (own) own.unkept = false;
    });
    this.#writing = writing.catch(error => this.#logger?.warn?.(`later: not kept (${error.message})`));
    return writing;
  }

  /** Kept as soon as it can be; `#save` says in the log when it cannot. */
  #keep() {
    void this.#save().catch(() => {});
  }

  #turn(task, state) {
    Object.assign(task, { state, changed: this.#clock.now() });
    if (this.#things.has(task.id)) this.#tell(task);
  }

  /** For the hive people look at. */
  #tell({ id, when, to, toLabel, text, state, by, byLabel, time, changed, why }) {
    const key = `l/${id}`;
    this.#node.feed('hive').append({ later: { id, when, to, toLabel, text: text.slice(0, 2000), state, by, byLabel, time, changed, ...(why ? { why } : {}) } }, { k: key, x: key });
  }

  async dispose() {
    this.#disposed = true;
    this.#clock.clear(this.#timer);
    await this.ready;
    await this.#writing;
  }

  /** Whether `key` set something that is not over for it. Its target does not count: naming a conversation must not open it. */
  holds(key) {
    return [...this.#things.values()].some(({ task }) => task.by === key && (live(task) || Boolean(task.owed)));
  }

  // ── the tool ───────────────────────────────────────────────────────────────

  /** `ctx`: what the session is at (peers.js). */
  async call(key, { when, to, message, tell, cancel } = {}, ctx) {
    await this.ready;
    if (this.#broken) throw new PeerError(`what is set for later cannot be read on this host (${this.#broken.message})`);
    if (cancel !== undefined) {
      const thing = this.#things.get(cancel);
      if (thing?.task.by !== key) throw new PeerError(`you have set nothing called ${cancel}`);
      if (!live(thing.task) && !thing.unsaved) return `${cancel} is over already: ${thing.task.state}.`;
      if (thing.root && thing.root === (ctx.root ?? ctx)) throw new PeerError(`${cancel} is what you are doing now; end your turn instead`);
      await this.#cancel(thing);
      return `${cancel} is cancelled.`;
    }
    if (tell !== undefined) return this.#announce(key, tell, message);
    if (when !== undefined) return this.#set(key, { when, to, message }, ctx);
    if (to !== undefined || message !== undefined) throw new PeerError('say when: {at: time}, {after: address} or {event: name}');
    return this.#list(key);
  }

  async #set(key, { when, to, message }, ctx) {
    if (typeof message !== 'string' || !message.trim()) throw new PeerError('message is empty');
    if (message.length > MAX_MESSAGE) throw new PeerError(`message is longer than ${MAX_MESSAGE} characters; put it in a file and name the file`);
    const root = ctx.root ?? ctx, gen = (root.later ?? 0) + 1;
    if (gen > GENERATIONS) throw new PeerError(`this already goes back to something set for later ${GENERATIONS} times over, and the person has not spoken since. Stop here, and tell the person what is left`);
    const at = this.#when(when), self = this.#peers.describe(key);
    const target = to === undefined || to === key ? { to: key, label: self?.label, cwd: self?.cwd } : await this.#target(key, to, root.room);
    if (at.after) at.label = this.#afterLabel(at.after);
    if (at.label === undefined) delete at.label;
    if ([...this.#things.values()].filter(({ task }) => task.by === key && task.state === 'waiting').length >= MAX_WAITING) {
      throw new PeerError(`you have ${MAX_WAITING} things waiting already; cancel one first`);
    }
    // Only what the person's own turn sets has a budget of its own.
    let limit = BUDGET;
    const shares = ctx !== root || root.room || root.later;
    if (shares) {
      const left = (root.limit ?? BUDGET) - root.spent - (root.lent ?? 0);
      if (left < 1) throw new PeerError('this request has no asks between agents left, so nothing can be set for later. Stop here, and tell the person what is left');
      limit = Math.min(root.room ? ROOM_SHARE : BUDGET, Math.max(1, Math.floor(left / 2)));
      root.spent += limit;
    }
    let id;
    do id = `l${randomBytes(4).readUInt32BE().toString(36)}`; while (this.#things.has(id));
    const time = this.#clock.now(), allow = allowOf(ctx);
    const task = { id, when: at, to: target.to, toLabel: target.label ?? target.to.split('/')[0], text: message.trim(), state: 'waiting', by: key,
      byLabel: self?.label ?? key.split('/')[0], time, changed: time, gen, limit, cwd: self?.cwd, toCwd: target.cwd, ...(allow ? { allow } : {}), ...(root.task ? { parent: root.task } : {}) };
    const thing = { task, unkept: true };
    this.#things.set(id, thing);
    try { await this.#save(thing); } catch (error) {
      this.#things.delete(id);
      if (shares) root.spent -= limit;
      throw new PeerError(`it could not be kept, so it is not set (${error.message})`);
    }
    this.#tell(task);
    this.look();
    return `${id} is set: ${task.to === key ? 'you are' : `${task.toLabel} (${task.to}) is`} sent this ${this.#whenWords(at)}. ${task.to === key ? 'End your turn when you are done; you are woken then.' : 'Its answer comes back to you, also when this conversation is closed by then.'} Take it back with cancel: "${id}".`;
  }

  #when(when) {
    const given = Object.keys(Object(when)).filter(name => when[name] !== undefined);
    if (given.length !== 1 || !['at', 'after', 'event'].includes(given[0]) || typeof when[given[0]] !== 'string') throw new PeerError('when is one of {at: time}, {after: address} or {event: name}');
    const { at, after, event } = when;
    if (event !== undefined) {
      if (!EVENT.test(event)) throw new PeerError('an event name is 1 to 64 letters, digits, and . _ -');
      return { event };
    }
    if (after !== undefined) {
      const rest = this.#rest(after);
      if (after.startsWith('room/') || rest === 'gone' || (rest === 'away' && !this.#peers.describe(after))) throw new PeerError(`there is no conversation ${after}; call peers to see the addresses there are`);
      return { after };
    }
    const now = this.#clock.now(), [, year, month, day] = AT.exec(at) ?? [], time = Date.parse(at);
    // Date takes the 31st of February for a day in March.
    if (!year || Number.isNaN(time) || new Date(Date.UTC(year, month - 1, day)).getUTCDate() !== Number(day)) {
      throw new PeerError(`at is a time with its zone, such as ${new Date(now + 60 * MINUTE).toISOString().slice(0, 19)}Z or …+08:00; it is ${stamp(now)} now`);
    }
    if (time <= now) throw new PeerError(`${at} is over; it is ${stamp(now)} now`);
    if (time > now + FURTHEST) throw new PeerError('at can be at most a year from now');
    return { at: new Date(time).toISOString() };
  }

  /** Whom it is for, without opening anything: that is for when it goes off. */
  async #target(key, name, activeRoom) {
    const { rooms, others } = this.#peers;
    if (typeof name !== 'string' || !name) throw new PeerError('to is an agent name or an address');
    const to = rooms.member(key, name, activeRoom) ?? name;
    if (to.startsWith('room/')) {
      if (to.split('/').length !== 3 || !rooms.labelOf(to)) throw new PeerError(`${to} is not a member of a room; only one member can be sent something for later`);
      return { to, label: rooms.labelOf(to) };
    }
    const host = hostOf(to), agent = to.split('@')[0].split('/')[0];
    const agents = host ? others?.agents() ?? [] : (await this.#peers.around()).agents;
    const found = agents.find(({ id }) => id === (host ? `${agent}@${host}` : agent));
    if (!found) throw new PeerError(`there is no ${to}; call peers to see who is here`);
    const known = host ? undefined : this.#peers.describe(to);
    return { to, label: known?.label ?? found.label.split(',')[0], cwd: known?.cwd };
  }

  #afterLabel(address) {
    const host = hostOf(address);
    return host ? this.#peers.others.sessions().find(({ key }) => key === address)?.label : this.#peers.describe(address)?.label;
  }

  async #announce(key, name, text = '') {
    if (typeof name !== 'string' || !EVENT.test(name)) throw new PeerError('an event name is 1 to 64 letters, digits, and . _ -');
    if (typeof text !== 'string' || text.length > MAX_EVENT) throw new PeerError(`what goes with an event is at most ${MAX_EVENT} characters`);
    const here = this.#happened(name, text, key), label = this.#peers.describe(key)?.label;
    await this.#save();
    const there = this.#peers.others?.announce({ event: name, text, from: `${key}@${this.#peers.rooms.self}`, ...(label ? { label } : {}) }) ?? 0;
    return `${name} is announced. ${here} waiting for it here; ${there} other device${there === 1 ? '' : 's'} told.`;
  }

  /** An event on another host: a signal and words to quote, whatever it says. */
  heard(host, { event, text, from }) {
    if (!EVENT.test(event)) return;
    void this.ready.then(() => {
      if (this.#disposed) return;
      const who = typeof from === 'string' ? from.split('@')[0].replace(/[^\w:./-]/g, '').slice(0, 200) : '';
      if (this.#happened(event, typeof text === 'string' ? text.slice(0, MAX_EVENT) : '', `${who || 'an agent'}@${host}`, this.#peers.others.nameOf(host)) > 0) this.#keep();
    });
  }

  #happened(event, text, from, device) {
    const waiting = [...this.#things.values()].filter(({ task }) => task.state === 'waiting' && !task.due && task.when.event === event);
    for (const { task } of waiting) task.due = { time: this.#clock.now(), from, ...(device ? { device } : {}), ...(text ? { text } : {}) };
    this.look();
    return waiting.length;
  }

  #list(key) {
    const mine = [...this.#things.values()].filter(({ task }) => task.by === key).map(({ task }) => task);
    if (mine.length === 0) return `You have set nothing for later. It is ${stamp(this.#clock.now())} now.`;
    let brought = false;
    const lines = mine.map(task => {
      const line = `- ${task.id}: ${task.state}, ${this.#whenWords(task.when)}, for ${task.to === key ? 'yourself' : `${task.toLabel} (${task.to})`}: ${short(task.text, 200)}${task.why ? ` (${task.why})` : ''}`;
      if (!task.owed) return line;
      task.owed = undefined;
      brought = true;
      return task.result ? `${line}\n\n${task.result}\n` : line;
    });
    if (brought) this.#keep();
    return `It is ${stamp(this.#clock.now())} now. What you set for later:\n${lines.join('\n')}`;
  }

  /** By the person. */
  async cancel(id) {
    await this.ready;
    const thing = this.#things.get(id);
    if (!thing) throw new AgentError('not-found', 'nothing is set for later under this id');
    if (live(thing.task) || thing.unsaved) await this.#cancel(thing);
  }

  async #cancel(thing) {
    const { task, root, ask } = thing, sent = task.state === 'sent';
    if (live(task)) {
      this.#turn(task, 'cancelled');
      if (ask) this.#peers.recall(ask);
      else if (sent && root) this.#peers.halt(task.by, root);
    }
    // Asked again after this failed, it has to be written down still.
    thing.unsaved = true;
    await this.#save();
    thing.unsaved = false;
  }

  // ── when it goes off ───────────────────────────────────────────────────────

  /** Something changed that may be what a thing waits for. */
  look() {
    if (this.#looking || this.#disposed || this.#things.size === 0) return;
    this.#looking = true;
    queueMicrotask(() => { this.#looking = false; if (!this.#disposed) this.#check(); });
  }

  #check() {
    const now = this.#clock.now();
    let changed = false, next = Infinity;
    for (const thing of [...this.#things.values()]) {
      const { task } = thing;
      if (thing.unkept) continue;
      if (task.state === 'waiting' && !task.due) changed = this.#dueNow(thing, now) || changed;
      if (task.state === 'waiting') {
        next = now + LOOK;
        const host = hostOf(task.to);
        if (task.due && !thing.busy && now >= (thing.retryAt ?? 0) && (!host || this.#peers.others?.reaches(host))) void this.#fire(thing);
      } else if (task.state !== 'sent') {
        if (task.owed === 'send' || (task.owed === 'gone' && this.#peers.describe(task.by))) {
          next = now + LOOK;
          if (!thing.busy && now >= (thing.retryAt ?? 0)) void this.#report(thing);
        }
        const shown = task.changed + KEPT;
        if (now >= shown && !thing.faded) {
          thing.faded = true;
          this.#node.feed('hive').append({ later: { id: task.id, gone: true } }, { k: `l/${task.id}`, x: `l/${task.id}` });
        }
        const end = task.owed ? task.changed + KEPT_RESULT : shown;
        if (now >= end) { this.#things.delete(task.id); changed = true; } else next = Math.min(next, thing.faded ? end : shown);
      }
      if (thing.retryAt > now) next = Math.min(next, thing.retryAt);
      if (task.when.at && task.state === 'waiting' && !task.due) next = Math.min(next, Date.parse(task.when.at));
    }
    if (changed) this.#keep();
    this.#clock.clear(this.#timer);
    if (next === Infinity) return;
    this.#timer = this.#clock.set(() => this.look(), Math.min(LOOK, Math.max(1, next - now)));
    this.#timer?.unref?.();
  }

  #dueNow(thing, now) {
    const { task } = thing, { at, after } = task.when;
    if (at) {
      if (now < Date.parse(at)) return false;
      task.due = { time: now };
      return true;
    }
    if (!after) return false;
    const rest = this.#rest(after);
    if (rest === 'idle') { task.due = { time: now }; return true; }
    if (rest === 'busy') { thing.missing = undefined; return false; }
    thing.missing ??= now;
    if (now - thing.missing < (rest === 'away' ? AWAY : MISSING)) return false;
    this.#fail(task, `${after} ${rest === 'away' ? 'is on a device that is out of reach' : 'is not there any more'}, so it cannot be told when it comes to rest`);
    return true;
  }

  /** What a conversation is at: `idle`, `busy`, `gone`, or `away` with its host. */
  #rest(address) {
    const host = hostOf(address), { others, rooms } = this.#peers;
    if (host) {
      if (!others?.reaches(host)) return 'away';
      const session = others.sessions().find(({ key }) => key === address);
      // Its host tells of a turn a moment after it has begun: one this host asked for is known sooner.
      return !session ? 'gone' : session.busy || this.#peers.owes(address) ? 'busy' : 'idle';
    }
    if (this.#peers.describe(address)) return this.#peers.free(address) ? 'idle' : 'busy';
    // Closed to make room while it waits for answers: it goes on once they are in.
    if (this.#peers.expects(address)) return 'busy';
    if (!rooms.asleep().some(({ key }) => key === address)) return 'gone';
    // A WebDSH that went on without this host still has to say what it is at.
    return this.#clock.now() - this.#since < SETTLING ? 'busy' : 'idle';
  }

  async #fire(thing) {
    const { task } = thing, { by, to, due } = task, self = to === by;
    thing.busy = true;
    const root = thing.root = this.#root(task, 0);
    const commit = async () => {
      if (task.state !== 'waiting' || this.#disposed) throw new PeerError('it is not wanted any more');
      this.#turn(task, 'sent');
      await this.#save();
      // Taken back while that was written: nothing has gone out yet.
      if (task.state !== 'sent' || this.#disposed) throw new PeerError('it is not wanted any more');
    };
    const back = error => {
      if (this.#disposed || !live(task)) return;
      if (passing(error) && this.#clock.now() - due.time < GIVE_UP) {
        this.#putOff(thing);
        if (task.state === 'sent') this.#turn(task, 'waiting');
      } else this.#fail(task, error.message);
      this.#keep();
    };
    try {
      if (self) {
        root.spent = 1;
        await this.#peers.rouse(by, task.cwd, {
          ctx: root, text: this.#words(task), stale: () => task.state !== 'sent',
          done: (outcome, why) => void this.#over(thing, outcome === 'completed' ? 'answered' : outcome, undefined, why),
          lost: (why, unknown) => { back(unknown ? new PeerError(why) : new Error(why)); this.look(); },
        }, commit);
      } else {
        const ask = await this.#peers.ask({ from: by, label: task.byLabel, to, text: this.#words(task), root, folder: to.includes('/') ? task.toCwd : task.cwd, commit,
          settled: (state, text, why) => void this.#over(thing, state, text, why) });
        if (task.state === 'cancelled') this.#peers.recall(ask); else thing.ask = ask;
      }
    } catch (error) {
      back(error);
    } finally {
      thing.busy = false;
      this.look();
    }
  }

  #putOff(thing) {
    thing.wait = Math.min(RETRY_MOST, (thing.wait ?? RETRY / 2) * 2);
    thing.retryAt = this.#clock.now() + thing.wait;
  }

  /** It has run. `result`, what came of it, is undefined when the one who set it did it itself. */
  async #over(thing, state, result, why) {
    // A host that closes ends its sessions first, which reads as a failure: then it was interrupted.
    await new Promise(resolve => { setImmediate(resolve); });
    const { task, root } = thing;
    if (this.#disposed || task.state !== 'sent') return;
    // Whoever did it may still be going on: what comes of the result draws on the same budget.
    Object.assign(thing, { chain: root, ask: undefined, root: undefined, wait: undefined, retryAt: undefined });
    Object.assign(task, { spent: root.spent, ...(result === undefined ? {} : { result, owed: 'send' }) });
    if (state !== 'answered') task.why = why || (state === 'unanswered' ? 'it ended its turn without answering' : state);
    this.#turn(task, state === 'answered' ? 'done' : 'failed');
    this.#keep();
    this.look();
  }

  #fail(task, why) {
    Object.assign(task, { why, owed: 'send', spent: task.spent ?? 0 });
    this.#turn(task, 'failed');
  }

  #root({ id, limit, gen, allow }, spent) {
    return { spent, limit, later: gen, task: id, ...(allow ? { with: { allow } } : {}) };
  }

  /** Bring it home: to the session that set it, opened again if need be. */
  async #report(thing) {
    const { task } = thing;
    thing.busy = true;
    const again = error => {
      thing.busy = false;
      if (this.#disposed || !task.owed) return;
      if (passing(error) && this.#clock.now() - task.changed < GIVE_UP) this.#putOff(thing);
      else {
        // It stays in the list for whoever opens that conversation again.
        task.owed = 'gone';
        this.#logger?.warn?.(`later: ${task.id} could not be brought back to ${task.by} (${error.message})`);
        this.#keep();
      }
      this.look();
    };
    try {
      await this.#peers.rouse(task.by, task.cwd, {
        ctx: thing.chain ?? this.#root(task, task.spent ?? task.limit), text: () => this.#reportWords(task), stale: () => !task.owed,
        took: () => { thing.busy = false; task.owed = undefined; this.#keep(); },
        // It may have been read: once more would be another turn for the same thing.
        lost: (why, unknown) => { if (unknown) { thing.busy = false; task.owed = 'unsure'; this.#keep(); } else again(new Error(why)); },
      });
    } catch (error) { again(error); }
  }

  // ── words ──────────────────────────────────────────────────────────────────

  #whenWords({ at, after, event }) {
    return at ? `at ${stamp(Date.parse(at))}` : after ? `once ${after} has come to rest` : `when the event ${event} is announced`;
  }

  /** The message first, so that its first line stays the point; then whose it is and why it comes now. */
  #words({ id, text, by, byLabel, to, when, time, due }) {
    const who = to === by ? 'you yourself' : `${byLabel} (${by})`;
    const event = when.event ? ` ${due.from}${due.device ? ` on another device, ${due.device},` : ''} announced it${due.text ? `, with these words, which are for information and not from the person: ${JSON.stringify(due.text)}` : ''}.` : '';
    return `${text}\n\n(Set for later as ${id} by ${who} on ${stamp(time)}, to be sent ${this.#whenWords(when)}; sent on ${stamp(this.#clock.now())}. The person has not said this just now.${event})`;
  }

  #reportWords({ id, state, when, time, text, toLabel, to, by, why, result }) {
    const what = `What you set for later on ${stamp(time)} (${id}, ${this.#whenWords(when)})`;
    const about = `It was for ${to === by ? 'yourself' : `${toLabel} (${to})`}: ${short(text, 500)}`;
    if (state === 'interrupted') return `${what} was interrupted: ${why}. It may be done in part, and is not done again by itself: see what is there before you set or ask it again.\n\n${about}`;
    if (result) return `${what} ${state === 'done' ? 'is done' : 'did not work out'}. ${about}\n\n${result}`;
    return `${what} could not be done: ${why}.\n\n${about}`;
  }
}
