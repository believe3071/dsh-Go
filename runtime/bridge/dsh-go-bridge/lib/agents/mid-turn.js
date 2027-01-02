// What reaches a session while it works. Each message is a delivery of its own in `party.mid`,
// apart from `party.delivery`, which starts a turn: several can be under way at once, and each
// ends by being read (took), given back (failed) or, when nobody can tell, given up.
import { allowOf, within } from './peer-with.js';

export const MODES = ['steer', 'queue', 'interrupt'];

/** How an item wants to arrive. Who asked for an answer gets it from wait, or when its turn is over. */
const modeOf = ({ kind, ask, mode }) => {
  if (kind === 'reply') return 'queue';
  return (kind === 'ask' ? ask.mode : mode) ?? (kind === 'wake' ? 'queue' : 'steer');
};

/** What becomes of `wanted` with a busy session that can do `modes`; undefined: it has to wait. */
export function possible(wanted, modes = []) {
  if (wanted === 'interrupt' && modes.includes('interrupt')) return 'interrupt';
  return wanted !== 'queue' && modes.includes('steer') ? 'steer' : undefined;
}

/** What another host asked for, as far as it holds: nobody interrupts without the person's words. */
export const arrivedMode = (mode, along) => {
  if (!MODES.includes(mode)) return undefined;
  return mode === 'interrupt' && !along?.quote ? 'steer' : mode;
};

// Nothing tells work for a note from the rest of the turn, so one with a tighter limit waits.
export const fits = ({ kind, with: along }, turn) => kind !== 'note' || !along?.allow || within(allowOf(turn.ctx), along.allow);

/** An ask that is seen to within a turn that is about something else. */
export const hold = (turn, ask) => { ask.within = turn; turn.held.push(ask); };

const isOver = ({ kind, ask }) => kind === 'ask' && ask.state !== 'open';

/** `peers` lends what is its own: driver, post, rooms, textOf, nextId, settle, deliver, release, cutShort, warn. */
export class MidTurn {
  #peers;

  constructor(peers) {
    this.#peers = peers;
  }

  /** Hand over what waits and may go into the running turn. */
  pump(party) {
    const { turn } = party;
    if (!turn || turn.cut || party.delivery) return;
    const modes = this.#peers.driver(party.key)?.describe(party.key)?.modes;
    if (!modes) return;
    for (const item of [...party.inbox]) {
      // One that could not be handed over has this run again meanwhile.
      if (!party.inbox.includes(item)) continue;
      const mode = possible(modeOf(item), modes);
      if (!mode || item.waits || item.stale?.() || item.modelProblem?.() || !fits(item, turn)) continue;
      party.inbox.splice(party.inbox.indexOf(item), 1);
      this.#hand(party, item, mode);
    }
  }

  #hand(party, item, mode) {
    const peers = this.#peers, { key, turn } = party, undo = [], wakes = item.kind === 'wake' ? [item] : [];
    const delivery = {
      id: peers.nextId(), ctx: item.ask ?? item.ctx, mode, turn, item, wakes, replies: [], items: wakes.length > 0 ? [] : [item],
      text: peers.textOf(item, mode, undo), undo,
    };
    delivery.fail = (reason, unknown) => this.#fail(party, delivery, reason, unknown);
    item.handed = mode;
    party.mid.set(delivery.id, delivery);
    // Once that turn is over it is for the next one to take, in the words that start a turn.
    const canSubmit = () => !delivery.halted && party.mid.get(delivery.id) === delivery && party.turn === turn;
    if (peers.post()?.given(key, delivery) === false) return delivery.fail('it could not be kept on disk');
    peers.rooms()?.given?.(key, delivery);
    if (party.waiter) this.follows(party, delivery);
    peers.driver(key).deliver(key, delivery.id, delivery.text, item.images ?? [], canSubmit, mode).then(({ accepted, reason }) => {
      if (!accepted) delivery.fail(reason ?? 'it was refused');
    }, error => delivery.fail(error.message, true));
  }

  /** It is read once the tool call under way is over, so a wait must not hold it up. Said once for each. */
  follows(party, delivery = [...party.mid.values()].find(({ told }) => !told)) {
    if (!delivery) return undefined;
    delivery.told = true;
    const text = 'A message for you comes right after this. See to it, then call wait again if you still need to.';
    this.#peers.release(party, text);
    return text;
  }

  /** The session has read it. */
  took(party, delivery) {
    const { turn } = party, { ctx, item, wakes } = delivery;
    party.mid.delete(delivery.id);
    if (!turn) {
      if (party.next) (party.next.more ??= []).push(delivery); else party.next = delivery;
      return;
    }
    // Its turn ended before it was read, and it began this one.
    if (delivery.turn !== turn && !turn.taken && !turn.ctx && turn.wakes.length === 0) {
      Object.assign(turn, { ctx, wakes, taken: true });
      if (delivery.halted) this.#peers.stop(party);
      return;
    }
    this.join(turn, delivery);
  }

  join(turn, { item, wakes, halted }) {
    if (halted) return;
    turn.came.push(...wakes);
    if (item.kind !== 'ask' || isOver(item)) return;
    item.ask.midway = true;
    hold(turn, item.ask);
  }

  #fail(party, delivery, reason, unknown = false) {
    if (party.mid.get(delivery.id) !== delivery) return;
    const peers = this.#peers, { item, wakes, undo, halted } = delivery;
    peers.post()?.failed(delivery, unknown);
    party.mid.delete(delivery.id);
    for (const back of undo.toReversed()) back();
    if (unknown) peers.warn(`peers: nobody can tell whether ${party.key} read a message (${reason})`);
    if (unknown || halted) {
      if (item.kind === 'ask' && !isOver(item)) peers.settle(item.ask, 'failed', reason);
      if (item.kind === 'note' && !unknown) peers.post()?.undelivered(item, reason);
      for (const wake of wakes) { wake.lost?.(reason, unknown); peers.rooms()?.refused(party.key, wake, reason); }
    } else if (!isOver(item)) {
      // Not again into this turn, but where it stood in the line.
      item.waits = true;
      const at = party.inbox.findIndex(({ n = 0 }) => n > item.n);
      party.inbox.splice(at < 0 ? party.inbox.length : at, 0, item);
    }
    if (party.turn?.cut && party.mid.size === 0) peers.cutShort(party);
    else peers.deliver(party);
  }

  /** Its asker or its room took it back: it must not be submitted any more. */
  halt(party, matches) {
    const found = [...party.mid.values()].filter(({ ctx }) => ctx && matches(ctx));
    for (const delivery of found) delivery.halted = true;
    return found.length > 0;
  }

  /** The session is gone with what it may or may not have read. */
  gone(party) {
    for (const delivery of party.mid.values()) {
      for (const wake of delivery.wakes) wake.lost?.('its session ended', true);
      this.#peers.post()?.failed(delivery, true);
      for (const back of delivery.undo.toReversed()) back();
    }
    party.mid.clear();
  }
}
