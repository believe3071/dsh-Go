// An ACP session of DSH together with its line (dsh-line.js): it is running while DSH runs, also without a prompt, what
// was steered in shows where it was read, and a stop reaches work no prompt is waiting for.
import { DshTurns } from './dsh-turns.js';

const endOf = ({ kind, message } = {}) => (kind === 'aborted' || kind === 'interrupted' ? { kind: 'interrupted' }
  : kind === 'error' ? { kind, message: message ?? 'the turn failed' } : { kind: 'completed' });

const picturesOf = ({ images = [] }) => Promise.all(images.map(async ({ read, mediaType, name }) => ({ mediaType, name, data: (await read()).toString('base64') })));

/** `dropped(id, reason, unknown)`: a steered message that will not be read. */
export function withLine(session, line, dropped) {
  const turns = new DshTurns(), listeners = new Set();
  // The adapter calls itself running after an answered permission, also when no prompt is under way: nothing ends that.
  let prompting = false, stuck = false, stopped = false, told;
  const emit = events => { if (events.length) for (const listener of [...listeners]) listener(events); };
  const own = () => (session.status === 'running' && stuck ? 'idle' : session.status);
  const status = () => (own() === 'idle' && line.running ? 'running' : own());
  const settle = () => {
    if (prompting || own() === 'disposed') return [];
    const events = line.running ? turns.begin() : turns.end(stopped ? { kind: 'interrupted' } : endOf(line.reason));
    if (!line.running) stopped = false;
    return events;
  };
  const state = events => {
    if (prompting || status() === told) return events;
    told = status();
    return [...events, { type: 'session.status', status: told }];
  };
  session.subscribe(batch => {
    const mine = event => event.type === 'session.status' && event.parentCallId === undefined && ['idle', 'running'].includes(event.status);
    const states = batch.filter(mine);
    if (session.status === 'idle') prompting = stuck = false;
    else if (states.at(-1)?.status === 'running') stuck = !prompting;
    if (states.length) told = prompting ? 'running' : undefined;
    const events = turns.pass(batch.filter(event => !mine(event) || (prompting && event.status === 'running')));
    emit(state(events));
    if (session.status === 'disposed') return line.end();
    // The prompt is over. DSH had come to rest by then or goes on by itself: what the line last said may be older.
    if (states.at(-1)?.status === 'idle' && line.running) void line.sync().catch(() => {}).then(() => emit(state(settle())));
  });
  line.bind(session.ref.sessionId, {
    state: () => emit(state(settle())),
    took: (id, text) => {
      const cut = turns.cut();
      emit([...cut, { type: 'user.message', id, turn: turns.open, time: Date.now(), source: 'user', text, blocks: [{ type: 'text', text }] }]);
    },
    dropped,
  });
  return Object.create(session, {
    status: { get: status },
    subscribe: { value: listener => { listeners.add(listener); return () => listeners.delete(listener); } },
    history: { value: async () => { const history = await session.history(); turns.seen(history); return history; } },
    submit: { value: async (input, placement) => {
      if (status() !== 'idle') return { accepted: false, reason: 'busy', dropped: true };
      if (stuck) {
        const result = await line.deliver(input.clientMessageId, input.text, await picturesOf(input), () => true, 'steer', true);
        return result.accepted ? result : { ...result, dropped: true };
      }
      prompting = true;
      try {
        const result = await session.submit(input, placement);
        if (!result.accepted) prompting = false;
        return result;
      } catch (error) { prompting = false; throw error; }
    } },
    cancel: { value: async cause => {
      if (prompting || !line.running) return session.cancel(cause);
      stopped = true;
      try { await line.stop(); } catch (error) { stopped = false; throw error; }
      return { stillQueued: [], outcome: 'confirmed' };
    } },
    dispose: { value: async () => { line.end(); await session.dispose(); } },
  });
}
