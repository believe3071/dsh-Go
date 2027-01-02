// The events of a DSH session over ACP, put right with what its line (dsh-line.js) tells. The adapter knows a turn only
// by a prompt and its answer. What DSH does after that (a goal's next rounds) gets a turn here, which ends when DSH
// rests; and the text before and after a message that was steered in becomes two messages instead of one.
export class DshTurns {
  #turn = 0; // the last number the adapter used
  #open; // the turn that is open for everybody
  #made; // the one opened here: the adapter may still start it, and ends it only with the next prompt
  #attempt;
  #shift = 0; // turns ended here that the adapter did not count

  get open() { return this.#open; }

  seen(history) { for (const { turn } of history) if (turn > this.#turn) this.#turn = turn; }

  /** The adapter's events as they should be. */
  pass(batch) {
    return batch.flatMap(event => {
      if (event.parentCallId !== undefined) return [event];
      if (event.type === 'turn.start') this.#turn = event.turn;
      const events = this.#one(event.turn === undefined ? event : { ...event, turn: event.turn + this.#shift });
      return this.#made === undefined ? events : events.map(one => (one.turn === undefined ? one : { ...one, turn: this.#open }));
    });
  }

  #one(event) {
    const attempt = this.#attempt;
    switch (event.type) {
      case 'turn.start':
        // Without a prompt it is DSH's own.
        if (event.origin === 'system') return this.#reopen(event.turn);
        this.#open = event.turn;
        this.#made = undefined;
        return [event];
      case 'turn.end':
        if (this.#open !== event.turn) return [];
        this.#open = this.#made = undefined;
        return [event];
      case 'assistant.attempt.start':
        this.#attempt = { id: event.attemptId, turn: event.turn, step: event.step, text: '', reasoning: '', told: { text: 0, reasoning: 0 }, cuts: 0, index: 0 };
        return [...this.#reopen(event.turn), event];
      case 'tool.call': return [...this.#reopen(event.turn), event];
      case 'assistant.delta': {
        if (!attempt || attempt.id !== event.attemptId) return [event];
        const fresh = attempt.cut ? [...this.#reopen(attempt.turn), { type: 'assistant.attempt.start', attemptId: this.#id(), turn: attempt.turn, step: attempt.step }] : [];
        attempt.cut = false;
        attempt[event.delta.kind] += event.delta.text;
        return [...fresh, attempt.cuts ? { ...event, attemptId: this.#id(), index: attempt.index++ } : event];
      }
      case 'assistant.message': {
        if (!attempt || attempt.id !== event.attemptId || !attempt.cuts) return [event];
        return attempt.cut && !event.images ? [] : [{ ...event, attemptId: this.#id(), anchor: this.#id(), blocks: this.#rest() }];
      }
      case 'assistant.attempt.end':
        if (!attempt || attempt.id !== event.attemptId) return [event];
        this.#attempt = undefined;
        return attempt.cut ? [] : [{ ...event, attemptId: attempt.cuts ? `${attempt.id}+${attempt.cuts}` : attempt.id }];
      default: return [event];
    }
  }

  #id() { const { id, cuts } = this.#attempt; return cuts ? `${id}+${cuts}` : id; }

  #rest() {
    const { told } = this.#attempt;
    return ['reasoning', 'text'].map(type => ({ type, text: this.#attempt[type].slice(told[type]) })).filter(({ text }) => text);
  }

  /** DSH went on after its turn had been ended here. */
  #reopen(turn) {
    if (this.#open !== undefined) return [];
    this.#open = this.#made = turn;
    return [{ type: 'turn.start', turn, origin: 'system', time: Date.now() }];
  }

  /** Close the message being written; what follows is another one. */
  cut() {
    const attempt = this.#attempt;
    if (!attempt || attempt.cut) return [];
    const id = this.#id(), blocks = this.#rest();
    attempt.told = { text: attempt.text.length, reasoning: attempt.reasoning.length };
    attempt.cuts++;
    attempt.cut = true;
    attempt.index = 0;
    return [
      ...(blocks.length ? [{ type: 'assistant.message', anchor: id, turn: attempt.turn, step: attempt.step, attemptId: id, time: Date.now(), blocks, canonical: true }] : []),
      { type: 'assistant.attempt.end', attemptId: id, outcome: 'committed' },
    ];
  }

  /** DSH runs though no prompt does. */
  begin() {
    if (this.#open !== undefined) return [];
    // The number of the next turn the adapter opens.
    return this.#reopen(this.#turn + 1 + this.#shift);
  }

  /** DSH rests. */
  end(reason) {
    if (this.#made === undefined) return [];
    const turn = this.#open;
    const events = [...this.cut(), { type: 'turn.end', turn, reason, time: Date.now() }];
    this.#open = this.#made = undefined;
    this.#shift++;
    return events;
  }
}
