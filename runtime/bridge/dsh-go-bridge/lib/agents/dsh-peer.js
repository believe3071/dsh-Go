// DSH sessions as peers (peers.js): other agents can ask them, and they get the same
// tools, registered in each session as it is created. A session that is a subagent's,
// or the companion's, is left out.
import { aboutOf, Asks } from './asks.js';
import { admitted, interrupt, interrupted, MODES, steer, steerable, stopping, takeBack, watchInbox } from './dsh-steer.js';
import { PEER_TOOLS } from './peer-tools.js';
import { DEFAULT_MODE_OPTION, isBypassMode, SYNTHETIC_BYPASS_OPTION } from './session-modes.js';

const CALLS = 8;
const PROVIDER_MS = 10_000;
/** One provider that does not answer must not cost the others their models. */
const soon = promise => {
  let timer;
  return Promise.race([promise, new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('the provider did not answer in time')), PROVIDER_MS);
  })]).finally(() => clearTimeout(timer));
};
// Ids of input that DSH keeps as the person's, though an agent wrote it: the hive's own, and ask_dsh's (dsh-ask.js).
const AGENTS = /^(?:peer-|agent-ask-)/;
const textOf = content => (Array.isArray(content) ? content : []).filter(part => part.type === 'text').map(part => part.text).join('');

/** `getPeers` may open the hub; `wanted()` says whether there is anybody else to talk to. */
export function mountDshPeer(ctx, { getPeers, wanted, skips = () => false, peerDefaults, agentId = 'dsh' }) {
  const PREFIX = agentId + '/';
  const label = agentId === 'dsh-desktop' ? 'DSH Desktop' : 'DSH';
  const keyOf = session => PREFIX + session.id;
  let peers, numbered = 0;
  const asked = new Map(); // session key -> what it waits for the person to decide (asks.js)
  const held = new Map(); // ask id -> { key, kind, settle }
  const calls = new Map(); // session key -> call id -> what that call is about, for what a permission is about
  const running = new Map(); // session key -> call id -> the tool that runs, and since when
  const modes = new Map(); // session key -> permission mode
  const desiredModels = new Map(); // session key -> pending model override for cold/lazy sessions
  const desiredEfforts = new Map(); // session key -> pending effort override (string | null) for cold/lazy sessions
  const modeOf = key => modes.get(key) ?? 'default';
  const defaultsOf = () => (typeof peerDefaults === 'function' ? peerDefaults() : peerDefaults);
  const asksOf = key => asked.get(key) ?? asked.set(key, new Asks(() => peers?.asking())).get(key);
  const agents = () => ctx.get('agents'), controller = () => ctx.get('sessionController');
  const liveAgent = key => agents()?.get(key.slice(PREFIX.length));
  const belongs = agent => agent.session.header.origin !== 'subagent' && !skips(agent);

  // Conversations that were peers in this run and are closed now: only these may be opened again by
  // address. Any other on disk is the person's own, which no agent may open by naming it.
  const left = new Set();
  // Its preset may be what is not found: the conversation is still there then.
  const missing = found => !found?.agent && !found?.session && (!found?.error
    || (found.error.code === undefined ? /not[-_ ]?found/i.test(String(found.error.message ?? '')) : /^(?:session\/)?not[-_]found$/i.test(found.error.code)));

  const ensureAgent = async key => {
    const existing = liveAgent(key);
    if (existing) return existing;
    if (typeof controller()?.resolveAgent === 'function') {
      const found = await controller().resolveAgent(key.slice(PREFIX.length)).catch(() => undefined);
      if (found?.agent) return found.agent;
    }
    return liveAgent(key);
  };

  const defaultSelection = () => {
    try { return ctx.get('agentDefaultModel')?.currentSelection?.(); }
    catch { return undefined; }
  };
  const currentSelectionOf = agent => agent?.model?.current?.() ?? defaultSelection();

  const resolveProvider = async (agent, modelId) => {
    const llm = ctx.get('llm') ?? (agent?.loopCtx ?? agent?.ctx)?.get?.('llm');
    const currentProvider = currentSelectionOf(agent)?.provider;
    const hasModel = async provider => {
      if (!provider || typeof llm?.listModels !== 'function') return false;
      try {
        const list = await llm.listModels(provider);
        return Array.isArray(list) && list.some(item => (typeof item === 'string' ? item : item?.id) === modelId);
      } catch {
        return false;
      }
    };
    if (currentProvider && await hasModel(currentProvider)) return currentProvider;
    if (typeof llm?.listProviders === 'function' && typeof llm?.listModels === 'function') {
      const providers = await Promise.resolve(llm.listProviders()).catch(() => []);
      for (const entry of providers ?? []) {
        const id = typeof entry === 'string' ? entry : entry?.id;
        if (!id || id === currentProvider) continue;
        if (await hasModel(id)) return id;
      }
    }
    return currentProvider;
  };

  /** What a member can be set up with, from DSH's own model registry: no session, no request to a model. */
  const menu = async () => {
    const llm = ctx.get('llm');
    if (!llm) return undefined;
    const providers = await Promise.allSettled(llm.listProviders().map(async provider =>
      Promise.all((await soon(llm.listModels(provider.id))).map(async model => {
        const info = await soon(llm.resolveModelInfo(provider.id, model.id)).catch(() => undefined);
        return {
          id: `${provider.id}/${model.id}`, label: model.name, description: model.description, group: provider.id, groupName: provider.name,
          ...(info ? { efforts: (info.reasoning?.efforts ?? []).map(({ id, name, description }) => ({ id, label: name, description })) } : {}),
        };
      }))));
    const options = providers.flatMap(({ value }) => value ?? []), failed = providers.find(({ reason }) => reason);
    if (!options.length && failed) throw failed.reason;
    return { models: { options }, modes: { options: [DEFAULT_MODE_OPTION, SYNTHETIC_BYPASS_OPTION] } };
  };

  const parseModel = async (agent, spec) => {
    const raw = typeof spec === 'string' ? spec.trim() : '';
    if (!raw) throw new Error('model is required');
    const slash = raw.indexOf('/');
    if (slash >= 0) {
      const provider = raw.slice(0, slash).trim();
      const model = raw.slice(slash + 1).trim();
      if (!provider || !model) throw new Error(`invalid DSH model "${spec}"`);
      return { provider, model };
    }
    const provider = await resolveProvider(agent, raw);
    if (!provider) throw new Error(`cannot resolve provider for DSH model "${raw}"`);
    return { provider, model: raw };
  };

  const applySelection = async (key, { model, effort } = {}, { agent } = {}) => {
    const hasModel = model !== undefined;
    const hasEffort = effort !== undefined;
    if (!hasModel && !hasEffort) return;
    const cleanModel = hasModel && typeof model === 'string' ? model.trim() : undefined;
    if (hasModel && !cleanModel) throw new Error('model is required');
    const cleanEffort = hasEffort ? (typeof effort === 'string' && effort.trim() ? effort.trim() : null) : undefined;
    const target = agent ?? await ensureAgent(key);
    if (!target || typeof target.model?.select !== 'function') {
      if (cleanModel) desiredModels.set(key, cleanModel);
      if (hasEffort) desiredEfforts.set(key, cleanEffort);
      return;
    }
    const cur = currentSelectionOf(target);
    let provider, modelId;
    if (cleanModel) {
      ({ provider, model: modelId } = await parseModel(target, cleanModel));
    } else if (cur?.provider && cur?.model) {
      provider = cur.provider;
      modelId = cur.model;
    } else if (desiredModels.has(key)) {
      ({ provider, model: modelId } = await parseModel(target, desiredModels.get(key)));
    } else {
      throw new Error('no model is selected for this DSH session');
    }
    // Re-read current selection after async model resolution so a concurrent setEffort is not overwritten.
    const latest = target.model.current?.() ?? cur;
    const nextEffort = hasEffort
      ? (cleanEffort ?? undefined)
      : (desiredEfforts.has(key) ? (desiredEfforts.get(key) ?? undefined) : latest?.reasoningEffort);
    await Promise.resolve(target.model.select({
      provider,
      model: modelId,
      ...(nextEffort ? { reasoningEffort: nextEffort } : {}),
    }));
    if (typeof target.model.current === 'function') {
      desiredModels.delete(key);
      desiredEfforts.delete(key);
    } else {
      if (cleanModel) desiredModels.set(key, `${provider}/${modelId}`);
      if (hasEffort) desiredEfforts.set(key, cleanEffort);
    }
    peers?.asking();
  };

  // A DSH-only Host still has room members. An inbox or a visible session
  // alone is not a room binding; these temporary tools follow a single turn.
  const equipped = new WeakMap();
  const typed = new WeakMap(); // session -> seqs of what the person wrote to it in this run; what is on disk does not tell
  const spoken = session => event => {
    if (event.type === 'user/message' && event.data.source?.kind === 'user') {
      return [{ id: String(event.seq), who: 'asked', text: textOf(event.data.content), ...(session && typed.get(session)?.has(event.seq) ? { own: true } : {}) }];
    }
    const text = event.type === 'assistant/message' ? textOf(event.data.message?.content) : '';
    return text ? [{ id: String(event.seq), who: 'said', text }] : [];
  };
  const member = key => peers?.rooms?.hasLocalSeat?.(key);
  function equip(agent, roomOnly = false) {
    if (equipped.has(agent)) return equipped.get(agent).fiber;
    const fiber = agent.ctx.plugin({ name: 'dsh-go-peers', inject: ['tools'], apply(scope) {
      for (const { name, description, inputSchema } of PEER_TOOLS) scope.tools.register({
        name: name === 'peers' ? name : `peers_${name}`, host: 'independent', description, parameters: inputSchema,
        output: { schema: { type: 'string' }, render: (_args, value) => [{ type: 'text', text: value }] },
        isConcurrencySafe: () => false,
        execute: (args, exec) => {
          const key = keyOf(exec.agent.session);
          if (roomOnly && !member(key)) throw new Error('DSH conversation is no longer a room member');
          return (peers ??= getPeers()).call(key, name, args, exec.signal);
        },
      });
    } });
    equipped.set(agent, { fiber, roomOnly });
    return fiber;
  }

  ctx.on('agent/created', ({ agent }) => {
    if (!belongs(agent)) return;
    const key = keyOf(agent.session);
    if (desiredModels.has(key) || desiredEfforts.has(key)) {
      const pending = {
        ...(desiredModels.has(key) ? { model: desiredModels.get(key) } : {}),
        ...(desiredEfforts.has(key) ? { effort: desiredEfforts.get(key) } : {}),
      };
      void applySelection(key, pending, { agent }).catch(error => ctx.logger?.warn?.(`dsh-peer: ${key} could not apply pending model/effort (${error?.message ?? error})`));
    }
    if (wanted()) equip(agent);
    else if (member(key)) equip(agent, true);
  });

  // `approval/request` and `user-questions/request` go down a chain of answerers (the clients of the
  // app, then a fallback). This one stands first and passes the request on, so the person's answer
  // here races theirs. If the room wins, withdraw that same event on every gateway client.
  const hold = (name, kind, tell) => ctx.on(name, (request, next) => {
    const { agent, signal } = request;
    if (!agent || !belongs(agent) || signal?.aborted || !(peers || wanted())) return next();
    const key = keyOf(agent.session);
    if (kind === 'permission' && isBypassMode(modeOf(key))) return 'allowed-once';
    const asks = asksOf(key), id = `r${++numbered}`;
    // Cordis passes the same request to next(). The gateway observes its signal;
    // never abort the turn's own signal or another ask sharing it.
    const answered = new AbortController();
    const release = () => { held.delete(id); asks.settle(id); signal?.removeEventListener('abort', release); };
    return new Promise((resolve, reject) => {
      held.set(id, { key, kind, settle: outcome => { resolve(outcome); answered.abort(); } });
      signal?.addEventListener('abort', release, { once: true });
      tell(asks, id, request, key);
      request.signal = signal ? AbortSignal.any([signal, answered.signal]) : answered.signal;
      Promise.resolve(next()).then(resolve, reject);
    }).finally(() => {
      request.signal = signal;
      release();
    });
  }, true);
  hold('approval/request', 'permission', (asks, id, { toolName, callId, reason }, key) => asks.permission({
    id, title: toolName ?? 'tool', text: calls.get(key)?.get(callId) ?? reason,
    options: [{ id: 'allowed-once', kind: 'allow-once', label: 'Allow' }, { id: 'rejected', kind: 'reject', label: 'Reject' }],
  }));
  hold('user-questions/request', 'question', (asks, id, { questions }) => asks.question({ requestId: id, questions }));

  watchInbox(ctx, (agent, id) => {
    const key = keyOf(agent.session);
    if (peers?.knows(key)) peers.dropped(key, id, 'it was stopped before it was read');
  });
  ctx.on('session/event', (session, event) => {
    const key = keyOf(session);
    if (event.type === 'user/message') {
      // `principal` is somebody else the person lets in; without an id it came from a command or a program.
      const { kind, rpcId, principal } = event.data.source ?? {};
      if (kind === 'user' && typeof rpcId === 'string' && !AGENTS.test(rpcId) && principal === undefined) {
        (typed.get(session) ?? typed.set(session, new Set()).get(session)).add(event.seq);
      }
    }
    if (event.type === 'tool/call') {
      const known = calls.get(key) ?? calls.set(key, new Map()).get(key);
      known.set(event.data.callId, aboutOf(event.data.arguments ?? ''));
      if (known.size > CALLS) known.delete(known.keys().next().value);
      (running.get(key) ?? running.set(key, new Map()).get(key)).set(event.data.callId, { name: event.data.name ?? '', since: Date.now() });
    } else if (event.type === 'tool/result') {
      if (running.get(key)?.delete(event.data.message.toolCallId)) peers?.asking();
    } else if (event.type === 'turn/end') {
      asked.get(key)?.clear();
      running.delete(key);
    }
    else if (event.type === 'model/selection') peers?.asking();
    if (!peers?.knows(key)) return;
    peers.alive(key);
    switch (event.type) {
      case 'turn/start': return peers.started(key);
      case 'user/message': return event.data.source?.kind === 'user' && event.data.source.rpcId ? peers.took(key, event.data.source.rpcId) : undefined;
      case 'assistant/message': return peers.said(key, textOf(event.data.message?.content));
      case 'tool/call': return peers.doing(key, event.data.name ?? '', event.data.arguments ?? '');
      case 'todo/write': return peers.planned(key, event.data.todos);
      case 'turn/end': {
        const { kind, error } = event.data.reason ?? {};
        const broken = interrupted(agents()?.get(session.id)) ? 'interrupted' : 'stopped';
        return peers.ended(key, kind === 'completed' ? kind : kind === 'aborted' || kind === 'interrupted' ? broken : 'failed', error?.message ?? kind);
      }
    }
  });
  function releaseRoomTools(agent) {
    const tools = equipped.get(agent);
    if (tools?.roomOnly) {
      equipped.delete(agent);
      return tools.fiber?.dispose();
    }
  }
  ctx.on('agent/status', async ({ agent, status }) => {
    if (status !== 'idle') return;
    if (equipped.get(agent)?.roomOnly) await releaseRoomTools(agent);
    peers?.rested(keyOf(agent.session));
  });
  ctx.on('agent/disposed', ({ agent }) => {
    const key = keyOf(agent.session);
    if (belongs(agent)) left.add(key);
    asked.get(key)?.clear();
    asked.delete(key);
    calls.delete(key);
    running.delete(key);
    modes.delete(key);
    desiredModels.delete(key);
    desiredEfforts.delete(key);
    peers?.gone(key);
  });

  const formatSelectedModel = selected => (selected?.model ? (selected.provider ? `${selected.provider}/${selected.model}` : selected.model) : undefined);

  const describe = agent => {
    const key = keyOf(agent.session), asks = asked.get(key)?.list() ?? [], doing = [...running.get(key)?.values() ?? []].at(-1);
    const selected = agent.model?.current?.();
    // A deferred selection has not necessarily reached the agent yet.
    const model = formatSelectedModel(selected);
    const effort = desiredEfforts.has(key) ? (desiredEfforts.get(key) ?? undefined) : selected?.reasoningEffort;
    return {
      key, agent: agentId, label, title: null, cwd: agent.session.header.cwd,
      busy: agent.status !== 'idle', mode: modeOf(key),
      ...(steerable(agent) ? { modes: MODES } : {}),
      ...(doing ? { doing } : {}),
      ...(model ? { model } : {}),
      ...(effort ? { effort } : {}),
      ...(asks.length > 0 ? { waiting: true, asks } : {}),
    };
  };
  const settleBypass = key => {
    for (const entry of [...held.values()]) {
      if (entry.key === key && entry.kind === 'permission') entry.settle('allowed-once');
    }
  };
  const driver = {
    owns: key => key.startsWith(PREFIX),
    agents: async () => (controller() ? [{ id: agentId, label: label + ', the DeepSeek agent of this host' }] : []),
    menu,
    // A session that is not loaded is verified before reuse so a deleted handle opens afresh.
    open: async (_agent, cwd, sessionId, { mode, model, effort } = {}) => {
      let resolvedAgent;
      if (sessionId && !liveAgent(PREFIX + sessionId) && typeof controller()?.resolveAgent === 'function') {
        const found = await controller().resolveAgent(sessionId);
        if (missing(found)) throw new Error(`session "${sessionId}" not found`);
        resolvedAgent = found?.agent;
      }
      // Only create({ workspaceId }) registers a session in the workspace's drawer.
      const workspace = !sessionId && cwd ? await ctx.get('workspaceRegistry')?.resolveByPath(cwd) : undefined;
      const key = PREFIX + (sessionId ?? (await controller().create(workspace ? { workspaceId: workspace.id } : { cwd })).sessionId);
      const defaults = !sessionId ? ((await defaultsOf()?.of?.(agentId)) ?? {}) : {};
      const targetMode = mode ?? defaults.mode;
      if (targetMode) {
        modes.set(key, targetMode);
        if (isBypassMode(targetMode)) settleBypass(key);
        peers?.asking();
      }
      const targetModel = model ?? defaults.model;
      const targetEffort = effort ?? defaults.effort;
      if (targetModel || targetEffort) {
        const target = liveAgent(key) ?? resolvedAgent;
        const cur = currentSelectionOf(target);
        const curModel = formatSelectedModel(cur);
        const needModel = Boolean(targetModel && (!sessionId || (curModel !== targetModel && cur?.model !== targetModel)));
        const needEffort = Boolean(targetEffort && (!sessionId || cur?.reasoningEffort !== targetEffort));
        if (needModel || needEffort) {
          await applySelection(key, {
            ...(needModel ? { model: targetModel } : {}),
            ...(needEffort ? { effort: targetEffort } : {}),
          }, { agent: target }).catch(error => ctx.logger?.warn?.(`dsh-peer: ${key} did not take model/effort (${error?.message ?? error})`));
        }
      }
      return key;
    },
    // Undefined when it is gone for good; any other trouble is thrown, and the conversation kept.
    resume: async key => {
      if (!left.has(key) && !member(key) && !peers?.later?.holds(key) && !peers?.post?.holds(key)) return undefined;
      if (!controller()) throw new Error('DSH is still starting');
      const found = await controller().resolveAgent(key.slice(PREFIX.length));
      if (missing(found)) {
        left.delete(key);
        await peers?.rooms?.forgetSession?.(key);
        return undefined;
      }
      if (!found.agent) throw found.error;
      return belongs(found.agent) ? key : undefined;
    },
    setMode: (key, mode) => {
      modes.set(key, mode);
      if (isBypassMode(mode)) settleBypass(key);
      peers?.asking();
      return { mode };
    },
    setModel: async (key, model) => {
      await applySelection(key, { model });
      const agent = liveAgent(key);
      return { model: agent ? describe(agent).model : undefined };
    },
    setEffort: async (key, effort) => {
      await applySelection(key, { effort: effort ?? null });
      const agent = liveAgent(key);
      return { effort: (agent ? describe(agent).effort : undefined) ?? desiredEfforts.get(key) ?? null };
    },
    // Pictures go as image parts. A model that cannot take them refuses the prompt: it is sent again as words,
    // which name where the files are.
    deliver: async (key, requestId, text, pictures = [], canSubmit = () => true, mode) => {
      const agent = liveAgent(key);
      const fiber = agent && belongs(agent) && member(key) ? equip(agent, true) : undefined;
      if (fiber) await fiber.await?.();
      const send = async content => {
        // Recheck after loading tools and before a text retry of a refused picture.
        let wanted = canSubmit();
        // Only WebDSH has to ask its host; waiting for an answer that is there would let a stop in.
        if (typeof wanted !== 'boolean') wanted = await wanted;
        if (!wanted || (fiber && (liveAgent(key) !== agent || !member(key)))) {
          // No turn will start and report idle to clean up these temporary tools.
          if (fiber && agent.status === 'idle' && equipped.get(agent)?.fiber === fiber) await releaseRoomTools(agent);
          return { accepted: false, reason: 'room delivery cancelled' };
        }
        if (mode) {
          // DSH's own prompt() waits before it submits: a stop in between would have it start a turn for this.
          if (liveAgent(key) !== agent || agent.status === 'idle' || stopping(agent)) return { accepted: false, reason: 'its turn is over' };
          steer(agent, requestId, content);
          if (mode === 'interrupt') interrupt(ctx, agent, requestId);
          return { accepted: true };
        }
        await controller().prompt({ requestId, sessionId: key.slice(PREFIX.length), mode: 'queue', content }, AbortSignal.timeout(60_000));
        return { accepted: true };
      };
      const words = { type: 'text', text };
      if (pictures.length === 0) return send([words]);
      const content = [words, ...pictures.map(({ name, mediaType, bytes }) => ({ type: 'image', mediaType, data: bytes.toString('base64'), name }))];
      if (mode) return send(await admitted(ctx, agent, content).catch(() => [words]));
      return send(content).catch(() => send([words]));
    },
    stop: key => controller().cancel({ sessionId: key.slice(PREFIX.length) }),
    // The person's answer to a request that is still held; one that is gone is nothing to complain about.
    answer: (key, askId, answer) => {
      const taken = asked.get(key)?.answer(askId, answer);
      if (!taken) return { already: true };
      if (taken.option) held.get(taken.id)?.settle(taken.option.id);
      else if (taken.answers) held.get(taken.id)?.settle({ answers: taken.answers });
      return {};
    },
    idle: key => (liveAgent(key)?.status ?? 'idle') === 'idle',
    describe: key => { const agent = liveAgent(key); return agent && describe(agent); },
    sessions: () => (agents()?.list() ?? []).filter(belongs).map(describe),
    read: key => {
      const session = liveAgent(key)?.session;
      return session?.snapshotEvents().flatMap(spoken(session));
    },
    // For a share (peer-shares.js), which only a conversation with these tools can give: read without opening it, and
    // nothing from before `since`. DSH itself refuses a subagent's under this address.
    recall: async (key, since) => {
      if (!Number.isSafeInteger(since)) throw new Error('recall needs the position it was shared from');
      const { records } = await controller().events({ address: { kind: 'session', sessionId: key.slice(PREFIX.length) }, maxMessages: Number.MAX_SAFE_INTEGER }, AbortSignal.timeout(20_000));
      return records.map(({ event }) => event).filter(({ seq }) => seq >= since).flatMap(spoken());
    },
  };
  // A Web user can opt an already open conversation into the hive.
  const join = async key => {
    let agent = liveAgent(key);
    if (!agent && typeof controller()?.resolveAgent === 'function') {
      const id = key.slice(PREFIX.length), found = await controller().resolveAgent(id);
      if (missing(found)) throw new Error(`session "${id}" not found`);
      if (found.error && found.error.code !== 'session/agent-busy') throw found.error;
      agent = found.agent;
    }
    if (!agent || agent.session.header.origin === 'subagent') throw new Error('DSH conversation is not available');
    const fiber = equip(agent);
    try { await fiber?.await?.(); } catch (error) {
      if (equipped.get(agent)?.fiber === fiber) equipped.delete(agent);
      throw error;
    }
    return agent;
  };
  /** Out of the hive: what it has not read goes back to who sent it, and the tools are gone. */
  const leave = async key => {
    const agent = liveAgent(key), tools = equipped.get(agent);
    if (!agent) return;
    takeBack(agent);
    await new Promise(setImmediate);
    equipped.delete(agent);
    await tools?.fiber?.dispose?.();
  };
  return { driver, join, leave, use: value => { peers = value; } };
}
