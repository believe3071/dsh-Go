// The host keeps its own keys, tokens and records in its data folder. Paired devices reach files only
// through the features of this folder, and none of them may lead there.
import { lstatSync, readlinkSync, realpathSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, isAbsolute, join } from 'node:path';

const identity = path => {
  try { return statSync(path, { bigint: true }); } catch { return undefined; }
};

/**
 * The file or folder [path] leads to, or the nearest folder there is when it is still to be made. As the system opens it:
 * `..` after a linked folder leaves the folder it leads to, so nothing is tidied as text first.
 */
function landing(path) {
  for (let at = path; ;) {
    try { return realpathSync.native(at); } catch (error) {
      const link = error.code === 'ENOENT' && lstatSync(at, { throwIfNoEntry: false })?.isSymbolicLink();
      // Written through, a link to nothing makes what it names.
      const target = link && readlinkSync(at);
      const next = !link ? dirname(at) : isAbsolute(target) ? target : `${realpathSync.native(dirname(at))}/${target}`;
      if (next === at) return at;
      at = next;
    }
  }
}

/**
 * Whether [path] is the data folder or in it, or in that of this person's agent host, which a bridge in DSH runs beside.
 * By identity: a name has other spellings (case, links, UNC, 8.3).
 */
export function hostOwned(dataRoot, path) {
  const owned = [dataRoot, join(homedir(), '.dsh-go', 'agents')].map(identity).filter(Boolean);
  if (!owned.length) return false;
  for (let at = landing(path); ; at = dirname(at)) {
    const here = identity(at);
    if (here && owned.some(own => here.ino === own.ino && here.dev === own.dev)) return true;
    if (dirname(at) === at) return false;
  }
}
