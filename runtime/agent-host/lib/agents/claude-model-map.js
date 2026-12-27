// Claude Code lists a fixed set of model slots (default/opus/sonnet/haiku/…), and a custom
// channel maps each slot to a real model id. Several slots therefore carry the same model,
// so the picker showed the same name several times. This wrapper presents the channel's real
// models once each and maps a pick back onto whichever slot carries it.
export async function wrapClaudeModelsCapability(modelsCap, channelModels) {
  const clean = [...new Set((channelModels ?? []).filter(m => typeof m === 'string' && m.trim()).map(m => m.trim()))];
  if (clean.length === 0 || typeof modelsCap?.list !== 'function' || typeof modelsCap?.set !== 'function') return modelsCap;

  // slot id -> the real model that slot runs (the vendor labels each row with the real id).
  let rows = [];
  try {
    rows = await modelsCap.list();
  } catch {
    return modelsCap;
  }
  const actualOf = row => (typeof row?.label === 'string' && row.label.trim() !== '' ? row.label.trim() : undefined);
  const rowForModel = new Map();
  for (const row of rows) {
    const actual = actualOf(row);
    if (actual !== undefined && !rowForModel.has(actual)) rowForModel.set(actual, row);
  }
  if (rowForModel.size === 0) return modelsCap;
  const models = [...clean.filter(model => rowForModel.has(model)), ...[...rowForModel.keys()].filter(model => !clean.includes(model))];
  if (models.length === 0) return modelsCap;

  const currentSlot = modelsCap.current?.()?.model;
  const currentRow = rows.find(row => row?.id === currentSlot || (row?.resolvedModel !== undefined && row.resolvedModel === currentSlot));
  const state = { current: actualOf(currentRow) ?? models[0] };

  return {
    list: async () => models.map(model => ({ id: model, label: model })),
    current: () => ({ model: state.current }),
    set: async ref => {
      const model = typeof ref?.model === 'string' ? ref.model : '';
      if (!models.includes(model)) throw new Error(`Unsupported Claude custom model: ${model}`);
      const result = await modelsCap.set({ model: rowForModel.get(model).id });
      if (result?.kind === 'refused') throw new Error(result.reason || 'Claude refused the model switch');
      state.current = model;
      return result ?? { kind: 'switched' };
    },
  };
}
