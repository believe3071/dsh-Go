import assert from 'node:assert/strict';
import { test } from 'node:test';
import { wrapClaudeModelsCapability } from '../bridge/dsh-go-bridge/lib/agents/claude-model-map.js';

// What Claude Code reports for a channel mapping two models onto four slots.
function slotsCapability(mapping, currentSlot) {
  const rows = Object.entries(mapping).map(([id, actual]) => ({ id, label: actual, description: `${id} slot` }));
  let current = currentSlot;
  const sets = [];
  return {
    sets,
    list: async () => rows,
    current: () => ({ model: current }),
    set: async (ref) => {
      if (!rows.some(row => row.id === ref.model)) return { kind: 'refused', reason: 'unknown slot' };
      sets.push(ref.model);
      current = ref.model;
      return { kind: 'switched' };
    },
  };
}

test('Claude lists each real model once and maps a pick onto its slot', async () => {
  const cap = slotsCapability({
    default: 'trae-cn/kimi-k3.2-flash',
    sonnet: 'trae-cn/kimi-k3.2-flash',
    opus: 'workbuddy/kimi-k3.2-flash',
    haiku: 'workbuddy/kimi-k3.2-flash',
  }, 'sonnet');
  const wrapped = await wrapClaudeModelsCapability(cap, ['trae-cn/kimi-k3.2-flash', 'workbuddy/kimi-k3.2-flash']);
  assert.deepEqual((await wrapped.list()).map(row => row.id), ['trae-cn/kimi-k3.2-flash', 'workbuddy/kimi-k3.2-flash']);
  assert.equal(wrapped.current().model, 'trae-cn/kimi-k3.2-flash');
  await wrapped.set({ model: 'workbuddy/kimi-k3.2-flash' });
  assert.deepEqual(cap.sets, ['opus']);
  assert.equal(wrapped.current().model, 'workbuddy/kimi-k3.2-flash');
  await assert.rejects(() => wrapped.set({ model: 'not-a-model' }), /Unsupported Claude custom model/);
});

test('Claude keeps the vendor list when the channel names one model or the agent lists none', async () => {
  const single = slotsCapability({ default: 'trae-cn/kimi-k3.2-flash', sonnet: 'trae-cn/kimi-k3.2-flash' }, 'default');
  const wrappedSingle = await wrapClaudeModelsCapability(single, ['trae-cn/kimi-k3.2-flash']);
  assert.equal((await wrappedSingle.list()).length, 1);
  assert.equal(wrappedSingle.current().model, 'trae-cn/kimi-k3.2-flash');

  const empty = { list: async () => [], current: () => ({ model: 'default' }), set: async () => ({ kind: 'switched' }) };
  assert.equal(await wrapClaudeModelsCapability(empty, ['a']), empty);
  assert.equal(await wrapClaudeModelsCapability(single, []), single);
});
