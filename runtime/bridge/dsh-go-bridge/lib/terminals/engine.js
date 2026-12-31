import { createRequire } from 'node:module';
import { dirname, isAbsolute, join } from 'node:path';
import { pathToFileURL } from 'node:url';

const PACKAGE = '@deepseek-ai/dsh-api-terminal-controller';

// The package exports BrowserTerminal and friends only as ./src/*.ts, which uses
// parameter properties that Node 26 strip-only TypeScript cannot compile. The
// package also ships the same helpers compiled to lib/types/*.js ESM; loading them
// directly needs no load hooks and works on both Node 24 and 26.
async function load(anchor) {
  const require = createRequire(anchor);
  const root = dirname(require.resolve(`${PACKAGE}/package.json`));
  const url = name => pathToFileURL(join(root, 'lib/types', name)).href;
  const [{ BrowserTerminal }, { TerminalRetention }, { resolveShell, discoverShells }] = await Promise.all(
    ['terminal.js', 'retention.js', 'shells.js'].map(name => import(url(name))));
  return { BrowserTerminal, TerminalRetention, resolveShell, discoverShells };
}

/** The terminal helpers of the running engine, or undefined when they cannot be loaded. */
export async function loadTerminalEngine(anchor) {
  if (typeof anchor !== 'string' || !isAbsolute(anchor)) return;
  try {
    const engine = await load(anchor);
    if (Object.values(engine).every(value => typeof value === 'function')) return engine;
  } catch {}
}
