// Runs inside `dsh --profile acp`, for the host that started it (dsh-line.js). ACP takes one prompt at a time and says
// nothing of what DSH does on its own: this tells when the session really runs and what it has really read, and
// steers, interrupts and stops it. Without the host's private file it does nothing.
import { readFileSync } from 'node:fs';
import { connect } from 'node:net';
import { LINE_ENV, readFrames } from './dsh-line-wire.js';
import { admitted, interrupt, interrupted, MODES, steer, steerable, stopping, watchInbox } from './dsh-steer.js';

export const name = 'dsh-go-line', inject = ['agents'];

const RETRY_MS = 500;
const PAUSE_MS = 50; // from a cancelled turn to the one that takes its place
const GOAL_MS = 3000; // the longest a goal may take from one round to the next and still count as running
const KEPT = 200;
const textOf = content => content.filter(({ type }) => type === 'text').map(({ text }) => text).join('');

export function apply(ctx) {
  const file = process.env[LINE_ENV];
  // What the agent runs must not find it.
  delete process.env[LINE_ENV];
  if (!file) return;
  let port, token, host;
  // Gone once used: the adapter may start the same command again to list the saved sessions.
  try { ({ port, token, host } = JSON.parse(readFileSync(file, 'utf8'))); } catch { return; }
  const fates = new Map(); // message id -> what became of it; told again after a reconnection
  const contents = new Map(); // message id -> content with its pictures taken in
  let socket, sessionId, timer, resting, running = false, run = 0, halted = false, reason, closed = false, trusted = false;
  const agent = () => (sessionId ? ctx.agents.get(sessionId) : undefined);
  const send = frame => { if (trusted) socket.write(JSON.stringify(frame) + '\n'); };
  const mine = session => session.id === sessionId;

  function tell(next) {
    clearTimeout(resting);
    if (next === running) return;
    running = next;
    if (running) run++;
    send({ op: 'state', running, run, reason });
  }
  const goalOn = () => {
    const goal = ctx.get('goals')?.get(agent());
    return goal?.phase === 'active' && goal.activation === 'armed';
  };
  /** Between two rounds of a goal, and after an interrupt, DSH is idle for a moment; that is no rest. */
  function look() {
    if (agent()?.status === 'running') return tell(true);
    clearTimeout(resting);
    resting = setTimeout(() => tell(false), goalOn() ? GOAL_MS : PAUSE_MS).unref();
  }
  function fate(id, op, more) {
    contents.delete(id);
    fates.set(id, { op, id, ...more });
    if (fates.size > KEPT) fates.delete(fates.keys().next().value);
    send(fates.get(id));
  }

  ctx.on('agent/status', event => { if (mine(event.agent.session)) look(); });
  for (const change of ['goal/changed', 'goal/activation-changed']) ctx.on(change, event => { if (mine(event.agent.session)) setImmediate(() => agent() && look()); });
  ctx.on('session/event', (session, { type, data }) => {
    if (!mine(session)) return;
    if (type === 'turn/start') halted = false;
    if (type === 'turn/end') halted = data.reason.kind === 'aborted' && !interrupted(agent());
    if (type === 'turn/end') reason = { kind: data.reason.kind, message: data.reason.error?.message };
    if (type === 'user/message' && data.source?.kind === 'user' && data.source.rpcId) fate(data.source.rpcId, 'took', { text: textOf(data.content) });
  });
  watchInbox(ctx, (from, id) => { if (mine(from.session)) fate(id, 'dropped'); });

  const does = {
    // Ahead of the message, so that nothing stands between the host's last check and the submission.
    async pictures({ id, text, images }) {
      contents.set(id, await admitted(ctx, agent(), [{ type: 'text', text }, ...images.map(image => ({ type: 'image', ...image }))]));
    },
    steer({ id, text, fresh }) {
      const root = agent();
      // The stop comes another way than this, and may have been quicker. `fresh` is for a session at rest.
      if (!fresh && (stopping(root) || (root.status === 'idle' && halted))) throw new Error('it was stopped');
      steer(root, id, contents.get(id) ?? [{ type: 'text', text }]);
    },
    sync() { if (agent().status === 'idle' && !goalOn() && !agent().inbox.hasPending) tell(false); },
    interrupt(frame) {
      does.steer(frame);
      interrupt(ctx, agent(), frame.id);
    },
    stop(frame) {
      if (frame.run !== run) return;
      const root = agent(), goals = ctx.get('goals'), idle = root.status === 'idle', goal = idle && goalOn() ? goals.get(root) : undefined;
      root.cancel({ kind: 'user' });
      halted = true;
      // Between two rounds there is no turn whose end would pause the goal.
      if (goal) goals.pause(root, { id: goal.id, revision: goal.revision });
    },
  };

  function receive(frame) {
    if (!trusted) {
      if (frame.host !== host) return socket.destroy();
      trusted = true;
      return;
    }
    if (frame.op === 'bind') {
      sessionId = frame.sessionId;
      if (!running && agent()?.status === 'running') { running = true; run++; }
      send({ op: 'state', running, run, reason, modes: steerable(agent()) ? MODES : [], fates: [...fates.values()] });
      return look();
    }
    Promise.resolve().then(() => does[frame.op](frame)).then(() => send({ reply: frame.n }), error => send({ reply: frame.n, error: String(error?.message ?? error) }));
  }
  function open() {
    trusted = false;
    const line = socket = connect(port, '127.0.0.1', () => line.write(JSON.stringify({ token }) + '\n'));
    line.unref();
    readFrames(line, receive);
    line.on('error', () => {});
    line.on('close', () => { trusted = false; if (!closed) timer = setTimeout(open, RETRY_MS).unref(); });
  }
  open();
  ctx.effect(() => () => { closed = true; clearTimeout(timer); clearTimeout(resting); socket.destroy(); }, 'dsh-go-line');
}
