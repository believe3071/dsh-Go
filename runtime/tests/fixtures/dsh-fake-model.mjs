// A model without a network, for a real `dsh`: what it does next follows from what it was last told. It is a Cordis
// plugin, loaded with --patch. DSH_FAKE_LOG gets what happened, one JSON line each.
import { appendFileSync, readFileSync, rmSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

export const name = 'fake-model', inject = ['llm', 'agents'];

const sleep = (ms, signal) => new Promise((resolve, reject) => {
  const timer = setTimeout(resolve, ms);
  signal?.addEventListener('abort', () => { clearTimeout(timer); reject(signal.reason); }, { once: true });
});
const textOf = ({ content }) => content.filter(({ type }) => type === 'text').map(({ text }) => text).join('\n');
const usage = { type: 'usage', usage: { inputTokens: 1, outputTokens: 1 } };
let calls = 0;

function* say(text) {
  yield { type: 'block-start', index: 0, blockType: 'text' };
  yield { type: 'text-delta', index: 0, text };
  yield { type: 'block-end', index: 0, block: { type: 'text', text } };
  yield usage;
  yield { type: 'finish', reason: { kind: 'stop' } };
}
function* call(tool, args) {
  const id = `c${++calls}-${Date.now()}`, text = JSON.stringify(args);
  yield { type: 'block-start', index: 0, blockType: 'tool-call' };
  yield { type: 'tool-call-delta', index: 0, id, name: tool, argumentsDelta: text };
  yield { type: 'block-end', index: 0, block: { type: 'tool-call', id, name: tool, arguments: text } };
  yield usage;
  yield { type: 'finish', reason: { kind: 'tool-calls' } };
}
const bash = (seconds, word) => call('bash', { command: `sleep ${seconds}; echo ${word}`, description: 'sleep' });

export async function apply(ctx, { dsh, log }) {
  const { LlmAdapter } = await import(pathToFileURL(createRequire(dsh).resolve('@deepseek-ai/dsh-llm')));
  const note = (session, what) => appendFileSync(log, JSON.stringify({ at: Date.now(), who: session.header.origin === 'subagent' ? 'child' : 'root', ...what }) + '\n');
  ctx.on('goal/changed', ({ agent, change }) => note(agent.session, { goal: change.operation, rounds: change.roundsStarted }));
  ctx.on('session/event', (session, { type, data }) => {
    if (type === 'user/message') note(session, { heard: textOf(data), from: data.source?.kind });
    if (type === 'assistant/message' && textOf(data.message)) note(session, { said: textOf(data.message) });
    if (type === 'tool/call') note(session, { call: data.name });
    if (type === 'tool/result') note(session, { result: textOf(data.message) });
    if (type === 'turn/end') note(session, { end: data.reason.kind });
  });
  class Fake extends LlmAdapter {
    async listModels(provider) { return [{ provider, id: 'm', name: 'm' }]; }
    async* stream({ messages, tools = [], signal }) {
      const talk = messages.filter(({ role }) => role !== 'system'), last = talk.findLastIndex(({ role }) => role === 'assistant');
      const fresh = talk.slice(last + 1), told = fresh.filter(({ role }) => role === 'user').map(textOf).join('\n');
      const results = fresh.some(({ role }) => role === 'tool');
      await sleep(100, signal);
      const child = /CHILD (\d+)/.exec(talk.filter(({ role }) => role === 'user').map(textOf)[0] ?? '');
      if (child) return yield* results ? say('child done') : bash(child[1], 'child-slept');
      if (results && /THINK/.test(talk.filter(({ role }) => role === 'user').map(textOf).join())) await sleep(2000, signal);
      const peer = /PEER\[(.*?)\]/.exec(told), ask = /\b(a\d+)\b/.exec(told)?.[1];
      const send = tools.map(tool => tool.name ?? tool.function?.name).find(tool => /peers.*send$/.test(tool));
      if (peer) return yield* ask && send ? call(send, { reply_to: ask, message: `ANSWER[${peer[1]}]` }) : say(`ANSWER[${peer[1]}]`);
      if (/LIST PEERS/.test(told)) return yield* tools.some(tool => (tool.name ?? tool.function?.name) === 'peers') ? call('peers', {}) : say('no peers here');
      const long = /LONG (\d+)/.exec(told);
      if (/SUBAGENT/.test(told)) return yield* call('subagent', { description: 'long child', prompt: 'CHILD 6' });
      if (long) return yield* bash(long[1], 'root-slept');
      if (/GOAL/.test(told)) return yield* call('create_goal', { objective: 'keep going', max_goal_rounds: 5 });
      if (/goal_round/.test(told)) return yield* bash(1, 'round-slept');
      yield* say(results ? 'work finished' : 'noted');
    }
  }
  ctx.llm.registerAdapter(['fake'], new Fake());
  // What the person would do in the page: open a conversation and write to it.
  const asked = join(dirname(log), 'open');
  const look = setInterval(() => {
    const controller = ctx.get('sessionController');
    let wanted;
    try { wanted = controller && JSON.parse(readFileSync(asked, 'utf8')); } catch { return; }
    if (!wanted) return;
    rmSync(asked);
    const requestId = `own-${Date.now()}`;
    void controller.prompt({ requestId, sessionId: wanted.id, mode: 'queue', content: [{ type: 'text', text: wanted.text }] }, AbortSignal.timeout(10_000))
      .catch(error => appendFileSync(log, JSON.stringify({ at: Date.now(), failed: error.message }) + '\n'));
  }, 50);
  ctx.effect(() => () => clearInterval(look), 'fake-model');
}
