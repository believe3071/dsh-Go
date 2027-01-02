// Reaching a DSH agent in the middle of its work. Shared by everything that runs inside a DSH process:
// the ACP plugin (dsh-line-plugin.js) and the WebDSH and Desktop one (dsh-peer.js).
import { randomUUID } from 'node:crypto';

const watched = new WeakMap(); // agent -> the interrupt under way

export const MODES = ['steer', 'queue', 'interrupt'];

/** Whether this DSH has what steering needs. */
export const steerable = agent => [agent?.steer, agent?.cancel, agent?.wake, agent?.inbox?.remove].every(part => typeof part === 'function');

/** `content` with its pictures taken in, which a message of DSH's own only refers to; throws if the model takes none. */
export async function admitted(ctx, agent, content) {
  const { provider, model } = agent.model.current(), { inputModalities } = await ctx.get('llm').resolveModelInfo(provider, model);
  if (inputModalities && !inputModalities.includes('image')) throw new Error('this model takes no pictures');
  return ctx.get('attachments').admitPromptContent(content);
}

/** Put `content` into the running turn. Synchronous, so that no stop can come between the caller's checks and this. */
export function steer(agent, id, content) {
  agent.steer({ id: randomUUID(), role: 'user', content, source: { kind: 'user', rpcId: id } });
}

const idOf = message => (message.source?.kind === 'user' ? message.source.rpcId : undefined);
const pending = agent => [...agent.inbox?.nextStep ?? [], ...agent.inbox?.nextTurn ?? []];

/**
 * Break off the current step for message `id`, which was steered in; subagents and the inbox stay. If the agent is
 * reading it already, there is nothing to break off. DSH pauses or disarms the goal of a cancelled turn, which is
 * right for the person's stop and wrong here: it is taken up again, unless the person changed, paused or stopped it
 * meanwhile.
 */
export function interrupt(ctx, agent, id) {
  if (agent.status === 'idle' || !pending(agent).some(message => idOf(message) === id)) return;
  if (!watched.has(agent)) watch(ctx, agent);
  watched.get(agent).cancel.call(agent, { kind: 'user' }, { keepInbox: true });
  agent.wake();
}

/** Whether the turn that ends now was cut short by `interrupt`, and not by the person. */
export const interrupted = agent => watched.get(agent)?.stopped === false;

/** Whether the person's stop is under way: DSH would open a new turn for what comes now. */
export const stopping = agent => agent.status !== 'idle' && agent.phase?.abort?.signal.aborted === true && !interrupted(agent);

function watch(ctx, agent) {
  const goals = ctx.get('goals'), before = goals?.get(agent), { cancel } = agent, inherited = !Object.hasOwn(agent, 'cancel');
  const state = { cancel, stopped: false };
  let changed = false, paused;
  // To DSH a stop is one more cancel of a turn that is already being cancelled: nothing else tells of it.
  agent.cancel = function (...args) { state.stopped = true; return cancel.apply(this, args); };
  const offs = [
    ctx.on('goal/changed', event => {
      if (event.agent !== agent) return;
      // DSH's own pause comes as the turn comes to rest.
      if (event.change.operation === 'pause' && agent.status === 'idle' && paused === undefined) paused = event.change.goal.revision;
      else changed = true;
    }),
    ctx.on('agent/status', event => { if (event.agent === agent && event.status === 'idle') setImmediate(finish); }),
    ctx.on('agent/disposed', event => { if (event.agent === agent) { changed = true; finish(); } }),
  ];
  function finish() {
    if (watched.get(agent) !== state) return;
    watched.delete(agent);
    for (const off of offs) off();
    if (inherited) delete agent.cancel; else agent.cancel = cancel;
    if (state.stopped || changed || before?.phase !== 'active' || before.activation !== 'armed') return;
    const goal = goals.get(agent);
    const ours = goal?.id === before.id && (goal.phase === 'paused' ? goal.revision === paused
      : goal.phase === 'active' && goal.revision === before.revision && goal.activation !== 'armed');
    if (!ours) return;
    try { goals.resume(agent, { id: goal.id, revision: goal.revision }); }
    catch (error) { ctx.logger?.warn?.(`hive: the goal stays paused after an interrupt (${error?.message ?? error})`); }
  }
  watched.set(agent, state);
}

/** Take back what other agents said and a session at rest has not read: nothing would make it read that. */
export function takeBack(agent) {
  for (const message of pending(agent)) {
    if (idOf(message)?.startsWith?.('peer-')) agent.inbox.remove(message.id);
  }
}

/** `dropped(agent, id)` for each message of another agent that left the inbox unread. */
export function watchInbox(ctx, dropped) {
  const claimed = new Map(); // message id -> { agent, id }, from leaving the inbox for a step to being written down
  const lost = (agent, message) => { if (!pending(agent).some(({ id }) => id === message.id)) dropped(agent, idOf(message)); };
  const ours = message => idOf(message)?.startsWith?.('peer-');
  ctx.on('agent/inbox/claimed', ({ agent, message }) => { if (ours(message)) claimed.set(message.id, { agent, message }); });
  ctx.on('session/event', (_session, { type, data }) => { if (type === 'user/message') claimed.delete(data.id); });
  // Moved within the inbox, it is taken out and put back at once.
  ctx.on('agent/inbox/discarded', ({ agent, message }) => { if (ours(message)) queueMicrotask(() => lost(agent, message)); });
  ctx.on('agent/status', ({ agent, status }) => {
    if (status !== 'idle') return;
    // A stop during the claim discards it without a word. What is claimed from now on is the next turn's.
    const unread = [...claimed].filter(([, entry]) => entry.agent === agent);
    for (const [id] of unread) claimed.delete(id);
    setImmediate(() => {
      for (const [, { message }] of unread) lost(agent, message);
      // Maintenance counts as idle, but reads the inbox when it is done.
      if (agent.status === 'idle' && agent.phase?.kind !== 'maintenance') takeBack(agent);
    });
  });
  ctx.on('agent/disposed', ({ agent }) => { for (const [id, entry] of claimed) if (entry.agent === agent) claimed.delete(id); });
}
