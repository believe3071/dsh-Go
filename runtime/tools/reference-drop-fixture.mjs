export { load, fixture, preparedData } from './session-reference-fixture.mjs';

export async function serializedDuring(action) {
  const original = JSON.stringify;
  const counts = { fullCalls: 0, fullBytes: 0, itemCalls: 0, itemBytes: 0 };
  JSON.stringify = function (value, ...args) {
    const result = Reflect.apply(original, this, [value, ...args]);
    if (value?.sessionId === 'reference-source' && Array.isArray(value.conversation)) {
      counts.fullCalls++;
      counts.fullBytes += Buffer.byteLength(result, 'utf8');
    } else if (value?.role === 'user' && typeof value.text === 'string' && Object.keys(value).length === 2) {
      counts.itemCalls++;
      counts.itemBytes += Buffer.byteLength(result, 'utf8');
    }
    return result;
  };
  try { return { result: await action(), counts }; }
  finally { JSON.stringify = original; }
}
