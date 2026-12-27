import assert from 'node:assert/strict';
import { test } from 'node:test';
import { claudeSelectedModel, wrapClaudeModelsCapability } from '../bridge/dsh-go-bridge/lib/agents/claude-model-map.js';

test('claude wrapper lists all 9 channel models even with 4 slots and exposes picked model to gateway', async () => {
  const calls = [];
  const modelsCap = {
    current: () => ({ model: 'sonnet' }),
    list: async () => [
      { id: 'default', label: 'm1' },
      { id: 'sonnet', label: 'm1' },
      { id: 'opus', label: 'm2' },
      { id: 'haiku', label: 'm2' },
    ],
    set: async ({ model }) => { calls.push(model); return { kind: 'switched' }; },
  };
  const clean = Array.from({ length: 9 }, (_, i) => `m${i + 1}`);
  const chId = 'test-claude-nine';
  const w = await wrapClaudeModelsCapability(modelsCap, clean, chId);
  assert.deepEqual((await w.list()).map(o => o.id), clean);
  assert.deepEqual(await w.list().then(r => r.map(o => o.label)), clean);
  assert.equal(w.current().model, 'm1');
  assert.equal(claudeSelectedModel(chId), 'm1');

  // m9 has no dedicated slot: borrows a valid slot id and records m9 for gateway rewrite
  await w.set({ model: 'm9' });
  assert.equal(w.current().model, 'm9');
  assert.equal(claudeSelectedModel(chId), 'm9');
  assert.ok(['default', 'sonnet', 'opus', 'haiku'].includes(calls.at(-1)));

  // m2 maps back to its own slot
  await w.set({ model: 'm2' });
  assert.equal(calls.at(-1), 'opus');
  assert.equal(claudeSelectedModel(chId), 'm2');
});

test('claude wrapper rejects unknown models and rolls back state.current on refused/error', async () => {
  const modelsCap = {
    current: () => ({ model: 'default' }),
    list: async () => [{ id: 'default', label: 'a' }, { id: 'opus', label: 'b' }],
    set: async ({ model }) => (model === 'opus' ? { kind: 'refused', reason: 'nope' } : { kind: 'switched' }),
  };
  const chId = 'test-claude-rollback';
  const w = await wrapClaudeModelsCapability(modelsCap, ['a', 'b'], chId);
  await assert.rejects(() => w.set({ model: 'ghost' }), /Unsupported Claude custom model/);
  assert.equal(w.current().model, 'a');
  await assert.rejects(() => w.set({ model: 'b' }), /nope/);
  assert.equal(w.current().model, 'a');
  assert.equal(claudeSelectedModel(chId), 'a');
});

test('claude wrapper passes through unwrapped when models or channelId missing', async () => {
  const base = { list: async () => [{ id: 'x' }], set: async () => ({}) };
  assert.equal(await wrapClaudeModelsCapability(base, [], 'ch'), base);
  assert.equal(await wrapClaudeModelsCapability(base, ['a'], undefined), base);
});
