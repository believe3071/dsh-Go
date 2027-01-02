// Small values by key, kept in one file that is only ever added to: the last line of a key counts.
// A line is one `{k, v}`, or a list of them that count together or not at all.
// Written at once rather than soon, so that what is sent afterwards is known to be kept, or known not to be.
import { closeSync, fstatSync, ftruncateSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';

const SMALL = 1024 * 1024;
const lineOf = (k, v) => `${JSON.stringify({ k, v })}\n`;

export class PostFile {
  #file;
  #logger;
  #lines = new Map(); // key -> its line, as long as it is held
  #held = 0; // characters in them
  #size = 0; // characters in the file
  #behind = new Map(); // key that could not be written -> whether the file has an older value of it
  #torn = false; // the file may end in half a line: the next one must not be added to it
  #shut = false; // what is there is not to be written over
  #failing = false;
  values = new Map();

  constructor(file, logger) {
    this.#file = file;
    this.#logger = logger;
    let text = '';
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      text = readFileSync(file, 'utf8');
    } catch (error) {
      // What is there may still be good.
      if (error.code !== 'ENOENT') { this.#shut = true; this.#warn(error); }
    }
    const lines = text.split('\n');
    // The host was cut off in the last one: what it was about was not sent yet.
    this.#torn = Boolean(lines.pop());
    let bad = 0;
    for (const line of lines) {
      try { for (const { k, v } of [JSON.parse(line)].flat()) this.#hold(k, v, lineOf(k, v)); } catch { bad += 1; }
    }
    if (bad > 0) logger?.warn?.(`post: ${bad} damaged lines were left out`);
    this.#size = text.length;
    this.tidy();
  }

  #warn(error) {
    if (!this.#failing) this.#logger?.warn?.(`post: messages are not kept over a restart (${error.message})`);
    this.#failing = true;
  }

  #hold(key, value, line) {
    this.#held -= this.#lines.get(key)?.length ?? 0;
    if (value === undefined) { this.#lines.delete(key); this.values.delete(key); return; }
    this.#lines.set(key, line);
    this.values.set(key, value);
    this.#held += line.length;
  }

  /** `undefined` lets go of it. False when it is not on disk: it is known in this run all the same. */
  set(key, value) {
    return this.setAll([[key, value]]);
  }

  /** Several at once: also a host that goes away meanwhile leaves all of them or none. */
  setAll(entries) {
    const lines = [], changed = [];
    for (const [key, value] of entries) {
      const held = this.#lines.has(key), behind = this.#behind.get(key);
      const onDisk = behind ?? held;
      if (value === undefined && !onDisk) {
        this.#hold(key);
        this.#behind.delete(key);
        continue;
      }
      const line = lineOf(key, value);
      this.#hold(key, value, line);
      this.#behind.set(key, onDisk);
      lines.push(line);
      changed.push(key);
    }
    if (lines.length === 0) return true;
    if (this.#shut) return false;
    // Behind with anything else, or in the middle of a line: only all of it makes the file whole again.
    if (this.#torn || this.#behind.size > new Set(changed).size) return this.#rewrite();
    const text = lines.length === 1 ? lines[0] : `[${lines.map(line => line.trimEnd()).join(',')}]\n`;
    if (!this.#append(text)) {
      // Nobody can tell what is there now.
      if (this.#torn) for (const key of changed) this.#behind.set(key, true);
      return false;
    }
    this.#failing = false;
    this.#behind.clear();
    this.#size += text.length;
    if (this.#size > SMALL && this.#size > 2 * this.#held) this.#rewrite();
    return true;
  }

  /** All of it or nothing; `#torn` when not even that is sure. */
  #append(text) {
    let fd, size;
    try {
      fd = openSync(this.#file, 'a', 0o600);
      ({ size } = fstatSync(fd));
      writeFileSync(fd, text);
      return true;
    } catch (error) {
      this.#warn(error);
      if (size !== undefined) try { ftruncateSync(fd, size); } catch { this.#torn = true; }
      return false;
    } finally { if (fd !== undefined) closeSync(fd); }
  }

  /** Whether the file says what is known here of this key. */
  written(key) {
    return !this.#shut && !this.#behind.has(key);
  }

  /** Whether the file says something else of this key, which would count after a restart. */
  stale(key) {
    return this.#behind.get(key) === true;
  }

  /** Whether all of it is on disk, and the last thing could be written. */
  get kept() {
    return !this.#shut && !this.#failing && this.#behind.size === 0;
  }

  /** What is said while the host closes its sessions is not what became of it. */
  close() {
    this.tidy();
    this.#shut = true;
  }

  /** Words that were let go of are not left lying in the file, and what could not be written is tried again. */
  tidy() {
    if (!this.#shut && (this.#failing || this.#torn || this.#behind.size > 0 || this.#size > this.#held)) this.#rewrite();
  }

  #rewrite() {
    try {
      writeFileSync(`${this.#file}.new`, [...this.#lines.values()].join(''), { mode: 0o600 });
      renameSync(`${this.#file}.new`, this.#file);
    } catch (error) {
      // On a full disk the half of it would only be in the way.
      try { rmSync(`${this.#file}.new`, { force: true }); } catch { /* it is not ours */ }
      this.#warn(error);
      return false;
    }
    this.#size = this.#held;
    this.#torn = this.#failing = false;
    this.#behind.clear();
    return true;
  }
}
