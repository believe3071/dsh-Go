// Claude Code lists a fixed set of model slots (default/opus/sonnet/haiku/…), while a custom
// channel can list any number of models. Borrow a valid slot id for the CLI and record the
// logical model per channel so the model gateway rewrites upstream requests to the real model.
const selectedByChannel = new Map();

/** Logical model currently selected for this Claude channel (used by the model gateway). */
export function claudeSelectedModel(channelId) {
  return channelId ? selectedByChannel.get(channelId)?.current : undefined;
}

export async function wrapClaudeModelsCapability(modelsCap, channelModels, channelId) {
  const clean = [...new Set((channelModels ?? []).filter(m => typeof m === 'string' && m.trim()).map(m => m.trim()))];
  if (clean.length === 0 || !channelId || typeof modelsCap?.list !== 'function' || typeof modelsCap?.set !== 'function') {
    return modelsCap;
  }
  let rows = [];
  try {
    rows = (await modelsCap.list()).filter(row => typeof row?.id === 'string' && row.id !== '');
  } catch {
    return modelsCap;
  }
  if (rows.length === 0) return modelsCap;
  const actualOf = row => (typeof row?.label === 'string' && row.label.trim() !== '' ? row.label.trim() : undefined);
  const rowForModel = new Map();
  for (const row of rows) {
    const actual = actualOf(row);
    if (actual !== undefined && !rowForModel.has(actual)) rowForModel.set(actual, row);
  }

  const currentAcp = modelsCap.current?.()?.model;
  const currentActual = actualOf(rows.find(row => row?.id === currentAcp));
  let state = selectedByChannel.get(channelId);
  if (!state) {
    state = { current: clean.includes(currentActual) ? currentActual : clean[0] };
    selectedByChannel.set(channelId, state);
  }
  const slotFor = model => (rowForModel.get(model) ?? rows[0]).id;

  return {
    list: async () => clean.map(model => ({ id: model, label: model })),
    current: () => ({ model: state.current }),
    set: async ref => {
      const model = typeof ref?.model === 'string' ? ref.model : '';
      if (!clean.includes(model)) throw new Error(`Unsupported Claude custom model: ${model}`);
      // Set before calling the backend: it emits model.changed inside set(), and #receive reads current() then.
      const prev = state.current;
      state.current = model;
      try {
        const result = await modelsCap.set({ model: slotFor(model) });
        if (result?.kind === 'refused') throw new Error(result.reason || 'Claude refused the model switch');
        return result ?? { kind: 'switched' };
      } catch (error) {
        state.current = prev;
        throw error;
      }
    },
  };
}
