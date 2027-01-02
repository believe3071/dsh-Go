// Conversations of this host another agent may read back: each is for one session here or for
// one other host, for a week, and is kept over a restart. Whoever holds the conversation checks.
import { mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { newId } from '../hive/feed.js';
import { PeerError } from './peers.js';

const LASTS = 7 * 24 * 60 * 60_000;
const WHY = {
  'not-shared': 'is not shared with you: it was stopped, ran out, or is for somebody else. Ask for what you need instead',
  gone: 'cannot be read on its host: the conversation is gone, or the program it runs in is closed',
  'no-message': 'has no such message',
};

/** Only the code goes to another host. It does not tell a share that ended from one that never was. */
export const shareError = (code, address) => Object.assign(new PeerError(`${address} ${Object.hasOwn(WHY, code) ? WHY[code] : WHY.gone}`), { code });

export class PeerShares {
  #file;
  #all; // a promise of id -> { session, since, host | to, until }
  #writing = Promise.resolve();

  constructor(dataRoot) {
    this.#file = join(dataRoot, 'hive', 'shares.json');
  }

  #read() {
    return this.#all ??= readFile(this.#file, 'utf8').then(text => new Map(Object.entries(JSON.parse(text)))).catch(() => new Map());
  }

  #change(edit) {
    const op = this.#writing.then(async () => {
      const all = new Map([...await this.#read()].filter(([, { until }]) => until > Date.now()));
      const result = edit(all);
      await mkdir(dirname(this.#file), { recursive: true, mode: 0o700 });
      await writeFile(`${this.#file}.new`, JSON.stringify(Object.fromEntries(all)), { mode: 0o600 });
      await rename(`${this.#file}.new`, this.#file);
      this.#all = Promise.resolve(all);
      return result;
    });
    this.#writing = op.catch(() => {});
    return op;
  }

  get pending() {
    return this.#writing;
  }

  /** Let the session `to` here, or the agents of `host`, read `session`; the share's id. `since` is the first message it could be read from then. */
  grant(session, { host, to, since }) {
    const id = newId();
    return this.#change(all => { all.set(id, { session, since, host, to, until: Date.now() + LASTS }); return id; });
  }

  /** `{session, since}` shared as `id` with whoever asks: `{host}`, as the link tells it, or `{to}`, a session here. */
  async find(id, { host, to }) {
    await this.#writing;
    const share = (await this.#read()).get(id);
    if (!share || share.until <= Date.now() || share.host !== host || share.to !== to) throw shareError('not-shared', `share/${id}`);
    return share;
  }

  /** Whether there was one to stop. */
  stop(id) {
    return this.#change(all => all.delete(id));
  }
}
