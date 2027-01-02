// What may go along with a message from one agent to another: the person's own words, how far
// it may go, a way back to the conversation, files. The host that shows a message writes the
// block about it, so an agent cannot claim any of this by writing it in its text.
import { PeerError } from './peers.js';

const ALLOWED = {
  look: 'look (read only; change nothing)',
  change: 'change (may change files; do not commit, merge or publish)',
  publish: 'publish (may also commit, merge or publish)',
};
const STEPS = Object.keys(ALLOWED);
const MAX_QUOTE = 4_000;
const SHARE = /^share\/([\w-]+)(?:@([^@/\s]+))?$/;

const folded = text => text.replace(/\s+/g, ' ').trim();
// JSON leaves these as they are, and some readers take them for the end of the line.
const quoted = text => JSON.stringify(text).replace(/[\x7f-\x9f\u2028\u2029]/g, char => `\\u${char.charCodeAt(0).toString(16).padStart(4, '0')}`);

/** Text that is not this host's own, so that nothing in it reads as the block below. */
export const plain = text => String(text).replace(/^([^\S\r\n\u2028\u2029]*With it):(?=[^\S\r\n\u2028\u2029]*$)/gm, '$1 :');

/** The block after a message, with the empty line before it; nothing when nothing came along. */
export function withBlock({ quote, allow, share, files = [] } = {}) {
  const lines = [
    ...(quote ? [`- The person's own words: ${quoted(quote)}`] : []),
    ...(allow ? [`- Allowed: ${ALLOWED[allow]}`] : []),
    ...(share ? [`- Conversation: read(from: "${share}") shows what is said there`] : []),
    ...files.map(({ name, mediaType, size, sha256, path }) => `- File: ${name} (${mediaType}, ${size} bytes, sha256 ${sha256}): ${quoted(path)}`),
  ];
  return lines.length > 0 ? `\n\nWith it:\n${lines.join('\n')}` : '';
}

/** What `send` was told to take along, without what was left empty. */
export function extraOf({ quote, allow, share, files }) {
  if (share != null && typeof share !== 'boolean') throw new PeerError('share is true or false');
  return { ...(quote ? { quote } : {}), ...(allow ? { allow } : {}), ...(share ? { share } : {}), ...(files?.length !== 0 && files ? { files } : {}) };
}

const ownAllow = ctx => ctx?.with?.allow ?? ctx?.root?.with?.allow;

/** Whether what may go as far as `limit` may go as far as `allow` allows, or less. */
export const within = (limit, allow) => !allow || STEPS.indexOf(limit ?? 'publish') <= STEPS.indexOf(allow);

/**
 * How far what an agent is at may go; undefined when nobody said. An ask that came into a running
 * turn goes no further than that turn and whatever else is open in it: one agent does both, and
 * nobody can tell which of them it passes something on for.
 */
export const allowOf = ctx => [ctx, ...ctx?.within ? [ctx.within.ctx, ...ctx.within.held.filter(ask => ask.state === 'open')] : []]
  .map(ownAllow).reduce((least, allow) => (within(least, allow) ? least : allow), undefined);

/** `allow` for what an agent passes on while at `ctx`: as far as it may go itself, or less. */
export function narrowed(allow, ctx) {
  const most = allowOf(ctx);
  if (allow === undefined) return most;
  if (!STEPS.includes(allow)) throw new PeerError(`allow is one of ${STEPS.join(', ')}`);
  if (most && STEPS.indexOf(allow) > STEPS.indexOf(most)) throw new PeerError(`you were asked to go as far as "${most}"; you cannot allow "${allow}"`);
  return allow;
}

/** The person's words as they may be passed on: from `said`, what they wrote here, or as the ask at hand brought them. */
export function checkedQuote(quote, said, ctx) {
  if (typeof quote !== 'string' || !folded(quote)) throw new PeerError('quote is empty');
  if (quote.length > MAX_QUOTE) throw new PeerError(`quote is longer than ${MAX_QUOTE} characters; quote the part that matters`);
  const words = folded(quote), passed = ctx.with?.quote;
  if (passed && folded(passed) === words) return passed;
  if (said.some(({ own, text }) => own && folded(text).includes(words))) return quote;
  throw new PeerError('quote is not what the person wrote in this conversation, as far as this host can tell (it cannot for messages from before the conversation was reopened, or from other agents). Copy their words exactly, or say it in message without quote');
}

/** The words somebody is interrupted on: all of one message the person wrote here, so none is taken out of its sentence. */
export function wholeQuote(quote, said) {
  if (typeof quote !== 'string' || !folded(quote)) throw new PeerError('interrupt needs quote: the whole message in which the person asks for it, copied exactly. Without one, leave out mode: a busy agent still sees this at its next step');
  if (quote.length > MAX_QUOTE) throw new PeerError(`quote is longer than ${MAX_QUOTE} characters, which is too long to interrupt on`);
  const words = folded(quote);
  if (!said.some(({ own, text }) => own && folded(text) === words)) throw new PeerError('quote is not the whole of a message the person wrote in this conversation, so nobody is interrupted on it. Without mode a busy agent still sees this at its next step');
  return quote;
}

/** What another host says goes along, as far as it makes sense. Nothing is left out quietly. */
export function arrivedWith({ quote, allow, share, files }, host) {
  if ((quote !== undefined && (typeof quote !== 'string' || !quote || quote.length > MAX_QUOTE))
    || (allow !== undefined && !STEPS.includes(allow))
    // A conversation is only ever shared by the host that holds it.
    || (share !== undefined && shareOf(share)?.host !== host)
    || (files !== undefined && !Array.isArray(files))) {
    throw new PeerError('what came with the message is not understood here');
  }
  return { ...(quote ? { quote } : {}), ...(allow ? { allow } : {}), ...(share ? { share } : {}), ...(files?.length ? { files } : {}) };
}

/** `{id, host}` of a shared conversation's address; undefined when it is none. */
export function shareOf(address) {
  const [, id, host] = (typeof address === 'string' && SHARE.exec(address)) || [];
  return id && { id, host };
}
