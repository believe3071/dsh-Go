// Replies too large for one secure message. Chat history is cut to a window that loads
// quickly, and the client pages in the rest on scroll. Anything else above the inline size
// (`harness.remote.transfer.v1`, `harness.remote.stream.transfer.v1`) is pulled in chunks at
// the client's own pace. Sizes match packages/dsh_remote tunnel_carrier.dart.
import { ProtocolError, uuidV7 } from './protocol.js';

export const INLINE_BYTES = 2 * 1024 * 1024;
const WINDOW_BYTES = INLINE_BYTES - 64 * 1024; // leaves room for the message around a window
const CHUNK_BYTES = 512 * 1024;
const MAX_TRANSFER_BYTES = 288 * 1024 * 1024;
const MESSAGE_TYPES = new Set(['user/message', 'assistant/message']);

/**
 * Drops the oldest records of a history window above `limit`. Cuts only where DSH's own
 * paginate() may, at a message and the events it was built from, and keeps at least the
 * newest message whatever its size.
 */
export function fitWindow(window, limit = WINDOW_BYTES) {
  const { records, ...rest } = window;
  let bytes = Buffer.byteLength(JSON.stringify(rest));
  let cut = records.length;
  for (let index = records.length - 1; index >= 0; index--) {
    bytes += Buffer.byteLength(JSON.stringify(records[index])) + 1;
    if (bytes > limit && cut < records.length) {
      return cut === 0 ? window : { ...window, records: records.slice(cut), hasMore: true };
    }
    const { type, surfaceOp, seq, sourceEventSeqs = [] } = records[index].event;
    if (!MESSAGE_TYPES.has(type) || surfaceOp !== 'append') continue;
    const start = index - (seq - Math.min(seq, ...sourceEventSeqs));
    if (start >= 0) cut = Math.min(cut, start);
  }
  return window;
}

export class Transfers {
  // transferId -> { bytes, streamId } to read, { parts, totalBytes } being sent, or {} while its request runs
  #held = new Map();

  /** Descriptor of `bytes`, or null above what the client accepts. */
  hold(bytes, { transferId = uuidV7(), streamId } = {}) {
    if (bytes.length > MAX_TRANSFER_BYTES) return null;
    this.#held.set(transferId, { bytes, streamId });
    return { kind: 'chunked', transferId, totalBytes: bytes.length, totalChunks: Math.ceil(bytes.length / CHUNK_BYTES) };
  }

  read({ transferId, index }) {
    const bytes = this.#held.get(transferId)?.bytes;
    if (!bytes || !Number.isInteger(index) || index < 0 || index * CHUNK_BYTES >= bytes.length) {
      throw new ProtocolError('Unknown transfer or chunk.');
    }
    const start = index * CHUNK_BYTES;
    return { transferId, index, data: bytes.subarray(start, start + CHUNK_BYTES).toString('base64') };
  }

  open({ transferId, totalBytes }) {
    if (typeof transferId !== 'string' || !(totalBytes > 0 && totalBytes <= MAX_TRANSFER_BYTES)) {
      throw new ProtocolError('Invalid transfer.');
    }
    this.#held.set(transferId, { parts: [], totalBytes });
    return { opened: true, transferId };
  }

  chunk({ transferId, index, data }) {
    const held = this.#held.get(transferId);
    if (!held?.parts || index !== held.parts.length || typeof data !== 'string'
      || index * CHUNK_BYTES >= held.totalBytes) throw new ProtocolError('Unknown transfer or chunk.');
    const part = Buffer.from(data, 'base64');
    if (part.length !== Math.min(CHUNK_BYTES, held.totalBytes - index * CHUNK_BYTES)) throw new ProtocolError('Invalid chunk length.');
    held.parts.push(part);
    return { accepted: true, transferId, index };
  }

  /** The complete request a client sent in chunks. Its id stays reserved for the reply until closed. */
  take(transferId) {
    const held = this.#held.get(transferId);
    this.#held.delete(transferId);
    const bytes = Buffer.concat(held?.parts ?? []);
    if (!held?.parts || bytes.length !== held.totalBytes) throw new ProtocolError('Incomplete transfer.');
    const request = JSON.parse(bytes.toString('utf8'));
    this.#held.set(transferId, {});
    return request;
  }

  /** False once the client gave up on the reply: nobody would read or close it. */
  awaited(transferId) { return this.#held.has(transferId); }

  close({ transferId }) {
    this.#held.delete(transferId);
    return { closed: true, transferId };
  }

  /** A cancelled stream's descriptor may never have reached its reader, who then cannot close it. */
  closeStream(streamId) {
    for (const [id, held] of this.#held) if (held.streamId === streamId) this.#held.delete(id);
  }

  clear() { this.#held.clear(); }
}
