// Files that go along with a message, also to another host.
//
// Nobody on the way may hold a whole file: a relay keeps what it passes on for as long as somebody
// reads it. So a file is read in windows, each a feed of its own (`to/<node>/body/<ref>/<n>`), which
// its writer fills when it is opened and empties when the reader has left. Two at a time keep a slow
// route busy. Any relay that lets `to/` through passes them on, and messages do not wait for them.
//
// What was measured when the file was offered is what arrives, or nothing does: the sender checks each
// window before it goes out, the receiver the length, the order and the digest of the whole.
import { createHash, randomBytes } from 'node:crypto';
import { constants } from 'node:fs';
import { mkdir, open, readdir, readFile, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { newId } from '../hive/feed.js';
import { AgentError } from './errors.js';
import { hostOwned } from './host-owned.js';
import { PeerError } from './peers.js';
import { fileName, madeType, notHere, readMade } from './room-files.js';

export const HAND_LIMITS = { maxFiles: 6, maxFileBytes: 20 * 1024 * 1024, maxMessageBytes: 40 * 1024 * 1024 };
const WINDOW = 256 * 1024, AHEAD = 2;
const PIECE = 6 * 1024; // 8 KiB in base64: two fill a frame, and one is not long on a slow link
const STALLED = 60_000, KEPT = 30 * 24 * 60 * 60_000, MAX_NAME_BYTES = 200;
// Hex, as some file systems do not tell upper from lower case. Nobody can guess one.
const REF = /^[0-9a-f]{32}$/, SHA = /^[0-9a-f]{64}$/;
const is = (value, pattern) => typeof value === 'string' && pattern.test(value);
const ABOUT = '.about.json'; // no safe name starts with a dot

const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const mib = bytes => `${bytes / 1024 / 1024} MiB`;
const typeOf = name => (/\.zip$/i.test(name) ? 'application/zip' : madeType(name));
const windowsOf = size => Math.ceil(size / WINDOW);
const windowBytes = (size, index) => Math.min(WINDOW, size - index * WINDOW);

/** One line that reads as what it is, and a file on every system. Making a safe name safe changes nothing. */
export function safeName(name) {
  const leaf = fileName(String(name ?? '').replace(/[\x80-\x9f\u200e\u200f\u2028-\u202e\u2066-\u2069]/g, '')).replace(/\p{Surrogate}/gu, '');
  const dot = leaf.lastIndexOf('.'), ext = dot > 0 && leaf.length - dot <= 16 ? leaf.slice(dot) : '';
  let stem = '';
  for (const char of ext ? leaf.slice(0, dot) : leaf) {
    if (Buffer.byteLength(stem + char + ext) > MAX_NAME_BYTES) break;
    stem += char;
  }
  const safe = (stem + ext).replace(/[.\s]+$/, '') || 'file';
  return /^(con|prn|aux|nul|com\d|lpt\d)(\.|$)/i.test(safe) ? `_${safe}` : safe;
}

function checkTotals(files) {
  if (files.length > HAND_LIMITS.maxFiles) throw new PeerError(`at most ${HAND_LIMITS.maxFiles} files with one message`);
  if (files.reduce((sum, { size }) => sum + size, 0) > HAND_LIMITS.maxMessageBytes) {
    throw new PeerError(`the files of one message may be ${mib(HAND_LIMITS.maxMessageBytes)} together at most`);
  }
}

/** What another host says it has for us; only the numbers are taken at its word, and those are checked. */
function announced(descriptors) {
  if (!Array.isArray(descriptors)) throw new PeerError('invalid file list');
  const files = descriptors.map(each => {
    const { ref, name, size, sha256: digest } = each ?? {};
    if (!is(ref, REF) || !is(digest, SHA) || !Number.isSafeInteger(size) || size < 0 || size > HAND_LIMITS.maxFileBytes) {
      throw new PeerError('invalid file description');
    }
    const safe = safeName(name);
    return { ref, name: safe, mediaType: typeOf(safe), size, sha256: digest };
  });
  checkTotals(files);
  return files;
}

// O_NONBLOCK: opening a named pipe would otherwise wait for a writer. The path is a real one: a link there now is new.
const openFile = path => open(path, constants.O_RDONLY | constants.O_NONBLOCK | (constants.O_NOFOLLOW ?? 0));

async function windowOf(handle, size, index) {
  const bytes = Buffer.allocUnsafe(windowBytes(size, index));
  let filled = 0;
  while (filled < bytes.length) {
    const { bytesRead } = await handle.read(bytes, filled, bytes.length - filled, index * WINDOW + filled);
    if (bytesRead === 0) break;
    filled += bytesRead;
  }
  return bytes.subarray(0, filled);
}

async function* windowsIn(handle, size) {
  for (let index = 0; index < windowsOf(size); index++) yield await windowOf(handle, size, index);
}

export class PeerFiles {
  #node;
  #dataRoot;
  #root;
  #logger;
  #offers = new Map(); // ref -> { node, file, path, digests }
  #takes = new Set(); // { node, stop, temps, done }

  constructor({ node, dataRoot, logger }) {
    this.#node = node;
    this.#dataRoot = dataRoot;
    this.#root = join(dataRoot, 'handoff');
    this.#logger = logger;
  }

  // ── sending ────────────────────────────────────────────────────────────────

  /** Describe the files at `paths` as they are now, for the host `nodeId`, or for this one. All of them or none. */
  async offer(nodeId, paths, cwd) {
    if (!Array.isArray(paths) || paths.some(path => typeof path !== 'string' || !path)) throw new PeerError('files must be a list of paths');
    checkTotals(paths.map(() => ({ size: 0 }))); // before any of them is read
    const offers = [];
    for (const path of paths) {
      offers.push({ node: nodeId, ...await this.#measure(path, resolve(cwd ?? homedir(), path)) });
      checkTotals(offers.map(({ file }) => file));
    }
    for (const offer of offers) {
      this.#offers.set(offer.file.ref, offer);
      if (nodeId !== undefined) this.#publish(offer);
    }
    return offers.map(({ file }) => ({ ...file }));
  }

  async #measure(said, full) {
    const path = await realpath(full).catch(() => { throw new PeerError(`there is no file ${said}`); });
    if (hostOwned(this.#dataRoot, path)) throw new PeerError(`${said} belongs to the agent host and cannot be sent`);
    const handle = await openFile(path).catch(() => { throw new PeerError(`${said} cannot be read`); });
    try {
      const info = await handle.stat();
      if (!info.isFile()) throw new PeerError(`${said} is not a regular file`);
      if (info.size > HAND_LIMITS.maxFileBytes) throw new PeerError(`${said} is larger than ${mib(HAND_LIMITS.maxFileBytes)}`);
      const whole = createHash('sha256'), digests = [];
      let size = 0;
      for await (const bytes of windowsIn(handle, info.size)) {
        whole.update(bytes);
        digests.push(sha256(bytes));
        size += bytes.length;
      }
      const after = await handle.stat();
      if (size !== info.size || after.size !== info.size || after.mtimeMs !== info.mtimeMs) throw new PeerError(`${said} is being written`);
      const name = safeName(path.split(/[\\/]/).pop());
      return { path, digests, file: { ref: randomBytes(16).toString('hex'), name, mediaType: typeOf(name), size, sha256: whole.digest('hex') } };
    } finally {
      await handle.close();
    }
  }

  #feedOf({ node, file: { ref } }, index) {
    return `to/${node}/body/${ref}/${index}`;
  }

  #publish(offer) {
    for (let index = 0; index < offer.digests.length; index++) {
      const feed = this.#node.feed(this.#feedOf(offer, index));
      feed.onJoined = () => void this.#fill(offer, index, feed);
      // Same epoch: these bytes are pinned, so a reader that comes back goes on where it was.
      feed.onLeft = () => feed.restart(feed.epoch);
    }
  }

  async #fill(offer, index, feed) {
    if (feed.head > 0) return; // still held for another route
    const bytes = await this.#window(offer, index).catch(error => error);
    if (feed.readers.size === 0 || feed.head > 0) return; // it left meanwhile, or came back and was served
    if (bytes instanceof Error) {
      this.release(offer.file.ref);
      feed.restart(newId()); // a reader that came back halfway would not look at position 1
      feed.append({ failed: true });
      return;
    }
    for (let at = 0; at < bytes.length; at += PIECE) feed.append(bytes.toString('base64', at, at + PIECE));
  }

  /** A window of an offered file, as it was when it was measured. */
  async #window({ path, file, digests }, index) {
    const handle = await openFile(path);
    try {
      const bytes = await windowOf(handle, file.size, index);
      if (sha256(bytes) !== digests[index]) throw new PeerError(`${file.name} was changed after it was sent`);
      return bytes;
    } finally {
      await handle.close();
    }
  }

  /** The other host has checked and kept the file. Returns its description, or nothing if that is not what it was sent. */
  stored(nodeId, { stored, sha256: digest }) {
    const offer = this.#offers.get(stored);
    if (!offer || offer.node !== nodeId || offer.file.sha256 !== digest) return undefined;
    this.release(stored);
    return offer.file;
  }

  release(ref) {
    const offer = this.#offers.get(ref);
    if (!offer) return;
    this.#offers.delete(ref);
    if (offer.node !== undefined) for (let index = 0; index < offer.digests.length; index++) this.#node.feeds.delete(this.#feedOf(offer, index));
  }

  forget(nodeId) {
    for (const [ref, offer] of this.#offers) if (offer.node === nodeId) this.release(ref);
    for (const take of this.#takes) if (take.node === nodeId) take.stop.abort();
  }

  /** Resolves when nothing half done is left on disk. */
  async dispose() {
    for (const ref of this.#offers.keys()) this.release(ref);
    for (const take of this.#takes) take.stop.abort();
    await Promise.allSettled([...this.#takes].map(take => take.done));
  }

  // ── receiving ──────────────────────────────────────────────────────────────

  /** Get the files described, check them and keep them here. Adds the `path` of each; fails unless all are here. */
  take(nodeId, descriptors, signal) {
    const take = { node: nodeId, stop: new AbortController(), temps: [] };
    this.#takes.add(take);
    take.done = this.#take(take, descriptors, signal ? AbortSignal.any([signal, take.stop.signal]) : take.stop.signal)
      .finally(() => this.#takes.delete(take));
    return take.done;
  }

  async #take(take, descriptors, signal) {
    try {
      const files = announced(descriptors);
      const staged = [];
      for (const file of files) staged.push(await this.#kept(file) ? undefined : await this.#stage(take, file, signal));
      const kept = [];
      for (const [index, file] of files.entries()) kept.push({ ...file, path: await this.#keep(staged[index], file) });
      if (take.node === undefined) for (const { ref } of files) this.release(ref);
      void this.clean().catch(error => this.#logger?.warn?.(`handoff: ${error.message}`));
      return kept;
    } catch (error) {
      if (error instanceof PeerError) throw error;
      // This goes back to the other host: no paths of this one.
      this.#logger?.warn?.(`handoff: ${error.message}`);
      throw new PeerError(signal.aborted ? 'the file transfer was cancelled' : `the file could not be kept (${error.code ?? error.name})`);
    } finally {
      take.stop.abort();
      await Promise.all(take.temps.map(temp => rm(temp, { recursive: true, force: true })));
    }
  }

  /** The folder a file was written to, checked; nothing when it came by another delivery meanwhile. */
  async #stage(take, file, signal) {
    signal.throwIfAborted();
    const temp = join(this.#root, `${randomBytes(8).toString('hex')}.new`), hash = createHash('sha256');
    take.temps.push(temp);
    await mkdir(temp, { recursive: true, mode: 0o700 });
    const handle = await open(join(temp, file.name), 'wx', 0o600);
    try {
      for await (const bytes of take.node === undefined ? this.#here(file) : this.#there(take.node, file, signal)) {
        signal.throwIfAborted();
        hash.update(bytes);
        await handle.writeFile(bytes);
      }
    } catch (error) {
      // Once one delivery has it, the sender lets go of it under the other.
      if (!signal.aborted && await this.#kept(file)) return undefined;
      throw error;
    } finally {
      await handle.close();
    }
    if (hash.digest('hex') !== file.sha256) throw new PeerError(`${file.name} did not arrive as it was sent`);
    await writeFile(join(temp, ABOUT), JSON.stringify({ name: file.name, size: file.size, sha256: file.sha256 }), { mode: 0o600 });
    return temp;
  }

  /** Whole or not there: a folder with its description appears under its ref in one step. */
  async #keep(temp, file) {
    try {
      if (temp) await rename(temp, join(this.#root, file.ref));
    } catch (error) {
      if (!await this.#kept(file)) throw error;
    }
    return join(this.#root, file.ref, file.name);
  }

  /** Whether this very file is here already. Anything else under its ref stays as it is. */
  async #kept({ ref, name, sha256: digest }) {
    const about = await this.#about(ref);
    if (!about) return false;
    const bytes = about.name === name && await readFile(join(this.#root, ref, name)).catch(() => undefined);
    if (!bytes || sha256(bytes) !== digest) throw new PeerError(`another file was already received as ${ref}`);
    return true;
  }

  async* #here(file) {
    const offer = this.#offers.get(file.ref);
    if (!offer || offer.node !== undefined) throw new PeerError('this file is no longer offered');
    for (let index = 0; index < windowsOf(file.size); index++) yield await this.#window(offer, index);
  }

  async* #there(node, file, signal) {
    if (!this.#node.reaches(node)) throw new PeerError('the host holding the file is offline');
    const ahead = [], count = windowsOf(file.size);
    for (let index = 0, next = 0; index < count; index++) {
      for (; next < count && ahead.length < AHEAD; next++) {
        const window = this.#fetch(node, file, next, signal);
        window.catch(() => {}); // told when its turn comes
        ahead.push(window);
      }
      yield await ahead.shift();
    }
  }

  async #fetch(node, { ref, name, size }, index, signal) {
    signal.throwIfAborted();
    const expected = windowBytes(size, index), parts = [];
    let received = 0, sub, timer, cancel;
    try {
      return await new Promise((done, fail) => {
        const stop = why => fail(new PeerError(why));
        const waiting = () => { clearTimeout(timer); timer = setTimeout(() => stop(`${name} stopped arriving`), STALLED); };
        cancel = () => stop('the file transfer was cancelled');
        signal.addEventListener('abort', cancel, { once: true });
        waiting();
        sub = this.#node.subscribe(`${node}/to/${this.#node.id}/body/${ref}/${index}`, {}, (entries, { reset }) => {
          if (reset) { parts.length = 0; received = 0; }
          for (const [pos, part] of entries) {
            if (part?.failed) return stop(`${name} was changed or removed on the other host after it was sent`);
            // Nothing but the next piece of what was announced may pile up here.
            const bytes = typeof part === 'string' && part.length <= 2 * WINDOW ? Buffer.from(part, 'base64') : undefined;
            if (pos !== parts.length + 1 || !bytes?.length || bytes.toString('base64') !== part || (received += bytes.length) > expected) {
              return stop('the other host sent something else than the file it announced');
            }
            parts.push(bytes);
          }
          if (entries.length) waiting();
          if (received === expected) done(Buffer.concat(parts));
        }, { onGone: () => stop(`the other host no longer has ${name}`) });
      });
    } finally {
      clearTimeout(timer);
      signal.removeEventListener('abort', cancel);
      sub?.close();
    }
  }

  // ── what is kept here ──────────────────────────────────────────────────────

  /** What was noted of a received file. Agents can write here, so its name is checked like any other. */
  async #about(ref) {
    const about = await readFile(join(this.#root, ref, ABOUT), 'utf8').then(JSON.parse).catch(() => undefined);
    return about && safeName(about.name) === about.name ? about : undefined;
  }

  /** Up to `length` bytes of a received file, by its ref and nothing else. */
  async open(ref, { offset, length }) {
    if (!is(ref, REF)) throw new AgentError('bad-request', 'ref is not a file reference');
    const about = await this.#about(ref);
    if (!about) throw notHere();
    const path = join(this.#root, ref, about.name);
    // A link in the place of the file would lead anywhere.
    const [real, root] = await Promise.all([path, this.#root].map(each => realpath(each).catch(() => undefined)));
    if (!real || real !== join(root, ref, about.name)) throw notHere();
    const { info, data } = await readMade(real, { offset, length });
    return {
      name: about.name, mediaType: typeOf(about.name), size: info.size, mtimeMs: Math.trunc(info.mtimeMs),
      version: `${info.size}-${info.mtimeMs}`, offset, data: data.toString('base64'),
    };
  }

  /** What is older than 30 days goes, and what a stopped host left half done. */
  async clean() {
    const names = await readdir(this.#root).catch(error => {
      if (error.code === 'ENOENT') return [];
      throw error;
    });
    const busy = new Set([...this.#takes].flatMap(({ temps }) => temps));
    for (const name of names) {
      const folder = join(this.#root, name);
      if (busy.has(folder)) continue;
      const kept = name.endsWith('.new') ? undefined : await stat(join(folder, ABOUT)).catch(() => undefined);
      if (!kept || Date.now() - kept.mtimeMs > KEPT) await rm(folder, { recursive: true, force: true });
    }
  }
}
