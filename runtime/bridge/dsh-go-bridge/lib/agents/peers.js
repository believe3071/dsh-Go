// How the agents on this host talk to each other. Nobody is in charge: every session
// has an address and the same tools (peer-tools.js), and anyone may tell, ask or
// answer anyone. An ask wants an answer and wakes whom it is for; a note wants none, and wakes
// only when its sender says so (`wake`).
//
// What keeps a conversation between equals from standing still:
//  - an ask belongs to what its author was doing when it asked, so asks form a tree;
//  - waiting brings whatever an agent could get on with: what it waits for, other agents'
//    asks, and an ask it had put aside once everything for that is in. What was handed over
//    is handed over again until it is answered. So of all open asks, one that waits for no
//    other is always in somebody's hands, and nothing stands still;
//  - an agent that does not wait is woken, later, with the answers to what it put aside;
//  - what an agent says last answers the ask its turn is about, once nothing it asked
//    for that is still open; an ask left unanswered says so. Every ask comes to an end.
// And from running away: each ask, and each note that wakes, is charged to the person's request it goes back to.
//
// A session is driven through a driver, so a DSH session is a peer like any other. Agents on
// other hosts are reached through `others` (neighbours.js); an ask that came from there is an
// ask like any other with an `origin`, and takes part of the asker's budget with it.
import { cardLine } from './device-card.js';
import { arrivedMode, fits, hold, MidTurn, MODES, possible } from './mid-turn.js';
import { shareError } from './peer-shares.js';
import { allowOf, checkedQuote, extraOf, narrowed, plain, shareOf, wholeQuote, withBlock } from './peer-with.js';

export const BUDGET = 20;
const WAIT_MS = 150_000;
const MAX_TEXT = 100_000;
const SHOWN = 2_000;
// An answer longer than this comes cut: whoever asked carries it in its context from then on,
// and can read the rest if the beginning does not do.
const LONG = 4_000, LONG_KEPT = 32;
const SETTLED_KEPT = 200;
/** A turn nothing was heard of for this long may have got stuck: people are told since when. */
export const STILL = 90_000;
/** What a wake says: worked out when it is read, where what it shows may have moved on since it was sent. */
const words = (wake, last, undo) => plain(typeof wake.text === 'function' ? wake.text(undo, wake === last) : wake.text);
const lastWake = (inbox, ctx) => inbox.findLast(item => item.kind === 'wake' && item.ctx === ctx);
// What says which file or command a call is about; the rest may be whole files.
const ABOUT = ['file_path', 'path', 'notebook_path', 'command', 'cmd', 'pattern', 'query', 'url', 'description'];

export class PeerError extends Error {}

const sessionIdOf = key => key.slice(key.indexOf('/') + 1);
const hostOf = address => address.slice(address.lastIndexOf('@') + 1);

/** What a turn is about that a note started: the request it goes back to, and how far it may go. */
const wokenBy = (root, { quote, allow } = {}) => ({ root, ...(quote || allow ? { with: { quote, allow } } : {}) });

/** How far an agent was told to go, when that is short of everything: a room has no way to pass it on. */
const boundOf = ctx => { const allow = allowOf(ctx); return allow === 'publish' ? undefined : allow; };
export const unbounded = bound => new PeerError(`you were asked to go as far as "${bound}", and a room does not keep to that. Send to one member (room/…/<seat>) instead of giving out or taking work there`);

// Authentication and transport failures leave the saved conversation intact.
export function missingPeerSession(key, error) {
  if (error?.code) return ['not-found', 'session/not-found', 'NOT_RESUMABLE'].includes(error.code);
  const why = error?.message ?? error;
  return why === 'no such session' || why === 'session not found' || why === `session "${sessionIdOf(key)}" not found`;
}

/** DSH over ACP names a model by a JSON pair of provider and id. */
const modelName = id => {
  if (!id.startsWith('[')) return id;
  try { return JSON.parse(id).join('/'); } catch { return id; }
};

const isAsk = ctx => ctx?.state !== undefined;
const open = ask => ask.state === 'open';
/** Whether it is a reason to start a turn. */
const rouses = ({ kind, wake }) => kind !== 'note' || Boolean(wake);
const isOver = ({ kind, ask }) => kind === 'ask' && !open(ask);
const AGAIN = 'This came while you worked, and your turn ended without an answer to it.\n\n';
const HALTED = 'what it belongs to was stopped';
const PEER_TOOL = /^(mcp__peers__|peers)/;
const minutes = since => Math.round((Date.now() - since) / 60_000);
const roomOf = ctx => ctx?.room ?? ctx?.root?.room;

export class Peers {
  #drivers;
  #parties = new Map(); // session key -> party
  #asks = new Map(); // id -> ask, until its author has the answer
  #long = new Map(); // id -> the whole of an answer that was cut
  #settled = new Map(); // id -> who asked, for an ask that had its answer
  #labels = new Map(); // address on another host -> what its agent is called
  #numbered = 0;
  /** A folder of this host for one another host names; undefined for the usual one. */
  folder;
  /** Where agents work at one thing together (rooms.js), when the host keeps rooms. */
  rooms;
  /** The other hosts (neighbours.js), when this one can have any. */
  others;
  /** What can go along with a message: files (peer-files.js), and this conversation to read back (peer-shares.js). */
  files;
  shares;
  /** What agents set for later (later.js), when the host keeps it. */
  later;
  /** What is said is kept on disk (post.js), when the host keeps it. */
  post;
  #delivered = 0;
  #order = 0;
  #logger;
  #mid = new MidTurn({
    driver: key => this.#driver(key), post: () => this.post, rooms: () => this.rooms, textOf: (...args) => this.#midText(...args),
    nextId: () => this.#nextId(), settle: (...args) => this.#settle(...args), deliver: party => this.#deliver(party),
    release: (...args) => this.#release(...args), stop: party => this.#stopHalted(party), warn: text => this.#logger?.warn?.(text),
    cutShort: party => this.#cutShort(party),
  });

  /**
   * A driver runs the sessions it `owns`, whose keys are `<agent>/<session>`: `open(agent, cwd,
   * session)` opens one, or that one again, and gives its key. `deliver(key, id, text, images, canSubmit, mode)`
   * starts a turn with an input and pictures {name, mediaType, bytes}. After any async preparation,
   * check `canSubmit()` before submitting the input. `stop(key)` ends the
   * running one, `idle(key)`, `describe(key)` and `read(key)` tell about it, and `agents()`
   * lists who can be opened. It reports back through started/took/said/ended/gone.
   * While a session works, `describe(key).modes` says how it can be reached: `deliver` with
   * mode 'steer' puts the input into the running turn, 'interrupt' breaks off what it does for it.
   * Each of these ends in took, or in dropped when it was not read.
   */
  constructor(drivers, { logger } = {}) {
    this.#drivers = drivers;
    this.#logger = logger;
  }

  keep(post) {
    this.post = post;
    post.attach({
      asks: this.#asks, parties: this.#parties, party: key => this.#party(key), deliver: party => this.#deliver(party),
      settle: (...args) => this.#settle(...args), withdraw: ask => this.#withdraw(ask), reach: (...args) => this.#reach(...args),
      remember: (address, label) => this.#remember(address, label), keepAnswer: (ask, value) => this.#keepAnswer(ask, value),
      number: n => { this.#numbered = Math.max(this.#numbered, n); }, read: key => this.#driver(key)?.read(key),
    });
  }

  #driver(key) {
    return this.#drivers.find(driver => driver.owns(key));
  }

  #party(key) {
    if (!this.#parties.has(key)) this.#parties.set(key, { key, inbox: this.post?.left(key) ?? [], turn: undefined, next: undefined, delivery: undefined, mid: new Map(), waiter: undefined });
    return this.#parties.get(key);
  }

  knows(key) {
    return this.#parties.has(key);
  }

  /** Whether this session has something coming or owed, so it must not be put away. */
  expects(key) {
    const party = this.#parties.get(key);
    return (party !== undefined && (party.inbox.some(rouses) || party.delivery !== undefined || party.mid.size > 0 || party.coming > 0
      || [...this.#asks.values()].some(ask => open(ask) && ((ask.from === key && !ask.settled) || ask.to === key))))
      || Boolean(this.rooms?.waking?.(key));
  }

  /** Whether this session has no running turn or pending delivery and can be evicted now and resumed when replies arrive. */
  parkable(key) {
    const party = this.#parties.get(key);
    return party !== undefined && !party.turn && !party.next && !party.delivery && party.mid.size === 0 && !party.waiter && !party.resuming
      && !this.rooms?.waking?.(key)
      && (party.quiet || !party.inbox.some(item => rouses(item) && !item.stale?.() && this.#replyReady(party, item)));
  }

  /** Release a newly opened session's slot claim when no turn delivery will follow. */
  unclaim(key) {
    this.#driver(key)?.unclaim?.(key);
  }

  /** Whether this session is currently blocked inside a `wait` tool call. */
  waiting(key) {
    return this.#parties.get(key)?.waiter !== undefined;
  }

  /** Temporarily closed for slot pressure while preserving pending asks; resumes on demand when work arrives. */
  parked(key) {
    this.rooms?.gone(key);
    const party = this.#parties.get(key);
    if (party) party.parked = true;
  }

  // ── for rooms ──────────────────────────────────────────────────────────────

  /** Drivers publish again when their background probes finish. */
  discover() {
    for (const driver of this.#drivers) driver.discover?.();
  }

  async around({ passive = false } = {}) {
    const agents = (await Promise.all(this.#drivers.map(driver => driver.agents({ passive }).catch(() => [])))).flat();
    const sessions = this.#drivers.flatMap(driver => driver.sessions()).map(session => {
      const { heard } = this.#parties.get(session.key)?.turn ?? {}, doing = this.#doing(session.key), modes = session.modes ?? this.describe(session.key)?.modes, still = session.busy && !session.waiting && Date.now() - heard > STILL;
      return { ...session, ...(doing ? { doing } : {}), ...(modes ? { modes } : {}), ...(still ? { still: heard } : {}) };
    });
    return { agents, sessions };
  }

  activeRoom(key) {
    return roomOf(this.#parties.get(key)?.turn?.ctx);
  }

  describe(key) {
    return this.#away(key) ? this.others.describe(key) : this.#driver(key)?.describe(key);
  }

  /** What a session here is at; `since` only while that call runs. */
  #doing(key) {
    const last = this.#parties.get(key)?.turn?.doing, now = this.#driver(key)?.describe?.(key)?.doing;
    return now && !PEER_TOOL.test(now.name) ? { args: {}, ...(last?.name === now.name ? last : {}), ...now } : last;
  }

  join(key) {
    return this.#driver(key)?.join?.(key);
  }

  /** What `agent` can be set up with, from a driver that knows without opening a session. */
  menu(agent) {
    return this.#driver(agent + '/')?.menu?.(agent);
  }

  /** On another host. */
  #away(key) {
    return this.others?.owns(key) ?? false;
  }

  /** Nothing to do and nothing coming. */
  free(key) {
    return !this.expects(key) && !this.#parties.get(key)?.turn && Boolean(this.#driver(key)?.idle(key));
  }

  /** A session with `agent`: the one `key` names while it can be had, else a new one, of which `afresh` is told. */
  async open(agent, cwd, key, afresh, options) {
    if (key && this.describe(key)) {
      const desc = this.describe(key);
      if (options?.mode) await this.setMode(key, options.mode);
      if (options?.model && desc?.model !== options.model) {
        await Promise.resolve(this.setModel(key, options.model))
          .catch(error => this.#logger?.warn?.(`peers: ${key} did not take model ${options.model} (${error?.message ?? error})`));
      }
      if (options?.effort && desc?.effort !== options.effort) {
        await Promise.resolve(this.setEffort(key, options.effort))
          .catch(error => this.#logger?.warn?.(`peers: ${key} did not take effort ${options.effort} (${error?.message ?? error})`));
      }
      return key;
    }
    for (const driver of this.#drivers) {
      if (!(await driver.agents()).some(({ id }) => id === agent)) continue;
      if (key) {
        try {
          return await driver.open(agent, cwd, sessionIdOf(key), options);
        } catch (error) {
          if (!missingPeerSession(key, error)) throw error;
          afresh?.();
        }
      }
      return options ? driver.open(agent, cwd, undefined, options) : driver.open(agent, cwd);
    }
    throw new PeerError(`there is no ${agent} on this host`);
  }

  /** Whether the agent would not take the model picked for it: its session runs on another one. */
  #refusedModel(key, model) {
    return Boolean(model) && this.#driver(key)?.refusedModel?.(key) === model && this.describe(key)?.model !== model;
  }

  /**
   * Why a member must not go on: it would work on a model nobody picked. DSH can also report a
   * switch and stay on the previous provider; older drivers report only the bare model id or none.
   */
  modelProblem(key, expected) {
    if (!expected) return;
    const actual = this.describe(key)?.model;
    if (actual === expected) return;
    const elsewhere = /^(?:dsh|dsh-desktop|acp:dsh)\//.test(key) && /^\[|\//.test(expected)
      && actual && actual !== expected.slice(expected.indexOf('/') + 1);
    if (!elsewhere && !this.#refusedModel(key, expected)) return;
    const refusedModel = { model: modelName(expected), ...(actual ? { current: modelName(actual) } : {}) };
    return {
      refusedModel,
      text: `The model ${refusedModel.model} was not accepted${actual ? `, this session is on ${refusedModel.current}` : ''}. Pick another model for this member and try again.`,
    };
  }

  /** A refusal may have been a passing failure: asked again before the member is given up once more. */
  async retryModel(key, model) {
    if (this.#refusedModel(key, model)) await Promise.resolve(this.setModel(key, model)).catch(() => {});
  }

  /** Change the permission mode of a live session through its driver. */
  setMode(key, mode) {
    if (this.#away(key)) return undefined;
    return this.#driver(key)?.setMode?.(key, mode);
  }

  /** Change the model of a live session through its driver. */
  setModel(key, model) {
    if (this.#away(key)) return undefined;
    return this.#driver(key)?.setModel?.(key, model);
  }

  /** Change the reasoning effort of a live session through its driver. */
  setEffort(key, effort) {
    if (this.#away(key)) return undefined;
    return this.#driver(key)?.setEffort?.(key, effort);
  }

  /** Start a turn, or the next one, with words that are no other agent's. `ctx` carries the budget. */
  wake(key, wake) {
    this.#arrive(key, { kind: 'wake', ...wake });
  }

  /** Stop what this session does on `ctx`, and what is coming for it. */
  halt(key, ctx) {
    const party = this.#parties.get(key);
    if (!party) return;
    const inbox = party.inbox;
    party.inbox = inbox.filter(item => item.ctx !== ctx && (!item.ctx || item.ctx.root !== ctx));
    for (const item of inbox) if (item.kind === 'note' && !party.inbox.includes(item)) this.post?.undelivered(item, HALTED);
    // A driver may still be loading tools, with no running turn for stop() to cancel yet.
    const within = about => about !== undefined && (about === ctx || about.root === ctx);
    if (within(party.delivery?.ctx)) party.delivery.halted = true;
    this.#mid.halt(party, within);
    if (within((party.turn ?? party.next ?? party.delivery)?.ctx)) this.#stop(party);
  }

  /** Stopped by the host for what it was at, not by the person: what else came for it goes on. */
  #stop(party) {
    (party.turn ?? party.next ?? party.delivery ?? {}).halted = true;
    void Promise.resolve(this.#driver(party.key).stop(party.key)).catch(error => this.#logger?.warn?.(error.message));
  }

  // ── what the drivers report ────────────────────────────────────────────────

  started(key) {
    const party = this.#party(key), { next } = party;
    party.quiet = false;
    for (const item of party.inbox) item.waits = false;
    // What was broken off goes on: its asks and tasks are still those of this turn.
    if (party.turn?.cut) Object.assign(party.turn, { cut: false, heard: Date.now() });
    else party.turn = this.#turnOf(next);
    party.next = undefined;
    this.rooms?.look();
    if (party.turn.halted) this.#stopHalted(party);
    else if (next) this.#mid.pump(party);
  }

  /** What was taken back after its input had gone to the agent, and before its turn began, could not be stopped then. */
  #stopHalted(party) {
    const { turn } = party;
    turn.halted = true;
    // Not while the driver is still telling of its start.
    setImmediate(() => { if (party.turn === turn) this.#stop(party); });
  }

  #turnOf(next) {
    const turn = { ctx: next?.ctx, wakes: next?.wakes ?? [], text: '', held: [], came: [], heard: Date.now(), taken: next !== undefined, halted: next?.halted };
    for (const delivery of next?.more ?? []) this.#mid.join(turn, delivery);
    return turn;
  }

  /** Anything at all came from a session. */
  alive(key) {
    const turn = this.#parties.get(key)?.turn;
    if (!turn) return;
    if (Date.now() - turn.heard > STILL) this.rooms?.look();
    turn.heard = Date.now();
  }

  /** What a session waits for the person to decide changed: the hive shows it. */
  asking() {
    this.rooms?.look();
  }

  /** The person's answer to an ask of a session (asks.js), by the driver that owns it. */
  answer(key, ask, answer) {
    return this.#driver(key)?.answer?.(key, ask, answer);
  }

  /** An input is in the running turn, or in the one about to start. */
  took(key, id) {
    const party = this.#parties.get(key);
    // The person spoke: what was set for later, and how far that had come, is behind it.
    if (party && !/^(?:peer-|agent-ask-)/.test(id)) party.chain = party.bound = undefined;
    const delivery = party?.mid.get(id) ?? (party?.delivery?.id === id ? party.delivery : undefined);
    if (!delivery) {
      if (party?.turn) { party.turn.taken = true; this.#mid.pump(party); }
      return;
    }
    const { ctx, replies, wakes } = delivery;
    this.post?.took(key, delivery);
    this.rooms?.delivered?.(key, delivery);
    for (const wake of wakes) wake.took?.();
    for (const item of replies) if (item.kind === 'reply') this.#consume(item.ask);
    if (ctx?.origin && open(ctx)) this.others.accepted(ctx.origin);
    if (delivery !== party.delivery) {
      this.#mid.took(party, delivery);
      return this.#mid.pump(party);
    }
    party.delivery = undefined;
    if (!party.turn) { party.next = delivery; return; }
    Object.assign(party.turn, { ctx, wakes, taken: true });
    // It was taken back after the driver had it, and ran all the same.
    if (delivery.halted) this.#stopHalted(party); else this.#mid.pump(party);
  }

  /** A delivery the session has not read and will not (e.g. ACP queue discarded on interrupt); `unknown`: nobody can tell. */
  dropped(key, id, reason = 'it was discarded', unknown = false) {
    const party = this.#parties.get(key), mid = party?.mid.get(id);
    if (mid) return mid.fail(reason, unknown);
    if (party?.delivery?.id !== id) return;
    // Dropped with a turn that was not its own, as when the person stops that: it waits for the next one.
    party.delivery.fail(reason, unknown, undefined, !unknown && Boolean(party.turn || party.quiet));
  }

  /** The call a session makes right now, for people to follow: its name and what it is about. */
  doing(key, name, argsJson, title) {
    const turn = this.#parties.get(key)?.turn;
    // What it says to others is told as that.
    if (!turn || PEER_TOOL.test(title ?? name) || name.startsWith('mcp__peers__')) return;
    let args; try { args = JSON.parse(argsJson); } catch { /* not whole: the name will do */ }
    const about = Object.fromEntries(ABOUT.filter(part => typeof args?.[part] === 'string' && args[part]).map(part => [part, args[part].slice(0, 200)]));
    turn.doing = { name, args: about, ...(title ? { title: title.slice(0, 200) } : {}) };
    this.rooms?.look();
  }

  /** Its own to-do list, as `[{content, status}]`. */
  planned(key, items) {
    if (this.#parties.has(key)) this.rooms?.planned(key, items, this.activeRoom(key));
  }

  said(key, text) {
    const turn = this.#parties.get(key)?.turn;
    if (turn && text.trim()) turn.text = text;
  }

  /** The turn was broken off for a message that then did not come. */
  #cutShort(party) {
    party.turn.cut = false;
    this.ended(party.key, 'failed', 'it was interrupted');
  }

  /**
   * `outcome`: completed, stopped (somebody ended it), refused (it was not allowed to go on), failed, or
   * interrupted (broken off for a message that goes on with it in the next `started`).
   */
  ended(key, outcome = 'completed', why) {
    const party = this.#parties.get(key);
    if (!party?.turn) return;
    const { turn } = party, root = turn.ctx?.root ?? turn.ctx;
    if (outcome === 'interrupted') {
      Object.assign(turn, { cut: true, doing: undefined });
      return this.#release(party, undefined);
    }
    const taken = outcome === 'stopped' && turn.halted;
    // Who stops an agent wants it to rest: what came for it from others waits.
    if (outcome === 'stopped' && !taken) party.quiet = true;
    // A turn nobody asked for, as after a background command, goes on from the one before it.
    // It may go no further either.
    if (root) Object.assign(party, { chain: root.later ? root : undefined, bound: allowOf(turn.ctx) });
    for (const wake of [...turn.wakes, ...turn.came]) wake.done?.(outcome, why);
    party.turn = undefined;
    this.#release(party, undefined);
    const pendingFor = ctx => ctx !== undefined && (
      [...this.#asks.values()].some(ask => open(ask) && ask.from === key && ask.ctx === ctx)
      || party.inbox.some(({ kind, ask }) => kind === 'reply' && ask.ctx === ctx)
    );
    for (const ask of turn.held) {
      if (!open(ask)) continue;
      ask.within = undefined;
      const goesOn = taken ? (ask.root ?? ask) !== root : outcome === 'completed' && !pendingFor(ask);
      if (ask.midway && !ask.reminded && goesOn) {
        ask.reminded = true;
        party.inbox.push({ kind: 'ask', ask, again: true });
      } else if (outcome === 'stopped') {
        for (const child of [...this.#asks.values()]) if (open(child) && child.from === key && child.ctx === ask) this.#withdraw(child);
        this.#settle(ask, 'stopped', why);
      } else if (outcome !== 'completed') this.#settle(ask, outcome, why);
      // Keep a held ask open when this turn launched sub-asks for it; #aside/#deliver wakes it once answers arrive.
      else if (!pendingFor(ask)) this.#settle(ask, 'unanswered');
    }
    const mine = [...this.#asks.values()].filter(ask => open(ask) && ask.from === key && ask.ctx === turn.ctx && turn.ctx !== undefined);
    // Who stops an agent stops what it set going.
    if (outcome === 'stopped') for (const ask of mine) this.#withdraw(ask);
    if (isAsk(turn.ctx) && open(turn.ctx)) {
      if (outcome !== 'completed') this.#settle(turn.ctx, outcome, why);
      else if (mine.length === 0 && !party.inbox.some(({ kind, ask }) => kind === 'reply' && ask.ctx === turn.ctx)) this.#settle(turn.ctx, 'answered', turn.text);
    }
    this.rooms?.ended(key, { outcome, text: turn.text, wakes: turn.wakes, why, activeRoom: roomOf(turn.ctx) });
    // What the turn ended with was for others: who owes a room an answer is woken for that alone.
    for (const wake of turn.came) {
      if (this.rooms?.overlooked?.(key, wake, outcome === 'stopped' && (!taken || wake.ctx === turn.ctx))) party.inbox.push({ ...wake, mode: 'queue', again: true, n: ++this.#order });
    }
    this.post?.turned(key);
    this.#deliver(party);
    this.later?.look();
  }

  gone(key) {
    this.rooms?.gone(key);
    const party = this.#parties.get(key);
    if (!party) return;
    this.#parties.delete(key);
    this.later?.look();
    for (const wake of [...party.turn?.wakes ?? [], ...party.turn?.came ?? []]) wake.done?.('failed', 'its session ended');
    for (const wake of party.inbox) wake.lost?.('its session ended', false);
    for (const item of party.inbox) if (item.kind === 'note' && item.wake) this.post?.undelivered(item, 'its session ended');
    for (const wake of (party.delivery ?? party.next)?.wakes ?? []) wake.lost?.('its session ended', true);
    if (party.delivery) {
      this.post?.failed(party.delivery, true);
      for (const undo of party.delivery.undo.toReversed()) undo();
    }
    this.#mid.gone(party);
    this.#release(party, undefined);
    for (const ask of this.#asks.values()) {
      if (ask.to === key && open(ask)) this.#settle(ask, 'failed', 'its session ended');
      else if (ask.from === key && !ask.settled) {
        if (open(ask)) this.#withdraw(ask);
        else if (!this.post?.keeps(ask)) this.#asks.delete(ask.id);
      }
    }
  }

  // ── the tools ──────────────────────────────────────────────────────────────

  /** One tool call by the session `key`; the text the agent gets back. */
  async call(key, tool, args = {}, signal) {
    signal?.throwIfAborted();
    const party = this.#party(key);
    // A manually resumed DSH session can load the hub after turn/start.
    // Check once, after the saved seats are available, even for a cold start.
    if (this.rooms && !party.checkedSeats) {
      await this.rooms.ready;
      signal?.throwIfAborted();
      this.rooms.resumed?.(key);
      party.checkedSeats = true;
    }
    party.turn ??= this.#turnOf(party.next);
    // The root is others' too: how far this session may go stays beside it.
    party.turn.ctx ??= party.bound ? { spent: 0, with: { allow: party.bound }, ...(party.chain ? { root: party.chain } : {}) } : party.chain;
    switch (tool) {
      case 'peers': return this.#list(key);
      case 'send': return this.#send(party, args, signal);
      case 'wait': return this.#wait(party, args, signal);
      case 'read': return this.#read(key, args, signal);
      case 'work': {
        if (!this.rooms) break;
        const bound = boundOf(party.turn.held.findLast(open) ?? party.turn.ctx);
        if (bound && ['add', 'invite', 'title', 'take'].some(field => args[field] !== undefined)) throw unbounded(bound);
        return plain(await this.rooms.work(key, args));
      }
      case 'later': if (this.later) return this.later.call(key, args, party.turn.held.findLast(open) ?? (party.turn.ctx ??= { spent: 0 }));
    }
    throw new PeerError(`unknown tool ${tool}`);
  }

  async #list(me) {
    const agents = [...(await Promise.all(this.#drivers.map(driver => driver.agents()))).flat(), ...this.others?.agents() ?? []];
    const sessions = this.#drivers.flatMap(driver => driver.sessions()).filter(({ key }) => key !== me);
    const liveKeys = new Set([me, ...sessions.map(({ key }) => key)]);
    const asleep = (this.rooms?.asleep?.(me) ?? []).filter(({ key }) => !liveKeys.has(key));
    // A seat stays known while the program its agent runs in is closed: nothing can be sent to it then.
    const remoteSessions = (this.others?.sessions?.() ?? []).filter(({ key }) => this.describe(key));
    const rooms = this.rooms?.mine(me) ?? [];
    const lines = [`You are ${me}${this.rooms?.self ? `, on the device ${this.rooms.self}` : ''}.`, ...rooms.length > 0 ? ['', 'Rooms you are in (send to one to tell everybody in it, read it to look back):', ...rooms] : [], '', 'Agents you can start something new with (send to the name):',
      ...agents.map(({ id, label, on }) => `- ${id}: ${label}${on ? `, on ${on}: it has its own files` : ''}`)];
    const own = this.rooms?.card?.value, cards = [...own ? [{ host: this.rooms.self, card: own }] : [], ...this.others?.cards?.() ?? []];
    lines.push(...cards.map(({ host, card }) => cardLine(host, card)).filter(Boolean));
    if (sessions.length > 0 || asleep.length > 0) lines.push('', 'Conversations already open here (send to the address):',
      ...sessions.map(({ key, label, title, cwd, busy }) => `- ${key}: ${label}${title ? `, "${title}"` : ''}, in ${cwd}, ${this.#busyWords(key, busy)}`),
      ...asleep.map(({ key, label, cwd, room, seat }) => `- ${key}: ${label}${cwd ? `, in ${cwd}` : ''}, asleep (room/${room}/${seat})`));
    const lapsed = this.#drivers.flatMap(driver => driver.lapsed?.() ?? []).filter(({ key }) => !liveKeys.has(key));
    if (lapsed.length > 0) lines.push('', 'Conversations that did not come back after a restart (nothing sent to these arrives):',
      ...lapsed.map(({ key, label, why }) => `- ${key}: ${label}, ${plain(why).replace(/\s+/g, ' ').trim()}`));
    if (remoteSessions.length > 0) lines.push('', 'Conversations open on other devices (send to the address):',
      ...remoteSessions.map(({ key, label, title, cwd, busy, on }) => `- ${key}: ${label}, on ${on}${title ? `, "${title}"` : ''}${cwd ? `, in ${cwd}` : ''}, ${this.#busyWords(key, busy)}`));
    return lines.join('\n');
  }

  async #send(party, { to, folder, message, reply_to: replyTo, expect_reply: expectReply = true, cancel, mode, wake = false, ...rest }, signal) {
    if (cancel !== undefined) {
      const ask = this.#asks.get(cancel);
      if (ask?.from !== party.key) throw new PeerError(`you have no ask ${cancel}`);
      if (!open(ask)) return `${cancel} already finished.`;
      const status = await this.#withdraw(ask, true);
      if (status === 'unknown') return `${cancel} is withdrawn here. Remote cancellation is unconfirmed.`;
      if (status === 'delivered') return `${cancel} was taken during another turn. The question is withdrawn but that turn continues.`;
      if (status === 'stopping') return `${cancel} was already running. A stop was requested.`;
      if (status === 'handed') return `${cancel} is withdrawn. It had just been handed over, so it may still be read.`;
      if (status === 'finished') return `${cancel} already finished on the other host.`;
      return `${cancel} is withdrawn.`;
    }
    if (typeof message !== 'string' || !message.trim()) throw new PeerError('message is empty');
    if (message.length > MAX_TEXT) throw new PeerError(`message is longer than ${MAX_TEXT} characters; put it in a file and name the file`);
    const extra = extraOf(rest);
    if (mode !== undefined && !MODES.includes(mode)) throw new PeerError(`mode is one of ${MODES.join(', ')}`);
    if (typeof wake !== 'boolean') throw new PeerError('wake is true or false');
    // An ask wakes in any case.
    const wakes = wake && !expectReply, charged = expectReply || wakes;
    if (replyTo !== undefined) {
      const ask = this.#asks.get(replyTo);
      const from = ask && !open(ask) ? ask.from : this.#settled.get(replyTo);
      if (from) throw new PeerError(`${replyTo} has had its answer. To add something, send to "${from}" with expect_reply: false`);
      if (ask?.to !== party.key) throw new PeerError(`nobody asked you ${replyTo}`);
      if (extra.quote ?? extra.allow ?? extra.share) throw new PeerError('only files can go with an answer');
      if (mode === 'interrupt') throw new PeerError('an answer interrupts nobody; leave out mode');
      if (extra.files) return this.#answerWith(party, ask, message, extra.files, signal);
      this.#settle(ask, 'answered', message);
      return `${replyTo} is answered, back to ${this.#name(ask.from)}.`;
    }
    if (typeof to !== 'string' || !to) throw new PeerError('say whom it is for (`to`), or which ask it answers (`reply_to`)');
    const { turn } = party, activeRoom = roomOf(turn.ctx);
    // Capture the causal stack before opening a room member or resuming a session.
    const ctx = turn.held.findLast(open) ?? (turn.ctx ??= { spent: 0 }), root = ctx.root ?? ctx;
    const checkSender = key => {
      const current = this.#parties.get(party.key) === party && party.turn === turn;
      if (current && !signal?.aborted && ctx.state !== 'withdrawn') return;
      if (key && !this.#away(key)) this.unclaim(key);
      signal?.throwIfAborted();
      throw new PeerError('this turn is over');
    };
    const allow = narrowed(extra.allow, ctx), said = extra.quote || extra.share || mode === 'interrupt' ? await this.#driver(party.key).read(party.key) ?? [] : undefined;
    const quote = mode === 'interrupt' ? wholeQuote(extra.quote, said) : extra.quote && checkedQuote(extra.quote, said, ctx);
    if (said) checkSender();
    // `codex` is the one in the room, not another who knows nothing of it.
    to = this.rooms?.member(party.key, to, activeRoom) ?? to;
    let as, member; // how the room both are in names the sender and recipient
    if (this.rooms && to.startsWith('room/')) {
      member = await this.rooms.reach(to, party.key);
      checkSender(member);
      if (member === undefined) {
        if (Object.keys(extra).length > 0) throw new PeerError('quote, allow, share and files go to one member, not to a whole room; send to room/…/<seat>');
        if (mode !== undefined && mode !== 'steer') throw new PeerError('mode is for one member, not for a whole room; send to room/…/<seat>');
        return this.rooms.post(party.key, to, message, { wake: charged, bound: boundOf(ctx) });
      }
      if (this.#away(member)) as = this.rooms.nameIn(to, party.key);
      to = member;
    }
    if (to === party.key) throw new PeerError('that is you');
    const limit = root.limit ?? BUDGET, away = this.#away(to), host = away ? hostOf(to) : undefined;
    if (away && (quote || allow || extra.share || extra.files)) this.#understands(host);
    if (away && mode === 'interrupt' && !this.others.supports(host, 'modes')) throw new PeerError(`${this.others.nameOf(host)} has to be updated before an agent on it can be interrupted. Without mode it gets this when its turn is over`);
    if (away && wakes && !this.others.supports(host, 'wakes')) {
      throw new PeerError(`${this.others.nameOf(host)} has to be updated before a note can wake an agent on it: ${to} would not be woken, so nothing was sent. Ask it instead (leave out expect_reply), which wakes it; or leave out wake, and it sees this when it next works`);
    }
    if (charged && root.spent + (root.lent ?? 0) >= limit) {
      if (member && !away) this.unclaim(member);
      throw new PeerError(`this request has already led to ${limit} asks and notes that wake between agents. Stop here, and tell the person how far you got and what is left.${wakes ? ' A note without wake can still be left.' : ''}`);
    }
    // Reserve against parallel sends without counting an unfinished open as a room wake.
    const node = host && this.others.nodeOf(host);
    let key, files, share;
    if (charged) root.lent = (root.lent ?? 0) + 1;
    try {
      if (extra.files) files = await this.files.offer(node, extra.files, this.describe(party.key)?.cwd);
      key = await this.#reach(to, party.key, folder);
      checkSender();
      if (files && !away) files = await this.files.take(undefined, files, signal);
      if (extra.share) share = await this.shares.grant(party.key, { ...(away ? { host } : { to: key }), since: said[0]?.id });
      if (files || share) checkSender();
      // Files are offered to that run of the host, and to no other.
      if (files && away && this.others.nodeOf(host) !== node) throw new PeerError(`${this.others.nameOf(host)} has just started again; send it once more`);
    } catch (error) {
      for (const { ref } of files ?? []) this.files.release(ref);
      if (share) this.#unshare(share);
      if ((key ?? member) && !away) this.unclaim(key ?? member);
      throw error;
    } finally {
      if (charged) root.lent -= 1;
    }
    const address = share && `share/${share}${away ? `@${this.rooms.self}` : ''}`, readable = share ? ` It can read this conversation as ${address}.` : '';
    const along = { ...(quote ? { quote } : {}), ...(allow ? { allow } : {}), ...(share ? { share: address } : {}), ...(files ? { files } : {}) };
    const item = { from: party.key, as, text: message, ...(mode ? { mode } : {}), ...(Object.keys(along).length > 0 ? { with: along } : {}) };
    const way = this.#way(key, mode), record = { ...item, mode: undefined, ...(way === 'interrupt' ? { mode: way, quote } : {}), to: key, room: activeRoom };
    const arrival = away && files ? this.others.handed(node, files) : undefined;
    if (!expectReply) {
      this.rooms?.heard({ ...record, kind: 'note' });
      let note, landed = way, held = away && !this.others.reaches(host);
      if (wakes) root.spent += 1;
      if (away) {
        // Nothing comes back from a note, so what its turn may spend there is spent here.
        const lent = wakes ? Math.floor((limit - root.spent - (root.lent ?? 0)) / 4) : undefined;
        if (wakes) root.spent += lent;
        note = { ...item, to: key, ...(wakes ? { wake: true, lent, root } : {}) };
        this.others.note(note, folder);
      } else {
        note = { kind: 'note', ...item, ...(wakes ? { wake: true, ctx: wokenBy(root, along) } : {}) };
        this.#arrive(key, note);
        landed = this.#landed(key, note, way);
        held = this.#parties.get(key).inbox.includes(note);
        if (!wakes) this.#driver(key)?.unclaim?.(key);
      }
      // Given up before they are there: without its files the note is not left either.
      const arrived = arrival && await this.#arrived(arrival, signal).catch(error => {
        this.others.drop(files);
        if (share) this.#unshare(share);
        throw signal?.aborted ? error : new PeerError(`nothing was left for ${this.#name(key)}: ${error.message}`);
      });
      if (arrived === false) return `Left for ${this.#name(key)}; its host has not confirmed the files yet.${readable}`;
      return `Left for ${this.#name(key)}; ${this.#noteWords(landed, wakes, held, away)}.${readable}${this.#keptWords(note)}`;
    }
    root.spent += 1;
    const ask = { id: `a${++this.#numbered}`, ...item, to: key, ctx, root, state: 'open' };
    if (arrival) {
      ask.sending = true;
      // That they did not arrive comes back as the end of the ask.
      arrival.then(() => { ask.sending = false; }, () => {});
    }
    ask.wire = this.others?.requestId(ask.id);
    root.trace ??= ask.wire;
    this.#asks.set(ask.id, ask);
    this.rooms?.heard({ ...record, kind: 'ask', ask: away ? ask.wire : ask.id });
    let landed = way;
    if (away) {
      // Escrow half of remaining budget in `root.lent` (separate from `root.spent`) so in-flight asks never prematurely pause a room.
      ask.lent = Math.floor((limit - (root.spent + (root.lent ?? 0))) / 2);
      root.lent = (root.lent ?? 0) + ask.lent;
      this.#remember(key, this.describe(key).label);
      this.others.ask(ask, folder);
    } else {
      const entry = { kind: 'ask', ask };
      this.#arrive(key, entry);
      landed = this.#landed(key, entry, way);
    }
    return `${ask.id} is with ${this.#name(key)}.${this.#wayWords(key, landed, mode)} Call wait if you need the answer now; otherwise end your turn and you will be woken with it.${arrival ? ' It gets this once all files have arrived there.' : ''}${readable}${this.#keptWords({ ask })}`;
  }

  #keptWords(item) {
    return this.post?.unkept?.(item) ? ' This host could not write it to its disk: if the host restarts before this is over, it is lost.' : '';
  }

  #noteWords(way, wakes, held, away) {
    if (way === 'interrupt') return 'what it runs is broken off for this';
    if (way && way !== 'queue') return 'it sees it at its next step';
    if (!wakes) return 'this does not wake it, it will see it when it next works. If it waits for this, send it with wake: true';
    if (way) return 'it is busy, and when its turn is over it starts one for this';
    if (held) return `it is woken for this once ${away ? 'its device can be reached' : 'it can be'}`;
    return 'it is woken for this now';
  }

  /** How a message gets to `key` right now: undefined for one that is free, 'queue' when it has to wait. */
  #way(key, mode = 'steer') {
    const known = this.describe(key);
    if (!this.#away(key)) {
      const party = this.#parties.get(key);
      if (!party?.turn) return undefined;
      return party.waiter ? 'wait' : possible(mode, known?.modes) ?? 'queue';
    }
    return known?.busy ? (this.others.supports(hostOf(key), 'modes') && possible(mode, known.modes)) || 'queue' : undefined;
  }

  /** The same once it has arrived here: taken by a wait ('wait'), on its way into the turn, or left to wait. */
  #landed(key, item, way) {
    if (way === undefined) return undefined;
    return this.#parties.get(key).inbox.includes(item) ? 'queue' : item.handed ?? 'wait';
  }

  #wayWords(key, way, wanted = 'steer') {
    if (way === undefined || way === 'wait') return '';
    const known = this.describe(key), doing = this.#away(key) ? known?.doing : this.#doing(key), at = doing ? ` It is ${this.#atWords(doing)}.` : '';
    if (way === 'interrupt') return `${at} That is broken off for this.`;
    if (way === 'steer') return `${at} ${wanted === 'interrupt' ? 'It cannot be interrupted, but it' : 'It'} sees this at its next step.`;
    return wanted === 'queue' ? '' : `${at} It is busy and can only be queued for: it gets this when its turn is over.`;
  }

  #atWords({ name, title, since }) {
    return `now at ${title ?? name}${since && minutes(since) > 0 ? ` for ${minutes(since)} min` : ''}`;
  }

  #busyWords(key, busy) {
    if (!busy) return 'idle';
    const known = this.describe(key), doing = this.#away(key) ? known?.doing : this.#doing(key), modes = known?.modes ?? [];
    return ['working', ...doing ? [this.#atWords(doing)] : [], ...modes.includes('steer') ? [`can be reached meanwhile (${modes.join(', ')})`] : []].join(', ');
  }

  #unshare(id) {
    void this.shares.stop(id).catch(error => this.#logger?.warn?.(`peers: ${error.message}`));
  }

  /** An older host would leave out what it does not know, and nobody would notice. */
  #understands(host) {
    if (!this.others.supports(host, 'with')) throw new PeerError(`${this.others.nameOf(host)} has to be updated before quote, allow, share or files can go with a message to it`);
  }

  async #answerWith(party, ask, message, paths, signal) {
    const { origin } = ask, who = this.#name(ask.from);
    if (origin) this.#understands(origin.host);
    let files = await this.files.offer(origin?.node, paths, this.describe(party.key)?.cwd);
    try {
      if (!origin) files = await this.files.take(undefined, files, signal);
      signal?.throwIfAborted();
      if (!open(ask)) throw new PeerError(`${ask.id} needs no answer any more`);
    } catch (error) {
      for (const { ref } of files) this.files.release(ref);
      throw error;
    }
    const arrival = origin && this.others.handed(origin.node, files);
    this.#settle(ask, 'answered', message, files);
    const arrived = arrival && await this.#arrived(arrival, signal).catch(error => {
      throw signal?.aborted ? error : new PeerError(`the answer to ${ask.id} went back to ${who}, but without the files: ${error.message}`);
    });
    if (arrived === false) return `${ask.id} is answered, back to ${who}; its host has not confirmed the files yet.`;
    return `${ask.id} is answered, back to ${who}.`;
  }

  /** True once the other host has checked and kept the files, false when that takes long; throws when they will not arrive. */
  async #arrived(arrival, signal) {
    let timer, abort;
    try {
      return await Promise.race([arrival, new Promise((resolve, reject) => {
        timer = setTimeout(resolve, WAIT_MS, false);
        abort = () => reject(signal.reason);
        signal?.addEventListener('abort', abort, { once: true });
      })]);
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener('abort', abort);
    }
  }

  /** An address as it is, or a new session with an agent: in `folder`, else where its caller works. */
  async #reach(to, from, folder) {
    if (this.describe(to)) return to;
    const fallbackCwd = folder ?? (from && this.describe(from)?.cwd);
    if (!this.#away(to) && to.includes('/')) {
      const resumed = await this.#driver(to)?.resume?.(to, folder, fallbackCwd, from);
      if (resumed) {
        this.rooms?.resumed?.(resumed);
        return resumed;
      }
    }
    const agent = this.#away(to) ? to : to.split('/')[0];
    for (const driver of this.#drivers) {
      if (!(await driver.agents()).some(({ id }) => id === agent)) continue;
      // An agent on another host (no `from`) has to name this one with it.
      if (to !== agent) throw new PeerError(`there is no ${to} any more; to start a new conversation, send to "${agent}${from ? '' : `@${this.rooms?.self}`}"`);
      return driver.open(to, fallbackCwd, undefined, from ? { requesterKey: from } : undefined);
    }
    // WebDSH may only be closed for now.
    throw Object.assign(new PeerError(`there is no ${to}; call peers to see who is here`), { passing: true });
  }

  // ── for later.js: what goes out, and comes home, with no turn under way ──────

  /** An ask in the name of `from`, which may be closed. `commit` comes right before it is sent; its end goes to `settled`. */
  async ask({ from, label, to, text, root, folder, commit, settled }) {
    this.#remember(from, label);
    if (to.startsWith('room/')) to = await this.rooms.reach(to, from);
    const away = this.#away(to), host = away ? hostOf(to) : undefined, along = root.with;
    if (away && !this.others.reaches(host)) throw Object.assign(new PeerError(`${this.others.nameOf(host)} is out of reach`), { passing: true });
    if (away && along) this.#understands(host);
    const key = await this.#reach(to, from, folder);
    await this.#holding(key, commit);
    root.spent += 1;
    const ask = { id: `a${++this.#numbered}`, from, label, text, to: key, ctx: root, root, state: 'open', settled, ...(along ? { with: along } : {}) };
    ask.wire = this.others?.requestId(ask.id);
    root.trace ??= ask.wire;
    this.#asks.set(ask.id, ask);
    this.rooms?.heard({ from, to: key, kind: 'ask', ask: away ? ask.wire : ask.id, text });
    if (away) {
      root.lent = ask.lent = Math.floor((root.limit - root.spent) / 2);
      this.#remember(key, this.describe(key)?.label);
      this.others.ask(ask);
    } else this.#arrive(key, { kind: 'ask', ask });
    return ask;
  }

  /** Whether `key`, on any host, still has an ask from here to answer. */
  owes(key) {
    return [...this.#asks.values()].some(ask => open(ask) && ask.to === key);
  }

  /** Wake a session that may be closed. */
  async rouse(key, cwd, wake, commit) {
    const opened = await this.#reach(key, undefined, cwd);
    if (commit) await this.#holding(opened, commit);
    this.wake(opened, wake);
  }

  recall(ask) {
    this.#withdraw(ask);
  }

  /** A session opened for what is being written down must not be closed for doing nothing. */
  async #holding(key, commit) {
    const party = this.#away(key) ? {} : this.#party(key);
    party.coming = (party.coming ?? 0) + 1;
    try {
      await commit();
      if (!this.describe(key)) throw new Error(`${key} was closed`);
    } catch (error) {
      if (!this.#away(key)) this.unclaim(key);
      throw error;
    } finally { party.coming -= 1; }
  }

  #wait(party, { seconds } = {}, signal) {
    if (party.waiter) throw new PeerError('this session is already waiting');
    const { turn } = party, held = turn.held.findLast(open), active = held ?? turn.ctx;
    if (held) {
      const waitingOnSub = [...this.#asks.values()].some(ask => open(ask) && ask.from === party.key && ask.ctx === held)
        || party.inbox.some(item => item.kind === 'reply' && item.ask.ctx === held);
      if (!waitingOnSub) return this.#asked(held, 'You have not answered this yet:');
    }
    const ready = this.#take(party) ?? this.#mid.follows(party);
    if (ready) return ready;
    const coming = [...this.#asks.values()].filter(ask => open(ask) && ask.from === party.key && (ask.ctx === active || ask.ctx === turn.ctx));
    if (coming.length === 0) return ['Nothing you asked for in this turn is still open.', this.rooms?.waiting(party.key)].filter(Boolean).join(' ');
    const limit = Math.min(WAIT_MS, Math.max(1, Number(seconds) || WAIT_MS / 1000) * 1000);
    return new Promise((resolve, reject) => {
      const abort = () => { this.#release(party, undefined, true); reject(signal.reason); };
      const timer = setTimeout(() => this.#release(party, `Still waiting for ${coming.filter(open).map(ask => `${ask.id} (${this.#name(ask.to)}: ${ask.accepted ? 'accepted, ' : ''}${ask.sending ? 'its files are still on their way' : this.post?.words(ask) ?? this.#stateOf(ask.to)})`).join(', ')}. Call wait again, or end your turn: you will be woken with the answer.`), limit);
      timer.unref?.();
      party.waiter = { resolve, stop: () => { clearTimeout(timer); signal?.removeEventListener('abort', abort); } };
      signal?.addEventListener('abort', abort, { once: true });
      this.#driver(party.key)?.waitingChanged?.();
    });
  }

  /** What the one an ask is with is at, so whoever waits can tell slow from stuck. */
  #stateOf(key) {
    const known = this.describe(key), turn = this.#parties.get(key)?.turn;
    if (!known) return 'gone';
    if (known.out) return 'its device cannot be reached right now';
    if (known.waiting) return 'waits for the person to allow or answer something';
    const still = known.still ?? (known.busy && turn && Date.now() - turn.heard > STILL ? turn.heard : undefined), doing = this.#doing(key) ?? known.doing;
    if (still) return `silent for ${Math.round((Date.now() - still) / 60_000)} min`;
    if (doing) return `working, ${this.#atWords(doing)}`;
    if (this.#parties.get(key)?.quiet) return 'the person stopped it; it gets this when it next works';
    return known.busy || turn ? 'working' : 'has not started on it yet';
  }

  #release(party, text, silent = false) {
    const { waiter } = party;
    if (!waiter) return;
    party.waiter = undefined;
    waiter.stop();
    if (!silent) waiter.resolve(text ?? 'This turn is over.');
  }

  /** What has arrived for the running turn, as text; undefined when nothing has. */
  #take(party) {
    const { turn } = party, active = turn.held.findLast(open) ?? turn.ctx, parts = [], items = [], inbox = party.inbox.filter(item => !item.stale?.() && !isOver(item));
    const ask = inbox.find(item => item.kind === 'ask'), last = lastWake(inbox, turn.ctx);
    party.inbox = inbox.filter(item => {
      if (item.kind === 'note' && (!item.wake || fits(item, turn))) parts.push(this.#noted(item));
      else if (item.kind === 'wake' && item.ctx === turn.ctx) {
        const problem = item.modelProblem?.();
        if (problem) this.rooms?.refused(party.key, item, problem.text, problem.refusedModel);
        else { item.took?.(); turn.wakes.push(item); parts.push(words(item, last)); }
      }
      else if (item.kind === 'reply' && (item.ask.ctx === active || item.ask.ctx === turn.ctx || (item.retry && !isAsk(item.ask.ctx)))) {
        parts.push(this.#answered(item.ask));
      } else if (item === ask) {
        hold(turn, ask.ask);
        if (ask.ask.origin) this.others.accepted(ask.ask.origin);
        parts.push(this.#asked(ask.ask, 'While you wait, you are asked:'));
      } else return true;
      items.push(item);
      return false;
    });
    this.post?.took(party.key, { items });
    if (parts.length === 0) parts.push(...this.#aside(party));
    if (parts.length > 0) parts.push(...[this.rooms?.news(party.key)].filter(Boolean).map(text => plain(text)));
    return parts.length > 0 ? parts.join('\n\n') : undefined;
  }

  /** An ask put aside earlier that now has all its answers: somebody may be waiting for it. */
  #aside(party) {
    const ready = party.inbox.find(({ kind, ask }) => kind === 'reply' && isAsk(ask.ctx) && open(ask.ctx)
      && ![...this.#asks.values()].some(other => open(other) && other.ctx === ask.ctx));
    if (!ready) return [];
    const { ctx } = ready.ask, parts = [], items = [];
    party.inbox = party.inbox.filter(item => {
      if (item.kind !== 'reply' || item.ask.ctx !== ctx) return true;
      parts.push(this.#answered(item.ask));
      items.push(item);
      return false;
    });
    this.post?.took(party.key, { items, ctx });
    hold(party.turn, ctx);
    return [`Meanwhile, for ${ctx.id}, which you had put aside:`, ...parts, this.#asked(ctx, 'You can answer it now:')];
  }

  async #read(key, { from, count = 5, before } = {}, signal) {
    const kept = this.#long.get(from);
    if (kept?.owner === key) {
      if (typeof kept.value !== 'string') {
        kept.value = await this.others.bodies.read(kept.value.node, kept.value.content, signal);
      }
      return plain(kept.value) + withBlock({ files: kept.given });
    }
    if (typeof from === 'string' && /^a\d+$/.test(from)) {
      const ask = this.#asks.get(from);
      if (ask) throw new PeerError(open(ask) ? `${from} has not been answered yet` : `${from} is waiting to be delivered; call wait to receive it`);
      if (this.#settled.has(from)) throw new PeerError(`${from} was not cut (or is no longer kept); read only holds recent answers that came cut`);
      throw new PeerError(`there is no cut answer for ${from}; read only holds recent answers that came cut`);
    }
    if (this.rooms && typeof from === 'string' && from.startsWith('room/')) return plain(await this.rooms.read(key, from, { count, before }));
    const share = shareOf(from);
    if (share) {
      return plain(share.host && share.host !== this.rooms?.self
        ? await this.others.readShared(share, { count, before }, signal)
        : await this.shared(share.id, { to: key }, { count, before }));
    }
    if (typeof from === 'string' && this.#away(from)) throw new PeerError(`${from} is on another device; ask it instead`);
    const read = typeof from === 'string' ? await this.#driver(from)?.read(from) : undefined;
    if (!read) throw new PeerError(`there is no conversation ${from}; call peers to see which there are`);
    return plain(this.#shown(read, from, { count, before }));
  }

  /** A conversation shared as `id` with `who` (peer-shares.js), as its host tells it. */
  async shared(id, who, { count, before }) {
    const { session, since } = await this.shares.find(id, who), driver = this.#driver(session);
    // A DSH conversation that is closed, or joined the hive again, can only be read from where it was shared.
    const attempt = async read => { try { return await read(); } catch { return undefined; } };
    const said = (since !== undefined && driver?.recall && await attempt(() => driver.recall(session, Number(since))))
      || await attempt(() => driver?.read(session));
    if (!said) throw shareError('gone', `share/${id}`);
    const read = said.filter(({ aside }) => !aside);
    if (before !== undefined && !read.some(item => item.id === before)) throw shareError('no-message', `share/${id}`);
    return this.#shown(read, `share/${id}`, { count, before });
  }

  #shown(read, from, { count, before }) {
    const end = before === undefined ? read.length : read.findIndex(item => item.id === before);
    if (end < 0) throw new PeerError(`${from} has no message ${before}`);
    const shown = read.slice(Math.max(0, end - Math.min(50, Math.max(1, Number(count) || 5))), end);
    if (shown.length === 0) return 'Nothing before that.';
    const one = before === undefined && Number(count) === 1;
    return shown.map(({ id, who, text }) => `#${id} ${who}: ${!one && text.length > SHOWN ? `${text.slice(0, SHOWN)}… (${text.length} characters)` : text}`).join('\n\n');
  }

  // ── delivery ───────────────────────────────────────────────────────────────

  #arrive(key, item) {
    const party = this.#party(key);
    if (item.kind !== 'wake') this.post?.put(key, item);
    item.n = ++this.#order;
    if (rouses(item)) party.quiet = false;
    party.inbox.push(item);
    if (party.waiter) {
      const text = this.#take(party);
      if (text) this.#release(party, text); else this.#mid.pump(party);
    } else if (item.kind === 'wake') {
      // Sibling task offers landing together share a single input and board.
      queueMicrotask(() => { if (this.#parties.get(key) === party) this.#deliver(party); });
    } else this.#deliver(party);
  }

  /** Batch sibling replies for the same ctx until all parallel sub-asks settle, unless any failed/stopped/unanswered. */
  #replyReady(party, item) {
    if (item.kind !== 'reply') return true;
    const ctx = item.ask.ctx;
    const sibling = party.inbox.filter(each => each.kind === 'reply' && each.ask.ctx === ctx);
    if (sibling.some(({ ask }) => ask.state !== 'answered')) return true;
    return ![...this.#asks.values()].some(other => open(other) && other.from === party.key && other.ctx === ctx);
  }

  /** Wake an idle agent for one thing: an ask, or the answers to what it had put aside. */
  #deliver(party) {
    const driver = this.#driver(party.key);
    if (!driver) return;
    if (party.turn) return this.#mid.pump(party);
    if (party.next || party.delivery || party.mid.size > 0) return;
    party.inbox = party.inbox.filter(item => {
      if (item.kind === 'reply' && isAsk(item.ask.ctx) && !open(item.ask.ctx)) {
        this.post?.over(item.ask);
        this.#asks.delete(item.ask.id);
        return false;
      }
      return !item.stale?.() && !isOver(item);
    });
    const first = party.inbox.find(item => rouses(item) && this.#replyReady(party, item));
    if (first && party.quiet) return;
    if (party.parked) {
      if (driver.describe(party.key)) { party.parked = false; this.rooms?.resumed?.(party.key); }
      else {
        if (first && !party.resuming && driver.resume) {
          party.resuming = Promise.resolve(driver.resume(party.key)).then(reopened => {
            party.resuming = undefined;
            if (!reopened) return this.gone(party.key);
            party.parked = false;
            this.rooms?.resumed?.(reopened);
            this.#deliver(party);
          }, () => { party.resuming = undefined; this.gone(party.key); });
        }
        return;
      }
    }
    if (first && first.kind !== 'wake' && this.post && !driver.describe(party.key)) return;
    if (!driver.idle(party.key)) return;
    if (!first) { driver.unclaim?.(party.key); if (!this.expects(party.key)) this.rooms?.rested(party.key); return; }
    const ctx = first.kind === 'ask' ? first.ask : first.kind === 'reply' ? first.ask.ctx : first.ctx, parts = [], wakes = [], undo = [], replies = [];
    const last = lastWake(party.inbox, ctx), waiting = party.inbox;
    party.inbox = party.inbox.filter(item => {
      // One that wakes and may go as far comes along; with another limit it has a turn of its own.
      if (item.kind === 'note' && (!item.wake || item === first || item.with?.allow === allowOf(ctx))) parts.push(this.#noted(item));
      else if (item.kind === 'wake' && item.ctx === ctx) { wakes.push(item); parts.push((item.again ? AGAIN : '') + words(item, last, undo)); }
      else if (item.kind === 'reply' && item.ask.ctx === ctx) parts.push(this.#answered(item.ask, false));
      else if (item === first) parts.push((item.again ? AGAIN : '') + this.#asked(first.ask)); else return true;
      if (item.kind === 'note' || item.kind === 'reply') replies.push(item);
      return false;
    });
    if (first.kind === 'note') parts.unshift('You are woken for this. It needs no answer, and what you say last goes back to no agent.');
    const left = [...this.#asks.values()].filter(ask => open(ask) && ask.from === party.key && ask.ctx === ctx);
    if (first.kind === 'reply' && left.length > 0) parts.push(`Still open: ${left.map(ask => `${ask.id} (${this.#name(ask.to)})`).join(', ')}.`);
    // A wake from a room brings the room with it; anything else brings what the rooms said meanwhile.
    if (first.kind !== 'wake') parts.push(...[this.rooms?.news(party.key, undo)].filter(Boolean).map(text => plain(text)));
    const delivery = party.delivery = { id: this.#nextId(), ctx, wakes, replies, items: first.kind === 'ask' ? [...replies, first] : replies, text: parts.join('\n\n'), undo, fail: undefined };
    const fail = (reason, unknown = false, refusedModel, later = false) => {
      if (party.delivery !== delivery) return;
      this.post?.failed(delivery, unknown);
      party.delivery = undefined;
      for (let i = undo.length - 1; i >= 0; i--) undo[i]();
      if (!delivery.halted) this.#logger?.warn?.(`peers: ${party.key} did not take a message (${reason})`);
      // A declined batch stays pending until an idle notification. Never auto-replay an ambiguous submission.
      if (unknown) {
        for (const item of replies) if (item.kind === 'reply') {
          this.#consume(item.ask);
          this.#keepAnswer(item.ask, item.ask.remote ?? (item.ask.answer || item.ask.state));
        }
      } else {
        for (const item of replies) if (item.kind === 'reply') item.retry = true;
        const dropped = delivery.halted ? replies.filter(({ wake }) => wake) : [];
        for (const item of dropped) this.post?.undelivered(item, HALTED);
        party.inbox.unshift(...replies.filter(item => !dropped.includes(item)));
        // What a room sent is unread there again, and the room says so.
        if (later && !delivery.halted && first.kind !== 'wake') {
          if (first.kind === 'ask') party.inbox.unshift(first);
          return this.#deliver(party);
        }
      }
      const answers = !unknown && replies.some(item => item.kind === 'reply'), retry = answers || (!unknown && replies.some(rouses));
      if (isAsk(ctx) && open(ctx) && !answers) this.#settle(ctx, 'failed', reason);
      for (const wake of wakes) { wake.lost?.(reason, unknown); this.rooms?.refused(party.key, wake, reason, refusedModel); }
      if (!retry && this.#parties.get(party.key) === party) this.#deliver(party);
    };
    delivery.fail = fail;
    // A queued wake may outlive the model it was prepared with.
    for (const wake of wakes) {
      const problem = wake.modelProblem?.();
      if (problem) return fail(problem.text, false, problem.refusedModel);
    }
    // Pictures that came with a wake go on as images; a driver whose agent cannot see them leaves them to the paths in the words.
    const canSubmit = () => !delivery.halted && this.#parties.get(party.key)?.delivery === delivery;
    // The disk still says that it waits: it would run once more after a restart.
    if (this.post?.given(party.key, delivery) === false) {
      party.delivery = undefined;
      for (const back of undo.toReversed()) back();
      party.inbox = waiting;
      return this.unclaim(party.key);
    }
    this.rooms?.given?.(party.key, delivery);
    driver.deliver(party.key, delivery.id, delivery.text, wakes.flatMap(wake => wake.images ?? []), canSubmit).then(({ accepted, reason }) => {
      if (!accepted) fail(reason ?? 'it was refused');
    }, error => fail(error.message, true));
  }

  #nextId() {
    return `peer-${++this.#delivered}-${Date.now().toString(36)}`;
  }

  /** Try again for a session that has come to rest on its own. */
  rested(key) {
    const party = this.#parties.get(key);
    if (party?.turn?.cut && party.mid.size === 0 && this.#driver(key)?.idle(key)) this.#cutShort(party);
    else if (party) this.#deliver(party);
    this.later?.look();
  }

  /** `given`: files that go back with the answer. */
  #settle(ask, state, text = '', given) {
    ask.state = state;
    ask.answer = text;
    ask.given = given;
    this.#drop(ask);
    // What is said on another host is told there.
    if (!this.#away(ask.to)) this.rooms?.heard({ from: ask.to, to: ask.from, kind: state === 'answered' ? 'answer' : 'silent', ask: ask.origin ?? ask.id, text, room: ask.root?.room });
    if (ask.origin) { this.#asks.delete(ask.id); this.others.answer(ask); return; }
    if (ask.settled) { this.post?.over(ask); return ask.settled(state, this.#answered(ask), text); }
    if (!this.post && !this.#parties.has(ask.from)) return void this.#asks.delete(ask.id);
    this.#arrive(ask.from, { kind: 'reply', ask });
  }

  /** Files of an ask that is over are not waited for. */
  #drop({ to, with: along }) {
    if (along?.files && this.#away(to)) this.others.drop(along.files);
  }

  #returnLent(ask, used = 0) {
    if (!ask.lent) return;
    ask.root.lent = Math.max(0, (ask.root.lent ?? 0) - ask.lent);
    ask.root.spent += Math.min(ask.lent, Math.max(0, Number(used) || 0));
    ask.lent = 0;
  }

  /** Take an ask back, and what was set going for it. */
  #withdraw(ask, confirm = false) {
    if (!open(ask)) return;
    this.post?.over(ask);
    ask.state = 'withdrawn';
    this.#asks.delete(ask.id);
    this.#drop(ask);
    if (ask.with?.share && !ask.origin) this.#unshare(shareOf(ask.with.share).id);
    this.#returnLent(ask, 0);
    for (const child of [...this.#asks.values()]) if (child.ctx === ask) this.#withdraw(child);
    let status = 'cancelled';
    if (this.#away(ask.to)) status = this.others.withdraw(ask, confirm);
    else {
      const party = this.#parties.get(ask.to);
      if (party) {
        party.inbox = party.inbox.filter(item => item.ask !== ask);
        // A counter-ask taken inside wait shares a turn with unrelated work.
        if (party.turn?.held.includes(ask)) status = 'delivered';
        else if (this.#mid.halt(party, ctx => ctx === ask)) status = 'handed';
        else if (party.turn?.ctx === ask || party.delivery?.ctx === ask || party.next?.ctx === ask) {
          status = 'stopping';
          if (party.delivery?.ctx === ask) party.delivery.halted = true;
          // With nothing of it running yet, somebody else's turn is not stopped for it.
          if (!party.turn || party.turn.ctx === ask) this.#stop(party);
        }
      }
    }
    const asker = this.#parties.get(ask.from);
    if (asker) this.#deliver(asker);
    return status;
  }

  // ── from and to other hosts (neighbours.js) ────────────────────────────────

  /** Somebody there asks; where it went. */
  async asked({ origin, from, label, to, folder, text, limit, root: trace, parent, current, with: along, later, mode }) {
    const key = await this.#received(from, label, to, folder, current), root = { spent: 0, limit, trace: trace ?? origin.id, ...(later > 0 ? { later } : {}) };
    if (!key || (current && !current())) { if (key) this.unclaim(key); return; }
    origin.parent = parent;
    const ask = { id: `a${++this.#numbered}`, from, text, to: key, ctx: root, root, state: 'open', origin, mode: arrivedMode(mode, along), ...(along ? { with: along } : {}) };
    this.#asks.set(ask.id, ask);
    this.#arrive(key, { kind: 'ask', ask });
    return to.startsWith('room/') ? to.split('@')[0] : key;
  }

  async noted({ id, from, label, to, folder, note, current, with: along, mode, wake, limit, root: trace, later }) {
    const key = await this.#received(from, label, to, folder, current);
    if (!key) return;
    if (current && !current()) return this.unclaim(key);
    const root = { spent: 0, limit: limit ?? 0, trace, ...(later > 0 ? { later } : {}) };
    this.#arrive(key, { kind: 'note', id, from, text: note, mode: arrivedMode(mode, along), ...(along ? { with: along } : {}), ...(wake ? { wake: true, ctx: wokenBy(root, along) } : {}) });
  }

  async #received(from, label, to, folder, current) {
    this.#remember(from, label);
    if (to.startsWith('room/')) return this.rooms.reach(to, from);
    const cwd = await this.folder?.(folder);
    if (current && !current()) return;
    return this.#reach(to, undefined, cwd);
  }

  /** What it is called, for when its host is gone. */
  #remember(address, label) {
    this.#labels.set(address, label);
    if (this.#labels.size > SETTLED_KEPT) this.#labels.delete(this.#labels.keys().next().value);
  }

  opened(id, host, to) {
    const ask = this.#asks.get(id);
    if (!ask || !open(ask) || !ask.to.endsWith(`@${host}`)) return;
    this.others.bodies.release(ask.wire);
    if (!to) { ask.accepted = true; return; }
    ask.to = to;
    this.#remember(to, this.describe(to)?.label);
  }

  /** Whether an ask that went there is still open. */
  awaits(id, host) {
    const ask = this.#asks.get(id);
    return Boolean(ask && open(ask) && ask.to.endsWith(`@${host}`));
  }

  /** `files` came with the answer; `lost` says why they did not. */
  answered(id, host, { state, text, spent, content, files, lost }) {
    if (!this.awaits(id, host)) return;
    const ask = this.#asks.get(id);
    ask.lost = lost;
    this.others.bodies.release(ask.wire);
    if (content) ask.remote = { node: this.others.nodeOf(host), content };
    this.#returnLent(ask, spent);
    this.#settle(ask, state, text, files);
  }

  withdrawn(host, id) {
    for (const ask of this.#asks.values()) if (ask.origin?.host === host && ask.origin.id === id) return this.#withdraw(ask);
  }

  /** A host is gone with everything that ran there. */
  lost(host, why) {
    for (const ask of [...this.#asks.values()]) {
      if (!open(ask)) continue;
      if (ask.origin?.host === host) this.#withdraw(ask);
      else if (ask.to.endsWith(`@${host}`)) { this.#returnLent(ask, 0); this.#settle(ask, 'failed', why); }
    }
  }

  // ── words ──────────────────────────────────────────────────────────────────

  #name(key) {
    const label = this.describe(key)?.label ?? this.#labels.get(key);
    return label ? `${plain(label)} (${key})` : key;
  }

  #noted({ from, text, with: along }) {
    return `A note from ${this.#name(from)}:\n${plain(text)}${withBlock(along)}`;
  }

  /** A message as it goes into a running turn. */
  #midText(item, mode, undo) {
    // All of this goes before the message: what follows the words of one is taken for them (peer_message.dart).
    const lead = mode === 'interrupt' ? 'You were interrupted for this, as the person wants it.' : 'This came while you work.';
    const limit = (item.ask ?? item).with?.allow ? ' What it allows is for this alone, and does not widen how far the rest of your work may go.' : '';
    const back = `go on with what you were doing${mode === 'interrupt' ? ', which is still yours to finish' : ''}, unless this changes it.${limit}`;
    if (item.kind === 'ask') return this.#asked(item.ask, `${item.again ? AGAIN.trim() : lead} Answer it with the send below, as what you say last does not reach who asked. Then ${back}`);
    const text = item.kind === 'note' ? this.#noted(item) : words(item, item, undo);
    return `${lead} ${item.kind === 'wake' ? 'If it wants an answer, send that to the room now: what you say last does not go there. Then ' : 'It needs no answer: '}${back}\n\n${text}`;
  }

  #asked(ask, lead) {
    const how = lead
      ? `Answer with send(reply_to: "${ask.id}") before you go on.`
      : `What you say last in this turn goes back as the answer; begin with its point in one line. To answer by tool, call send(reply_to: "${ask.id}"); only call send(to: "${ask.from}") when asking a question back.`;
    return `${lead ? `${lead}\n\n` : ''}${ask.id} from ${this.#name(ask.from)}, another agent working for the same person:\n\n${plain(ask.text)}${withBlock(ask.with)}\n\n${how}`;
  }

  #keepAnswer({ id, from, given }, value) {
    this.#long.set(id, { owner: from, value, given });
    if (this.#long.size > LONG_KEPT) this.#long.delete(this.#long.keys().next().value);
  }

  #cut(ask) {
    const { id, answer, remote } = ask;
    if (remote) {
      this.#keepAnswer(ask, remote);
      return `${answer.trimEnd()}\n\n… (cut; read(from: "${id}") gets all ${remote.content.length} characters from the other host while available)`;
    }
    if (answer.length <= LONG) return answer;
    this.#keepAnswer(ask, answer);
    const line = answer.lastIndexOf('\n', LONG);
    return `${answer.slice(0, line > LONG / 2 ? line : LONG).trimEnd()}\n\n… (cut; read(from: "${id}") gives all ${answer.length} characters)`;
  }

  #consume(ask) {
    this.#asks.delete(ask.id);
    this.#settled.set(ask.id, ask.from);
    if (this.#settled.size > SETTLED_KEPT) this.#settled.delete(this.#settled.keys().next().value);
  }

  #answered(ask, consume = true) {
    if (consume) this.#consume(ask);
    const who = this.#name(ask.to);
    switch (ask.state) {
      case 'answered': return `${who} answered ${ask.id}:\n\n${plain(this.#cut(ask)) || '(it finished without saying anything)'}${ask.lost ? `\n\n(The files that went with it did not arrive: ${plain(ask.lost)})` : ''}${withBlock({ files: ask.given })}`;
      case 'unanswered': return `${who} ended its turn without answering ${ask.id}.`;
      case 'stopped': return `${who} was stopped before it could answer ${ask.id}.`;
      default: return `${who} could not answer ${ask.id}: ${plain(ask.answer || ask.state)}`;
    }
  }
}
