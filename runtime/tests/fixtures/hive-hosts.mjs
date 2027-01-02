// Whole hosts (AgentHub) over a phone, whose agents do what a test says, and which can crash.
import { cpSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { AgentHub } from '../../agent-host/lib/agents/hub.js';

export const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
export async function until(check, what = check) {
  for (let n = 0; n < 1000; n++) { const value = await check(); if (value) return value; await pause(5); }
  throw new Error(`timed out waiting for ${what}`);
}

/** A line between two nodes; the returned function cuts it, and what is on it is lost. */
export function join2(a, b) {
  let up = true;
  const over = other => frame => { const text = JSON.stringify(frame); setImmediate(() => up && other().receive(JSON.parse(text))); };
  const here = a.link(b.id, over(() => there)), there = b.link(a.id, over(() => here));
  return () => { up = false; here.down(); there.down(); };
}

/** Time that only moves when told to. */
export function clockAt(time = 1_000_000_000_000) {
  const timers = new Set();
  return {
    now: () => time,
    set: (fn, ms) => { const timer = { fn, at: time + ms }; timers.add(timer); return timer; },
    clear: timer => timers.delete(timer),
    async by(ms) {
      for (const end = time + ms; time < end;) {
        time = Math.min(end, ...[...timers].map(({ at }) => Math.max(at, time)));
        for (const timer of [...timers]) if (timer.at <= time && timers.delete(timer)) timer.fn();
        await new Promise(resolve => setImmediate(resolve));
      }
    },
  };
}

/** What the host tells of the messages it keeps. */
export const shown = host => [...host.node.feed('hive').entries.values()].flatMap(([, { post }]) => (post && !post.gone ? [post] : []));

/** `play({ key, text, n, call })` is a turn. `saved` are the conversations on its disk: what each has heard. */
export async function host(t, agent, play, { dataRoot, saved = new Map(), log = [] } = {}) {
  dataRoot ??= await mkdtemp(join(tmpdir(), 'hive-post-'));
  const s = { dataRoot, saved, play, dead: false, holdTurns: false, refuses: undefined };
  let turns = 0;
  const backend = (id, installed) => ({
    id, descriptor: { label: id.toUpperCase() }, detect: async () => ({ installed, auth: 'ok' }),
    async open(target) {
      const sessionId = target.sessionId ?? `${saved.size + 1}`, key = `${id}/${sessionId}`, listeners = new Set();
      if (!saved.has(key)) saved.set(key, []);
      const emit = (...events) => { if (!s.dead) for (const fn of listeners) fn(events); };
      const session = {
        ref: { backendId: id, sessionId }, cwd: target.cwd, status: 'idle', capabilities: { native: {} },
        history: async () => log.map(({ id, text }, n) => ({ type: 'user.message', id: id ?? `peer-0-${n}`, text })), subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); },
        async submit({ clientMessageId, text }, placement) {
          if (s.dead) return { accepted: true };
          // For sure: without `dropped` nobody could tell whether it was read.
          if (s.refuses) return { accepted: false, dropped: true, reason: s.refuses };
          if (placement === 'steer' && session.status === 'running') {
            saved.get(key).push(text);
            emit({ type: 'user.message', id: clientMessageId, text });
            return { accepted: true };
          }
          const turn = ++turns;
          s.given = text;
          const run = async () => {
            if (s.dead) return;
            session.status = 'running';
            saved.get(key).push(text);
            emit({ type: 'turn.start', turn }, { type: 'user.message', id: clientMessageId, text });
            const said = await s.play({ key, text, n: saved.get(key).length, call: (tool, args) => s.hub.peers.call(key, tool, args) }).catch(error => `failed: ${error.message}`);
            session.status = 'idle';
            emit({ type: 'assistant.message', blocks: [{ type: 'text', text: said ?? '' }] }, { type: 'turn.end', turn, reason: { kind: 'completed' } });
          };
          // Taken into the queue of the agent, which has not begun on it.
          if (s.holdTurns) s.begin = run; else setImmediate(run);
          return { accepted: true };
        },
        cancel: async () => ({ outcome: 'confirmed' }), dispose: async () => {},
      };
      return session;
    },
  });
  s.hub = new AgentHub({ dataRoot, peers: [], load: async () => ({ claudeBackend: backend('claude', agent === 'claude'), codexBackend: backend('codex', agent === 'codex'), ACP_PRESETS: [], createAcpBackend: spec => backend(`acp:${spec.key}`, false), closeAllCodexHubs() {} }) });
  s.node = s.hub.node; s.peers = s.hub.peers; s.rooms = s.peers.rooms;
  // What the conversations on disk show of themselves before they are opened.
  if (log.length > 0) s.hub.preview = async () => ({ events: log.map(({ id, text }, n) => ({ type: 'user.message', id: id ?? `peer-0-${n}`, text })) });
  await s.rooms.ready;
  s.self = s.rooms.self;
  s.heard = () => [...saved.values()].flat();
  s.stop = async () => { s.cut?.(); await s.hub.dispose(); };
  s.link = phone => { s.cut = join2(phone, s.node); };
  /** The host is gone at once: another starts from what was on its disk at that moment. */
  s.crash = async (next = {}) => {
    s.cut?.(); s.dead = true;
    const copy = await mkdtemp(join(tmpdir(), 'hive-post-'));
    cpSync(dataRoot, copy, { recursive: true });
    const again = await host(t, agent, next.play ?? s.play, { dataRoot: copy, saved, log: next.log });
    return again;
  };
  s.start = () => s.hub.start({ backendId: agent, target: { kind: 'create', cwd: dataRoot } });
  s.knows = other => until(() => s.rooms.others.reaches(other.self) && s.rooms.others.agents().length, `${s.self} to know ${other.self}`);
  t.after(async () => { s.dead = true; await s.stop(); await rm(dataRoot, { recursive: true, force: true }); });
  return s;
}
