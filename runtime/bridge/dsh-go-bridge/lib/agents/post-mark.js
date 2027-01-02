// Whether a session had a message that was handed to it just before this host went away: its own
// record tells. Only digests are kept for that, not the words.
import { createHash } from 'node:crypto';

const LOOK_MS = 10_000, HEAD = 200;
/** When a delivery was made, from its id (peers.js). */
const madeAt = id => { const [, time] = /^peer-\d+-([0-9a-z]+)$/.exec(id) ?? []; return time && parseInt(time, 36); };
const folded = text => String(text).replace(/\s+/g, ' ').trim();
const digest = text => createHash('sha256').update(text).digest('base64url');

export function markOf({ id, text }) {
  const all = folded(text);
  return { id, all: digest(all), head: digest(all.slice(0, HEAD)) };
}

/** `yes`, `no`, or undefined when its record does not say. `read` gives the messages of the session, if it can. */
export async function had(read, mark) {
  let timer;
  const said = await Promise.race([
    Promise.resolve().then(read).catch(() => undefined),
    new Promise(resolve => { timer = setTimeout(resolve, LOOK_MS); timer.unref?.(); }),
  ]);
  clearTimeout(timer);
  // Some agents give an empty record for a conversation they cannot replay.
  if (!said?.length) return undefined;
  const texts = said.filter(({ who }) => who !== 'said').map(({ id, text }) => ({ id, text: folded(text) }));
  // The same words known to be older are those of an earlier message.
  if (texts.some(({ id, text }) => id === mark.id || (digest(text) === mark.all && !(madeAt(id) < madeAt(mark.id))))) return 'yes';
  // Not every agent can replay all of it: only something known to be older shows that it goes back that far.
  if (!texts.some(({ id }) => madeAt(id) < madeAt(mark.id))) return undefined;
  // It may be shown cut, or be another that begins alike.
  return texts.some(({ text }) => digest(text.slice(0, HEAD)) === mark.head) ? undefined : 'no';
}
