// The host's end of the line to a DSH it runs over ACP; the other end is dsh-line-plugin.js, loaded into that process
// with --patch. A process finds the line by a private file named in its environment, removed once it is used; its
// connection is bound to the one session it was started for. Without a line a session is a plain ACP one.
import { AsyncLocalStorage } from 'node:async_hooks';
import { randomBytes } from 'node:crypto';
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { LINE_ENV, readFrames } from './dsh-line-wire.js';

const PLUGIN = fileURLToPath(new URL('./dsh-line-plugin.js', import.meta.url)).replaceAll('\\', '/');
const HELLO_MS = 5000;
const LOST_MS = 5000; // how long a broken line may take to come back before what it carried is given up
const REPLY_MS = 30_000;
const secret = () => randomBytes(32).toString('base64url');

/** The line of the launch under way, for the command line and environment of the ACP spec. */
export const launching = new AsyncLocalStorage();

class DshLine {
  running = false;
  reason;
  used = false; // the process has called
  #modes = [];
  #socket;
  #sessionId;
  #on;
  #waiting = new Set(); // ids of messages neither read nor dropped yet
  #replies = new Map(); // number -> { resolve, reject, again }; `again`: the frame, if it is sent again over a new connection
  #run; // which stretch of work `running` is about
  #n = 0;
  #lost;
  #over = false;

  constructor(file, patch, end) {
    this.file = file;
    this.args = ['--patch', patch];
    this.env = { [LINE_ENV]: file };
    this.release = end;
  }

  get modes() { return this.#socket && !this.#socket.destroyed ? this.#modes : []; }

  /** `on`: state(), took(id, text), dropped(id, reason, unknown). */
  bind(sessionId, on) {
    this.#sessionId = sessionId;
    this.#on = on;
    this.#send({ op: 'bind', sessionId });
  }

  adopt(socket, host) {
    this.#socket?.destroy();
    clearTimeout(this.#lost);
    this.#socket = socket;
    this.used = true;
    void rm(this.file, { force: true }).catch(() => {});
    this.#send({ host });
    if (this.#sessionId) this.#send({ op: 'bind', sessionId: this.#sessionId });
    for (const { again } of this.#replies.values()) if (again) this.#send(again);
    socket.on('close', () => {
      if (this.#socket !== socket) return;
      this.#socket = undefined;
      for (const { reject, again } of this.#replies.values()) if (!again || this.#over) reject(new Error('the line to DSH broke'));
      if (this.#over) return;
      this.#lost = setTimeout(() => {
        for (const id of [...this.#waiting]) this.#fate({ op: 'dropped', id }, 'the line to DSH broke', true);
        this.running = false;
        this.reason = { kind: 'error', message: 'the line to DSH broke' };
        this.#on?.state();
      }, LOST_MS).unref();
      this.#on?.state();
    });
  }

  receive(frame) {
    if (frame.reply) {
      const reply = this.#replies.get(frame.reply);
      if (frame.error) reply?.reject(Object.assign(new Error(frame.error), { refused: true })); else reply?.resolve();
      return;
    }
    if (frame.op !== 'state') return this.#fate(frame, 'it was stopped before it was read');
    if (frame.modes) this.#modes = frame.modes;
    for (const fate of frame.fates ?? []) this.#fate(fate, 'it was stopped before it was read');
    this.reason = frame.reason;
    // Its work ended and other work began while the line was down.
    if (this.running && frame.run !== this.#run) { this.running = false; this.#on?.state(); }
    this.#run = frame.run;
    this.running = frame.running;
    this.#on?.state();
  }

  #fate({ op, id, text }, reason, unknown) {
    if (!this.#waiting.delete(id)) return;
    if (op === 'took') this.#on.took(id, text); else this.#on.dropped(id, reason, unknown);
  }

  #send(frame) { this.#socket?.write(JSON.stringify(frame) + '\n'); }

  async #ask(frame) {
    const n = ++this.#n, reply = Promise.withResolvers();
    this.#replies.set(n, { ...reply, ...(frame.op === 'stop' ? { again: { ...frame, n } } : {}) });
    const timer = setTimeout(() => reply.reject(new Error('DSH did not answer')), REPLY_MS);
    this.#send({ ...frame, n });
    try { await reply.promise; } finally { clearTimeout(timer); this.#replies.delete(n); }
  }

  /** Throws when it is not known whether DSH has it. */
  async deliver(id, text, images, canSubmit, mode, fresh) {
    if (!this.modes.includes(mode)) return { accepted: false, reason: 'it can only queue' };
    // Without its pictures the words still name the files.
    if (images.length > 0) await this.#ask({ op: 'pictures', id, text, images }).catch(() => {});
    if (!this.#socket) return { accepted: false, reason: 'the line to DSH broke' };
    if (!canSubmit()) return { accepted: false, reason: 'it was taken back' };
    this.#waiting.add(id);
    try { await this.#ask({ op: mode, id, text, fresh }); }
    catch (error) {
      if (!this.#waiting.delete(id)) return { accepted: true };
      if (error.refused) return { accepted: false, reason: error.message };
      throw error;
    }
    return { accepted: true };
  }

  /** Resolves once `running` is not older than this call. */
  async sync() { if (this.#socket) await this.#ask({ op: 'sync' }); }

  cut() { this.#socket?.destroy(); }

  stop() { return this.#ask({ op: 'stop', run: this.#run }); }

  end() {
    this.#over = true;
    clearTimeout(this.#lost);
    this.#socket?.destroy();
    void rm(this.file, { force: true }).catch(() => {});
    this.release();
  }
}

export class DshLines {
  #dir;
  #host = secret();
  #lines = new Map(); // token -> line
  #sockets = new Set();
  #listening;
  #server = createServer(socket => this.#greet(socket));

  constructor(dataRoot) { this.#dir = join(dataRoot, 'dsh-line'); }

  async lend() {
    this.#listening ??= (async () => {
      await rm(this.#dir, { recursive: true, force: true });
      await mkdir(this.#dir, { recursive: true, mode: 0o700 });
      await writeFile(join(this.#dir, 'patch.yml'), JSON.stringify([{ insert: [{ id: 'dsh-go-line', name: PLUGIN }] }]) + '\n', { mode: 0o600 });
      return new Promise((resolve, reject) => this.#server.once('error', reject).listen(0, '127.0.0.1', () => resolve(this.#server.address().port)));
    })();
    const port = await this.#listening, token = secret(), file = join(this.#dir, `${randomBytes(8).toString('hex')}.json`);
    await writeFile(file, JSON.stringify({ port, token, host: this.#host }), { mode: 0o600, flag: 'wx' });
    const line = new DshLine(file, join(this.#dir, 'patch.yml'), () => this.#lines.delete(token));
    this.#lines.set(token, line);
    return line;
  }

  #greet(socket) {
    let line;
    this.#sockets.add(socket);
    const deadline = setTimeout(() => socket.destroy(), HELLO_MS).unref();
    socket.on('error', () => {}).on('close', () => { clearTimeout(deadline); this.#sockets.delete(socket); });
    readFrames(socket, frame => {
      if (line) return line.receive(frame);
      line = this.#lines.get(frame.token);
      if (!line) return socket.destroy();
      clearTimeout(deadline);
      line.adopt(socket, this.#host);
    });
  }

  async close() {
    if (!this.#listening) return;
    await this.#listening.catch(() => {});
    for (const line of [...this.#lines.values()]) line.end();
    for (const socket of this.#sockets) socket.destroy();
    await new Promise(resolve => { this.#server.close(resolve); });
  }
}
