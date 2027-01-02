// Finding out what an agent can be set up with when no conversation has told yet.
// Nothing here prompts a model or signs anybody in: a session is opened in a folder
// of its own, asked for its options and closed. Agents that save a session at once are
// kept from showing it: DSH saves it in a scratch folder, OpenCode is told to delete
// it, and the hub leaves sessions of this folder out of its lists.
import { execFile } from 'node:child_process';
import { realpathSync } from 'node:fs';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { AgentError } from './errors.js';
import { DEFAULT_MODE_OPTION, isBypassMode, SYNTHETIC_BYPASS_OPTION } from './session-modes.js';

const DISCOVERY_MS = 45_000;
// These tell the levels of the current model only. Trying each model is safe here:
// the choice dies with the session. Pi would make it the person's default.
const LEVELS_BY_SWITCHING = new Set(['acp:dsh', 'acp:opencode']);
// The vendored ACP client turns the protocol's auth error into this sentence (acp/text.ts).
const LOGIN = /requires authentication|要求先登录/;

const levelOf = ({ id, label, description }) => ({ id, label, ...(description === undefined ? {} : { description }) });
export const effortOf = effort => effort === undefined ? null : { current: effort.current() ?? null, levels: effort.levels().map(levelOf) };

/** A session's models, modes and levels, each null when it has no such control. `channelModels()`: the ids a channel names. */
export async function sessionMenu(capabilities, { refresh = false, channelModels }) {
  // Claude resolves CC Switch aliases and supported modes against the catalog
  // filled by list(). Read all three controls from that same catalog.
  const models = capabilities.models === undefined ? null : {
    options: await capabilities.models.list(refresh ? { refresh: true } : undefined).catch(() => {
      if (refresh) throw new AgentError('model-list-failed', 'could not refresh the available models');
      return [];
    }),
    current: capabilities.models.current().model,
  };
  const configured = channelModels();
  if (models && configured?.length) {
    const byId = new Map(models.options.map(row => [row.id, row]));
    models.options = configured.map(id => byId.get(id) ?? { id, label: id });
  }
  if (models && capabilities.effort?.forModel) {
    models.options = models.options.map(row => {
      const profile = capabilities.effort.forModel({ model: row.id });
      return profile ? { ...row, efforts: profile.levels.map(levelOf) } : row;
    });
  }
  let modes = null;
  if (capabilities.modes !== undefined) {
    const options = [...capabilities.modes.list()];
    if (capabilities.permissions !== undefined && !options.some(option => isBypassMode(option.id))) {
      options.push(SYNTHETIC_BYPASS_OPTION);
    }
    modes = { current: capabilities.modes.current(), options };
  } else if (capabilities.permissions !== undefined) {
    modes = { current: 'default', options: [DEFAULT_MODE_OPTION, SYNTHETIC_BYPASS_OPTION] };
  }
  return { models, modes, effort: effortOf(capabilities.effort) };
}

/** Ends after `ms` with the levels found so far: the list must not be lost over hundreds of models, or one that hangs. */
async function levelsBySwitching(capabilities, options, ms) {
  let over = false, timer;
  const each = async () => {
    for (const row of options) {
      const { kind } = await capabilities.models.set({ model: row.id });
      if (over) return;
      if (kind === 'switched') row.efforts = effortOf(capabilities.effort)?.levels ?? [];
    }
  };
  await Promise.race([each().catch(() => {}), new Promise(resolve => { timer = setTimeout(resolve, ms); })]);
  over = true;
  clearTimeout(timer);
}

export class ModelDiscovery {
  #dir;
  #timeoutMs;
  #tidied;
  #jobs = new Map(); // backend + route -> { menu, done }

  constructor(dataRoot, timeoutMs = DISCOVERY_MS) {
    this.#dir = join(dataRoot, 'menu-probe');
    this.#timeoutMs = timeoutMs;
  }

  get pending() { return [...this.#jobs.values()].map(job => job.done); }

  /** Removes what a host that was killed while asking left behind. Once: later folders are in use. */
  tidy() {
    return this.#tidied ??= rm(this.#dir, { recursive: true, force: true }).catch(() => {});
  }

  /** Whether a live session tells less than asking does. */
  knowsMore(backendId) { return LEVELS_BY_SWITCHING.has(backendId); }

  /** Catalog rows without the sessions opened here. */
  hide(rows) {
    const own = [this.#dir];
    try { own.push(realpathSync(this.#dir)); } catch { /* Nobody was asked yet. */ }
    return rows.filter(row => !own.includes(row.cwd));
  }

  /** One stable error code for every way `work` can go wrong. */
  async within(backendId, work) {
    let timer;
    try {
      return await Promise.race([work, new Promise((_, reject) => {
        timer = setTimeout(() => reject(new AgentError('model-list-timeout', `${backendId} did not list its models in time`)), this.#timeoutMs);
      })]);
    } catch (error) {
      if (error instanceof AgentError) throw error;
      if (LOGIN.test(error.message)) throw new AgentError('login-required', `${backendId} is not signed in on this host`);
      throw new AgentError('model-list-failed', `${backendId} did not list its models`);
    } finally { clearTimeout(timer); }
  }

  /**
   * Everybody asking about the same route shares one session, until it is closed again: an
   * agent that hangs is not started on top of itself.
   * `open(cwd, scratch)` -> { session, channelModels, cleanup }; `cleanup(sessionId)` runs after
   * closing, and then the folder `scratch` of this job alone is removed.
   */
  ask(backendId, route, open) {
    const key = `${backendId}\0${route}`;
    if (this.#jobs.has(key)) return this.#jobs.get(key).menu;
    const started = Date.now();
    const scratch = this.tidy().then(() => mkdir(this.#dir, { recursive: true, mode: 0o700 })).then(() => mkdtemp(join(this.#dir, 'job-')));
    const opening = scratch.then(dir => open(this.#dir, dir));
    const menu = this.within(backendId, opening.then(async ({ session: { capabilities }, channelModels }) => {
      const read = await sessionMenu(capabilities, { refresh: true, channelModels: () => channelModels });
      if (read.models && LEVELS_BY_SWITCHING.has(backendId)) {
        const left = started + this.#timeoutMs * 0.8 - Date.now();
        await levelsBySwitching(capabilities, read.models.options, Math.min(this.#timeoutMs / 4, left));
      }
      return read;
    }));
    const done = menu.catch(() => {}).then(() => opening).then(async ({ session, cleanup }) => {
      const { sessionId } = session.ref;
      await session.dispose();
      await cleanup?.(sessionId);
    }).catch(() => {}).then(() => scratch)
      .then(dir => rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }))
      .catch(() => {}).finally(() => this.#jobs.delete(key));
    this.#jobs.set(key, { menu, done });
    return menu;
  }

}

/** DSH's ACP profile with its sessions saved in `dir`. */
export async function dshScratch(spec, dir) {
  const patch = join(dir, 'dsh.yml');
  await writeFile(patch, JSON.stringify([
    { id: 'session-persistence-jsonl', config: { root: join(dir, 'sessions') } },
    // It would keep a record of this session among the person's own.
    { id: 'session-projection-cache', disabled: true },
  ]) + '\n', { mode: 0o600 });
  return { ...spec, args: [...spec.args, '--patch', patch] };
}

/** OpenCode offers this on its command line only, not over ACP. */
export function deleteOpenCodeSession({ spawnCommand }, command, { cwd, env }, sessionId) {
  const { file, args, verbatim } = spawnCommand(command, ['session', 'delete', sessionId]);
  return promisify(execFile)(file, args, { cwd, env, timeout: 15_000, windowsHide: true, windowsVerbatimArguments: verbatim });
}
