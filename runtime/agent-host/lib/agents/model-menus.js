// Only option lists cross devices. Current selections, commands, permissions,
// prompts and account details belong to the individual session.
import { randomUUID } from 'node:crypto';
import { mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

function options(rows, models = false) {
  if (!Array.isArray(rows)) return [];
  return rows.filter(row => typeof row?.id === 'string' && row.id).map(row => {
    const option = { id: row.id };
    for (const key of ['label', 'description', 'group', 'groupName']) {
      if (typeof row[key] === 'string') option[key] = row[key];
    }
    if (models && Array.isArray(row.efforts)) option.efforts = options(row.efforts);
    return option;
  });
}

export function choices(caps) {
  return {
    models: { options: options(caps?.models?.options, true) },
    modes: { options: options(caps?.modes?.options) },
    effort: { levels: options(caps?.effort?.levels) },
  };
}

export class ModelMenus {
  #file;
  #rows;
  #pending = Promise.resolve();

  constructor(root) { this.#file = join(root, 'agent-menus.json'); }
  get pending() { return this.#pending; }

  #read() {
    return this.#rows ??= readFile(this.#file, 'utf8')
      .then(text => new Map(Object.entries(JSON.parse(text))))
      .catch(() => new Map());
  }

  async get(backend, route) {
    await this.#pending;
    const entry = (await this.#read()).get(backend);
    return entry?.route === route ? choices(entry) : {};
  }

  /**
   * The menu of the account in use, if known. `asked`: the agent was asked for it
   * (model-discovery.js), it was not overheard in a chat.
   */
  async known(backend, route) {
    await this.#pending;
    const entry = (await this.#read()).get(backend);
    return entry?.route === route && !entry.expired ? { asked: entry.asked === true, menu: choices(entry) } : undefined;
  }

  /** The account or key changed. Kept on disk, as a restart does not make the old list right again. */
  expire(backend) {
    this.#change(rows => {
      if (rows.has(backend)) rows.set(backend, { ...rows.get(backend), asked: false, expired: true });
    });
  }

  keep(backend, route, caps, asked = false) {
    const menu = { route, asked, ...choices(caps) };
    // A transient model-list error yields no options. Keep the last useful
    // menu until a successful discovery can replace it.
    if (!asked && !menu.models.options.length && !menu.effort.levels.length && !menu.modes.options.length) return;
    this.#change(rows => {
      const previous = rows.get(backend);
      if (!asked && previous?.route === route) {
        if (!menu.models.options.length && previous.models?.options?.length) return;
        // A chat may know the levels of its current model only. Keep those asked for the others.
        menu.asked = previous.asked === true;
        const levels = new Map(previous.models?.options?.map(row => [row.id, row.efforts]));
        if (menu.asked) for (const row of menu.models.options) row.efforts ??= levels.get(row.id);
      }
      rows.set(backend, menu);
    });
  }

  #change(run) {
    this.#pending = this.#pending.then(async () => {
      const rows = await this.#read(), before = JSON.stringify([...rows]);
      run(rows);
      if (JSON.stringify([...rows]) === before) return;
      await mkdir(dirname(this.#file), { recursive: true });
      const temporary = this.#file + '.' + randomUUID() + '.tmp';
      try {
        await writeFile(temporary, JSON.stringify(Object.fromEntries(rows)), { mode: 0o600 });
        await rename(temporary, this.#file);
      } finally {
        await rm(temporary, { force: true });
      }
    }).catch(() => {}); // A read-only profile must not block a live chat.
  }
}
