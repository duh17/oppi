/**
 * Async mutex per key. Calls for the same key run one at a time in arrival order; different keys
 * run concurrently. The lock is released when `fn` settles, including when it throws.
 *
 * A key's entry exists only while someone holds or waits for it, so the map never outgrows the
 * set of in-flight operations. Deleting an entry that still has a waiter would let the next caller
 * start a fresh chain alongside the holder, hence the reference count.
 */
export class KeyedMutex {
  private readonly entries = new Map<string, { tail: Promise<void>; refs: number }>();

  async withLock<T>(key: string, fn: () => Promise<T>): Promise<T> {
    let entry = this.entries.get(key);
    if (!entry) {
      entry = { tail: Promise.resolve(), refs: 0 };
      this.entries.set(key, entry);
    }
    entry.refs += 1;
    const previous = entry.tail;
    let release!: () => void;
    entry.tail = new Promise<void>((resolve) => {
      release = resolve;
    });
    try {
      await previous;
      return await fn();
    } finally {
      release();
      entry.refs -= 1;
      if (entry.refs === 0) this.entries.delete(key);
    }
  }
}

/**
 * Async reader/writer lock per key. Readers of a key run together; a writer runs alone, after the
 * readers that came before it and before any that come after it, so a waiting writer is not
 * starved. Calls are granted in arrival order. A call's hold is released when `fn` settles,
 * including when it throws.
 *
 * A key's entry exists only while someone holds or waits for it, as `KeyedMutex`'s does, and the
 * reference count keeps a new call from starting a fresh queue beside a waiter.
 */
export class KeyedReadWriteLock {
  private readonly entries = new Map<
    string,
    { readers: number; writing: boolean; waiters: Waiter[]; refs: number }
  >();

  withRead<T>(key: string, fn: () => Promise<T>): Promise<T> {
    return this.withHold(key, "read", fn);
  }

  withWrite<T>(key: string, fn: () => Promise<T>): Promise<T> {
    return this.withHold(key, "write", fn);
  }

  private async withHold<T>(key: string, mode: "read" | "write", fn: () => Promise<T>): Promise<T> {
    const entry = this.entryFor(key);
    entry.refs += 1;
    const release = await new Promise<() => void>((resolve) => {
      entry.waiters.push({ mode, resolve });
      this.grant(entry);
    });
    try {
      return await fn();
    } finally {
      release();
      entry.refs -= 1;
      if (entry.refs === 0) this.entries.delete(key);
    }
  }

  private entryFor(key: string): Entry {
    let entry = this.entries.get(key);
    if (!entry) {
      entry = { readers: 0, writing: false, waiters: [], refs: 0 };
      this.entries.set(key, entry);
    }
    return entry;
  }

  /** Grant the calls at the head of the queue that may run now: readers, or one writer alone. */
  private grant(entry: Entry): void {
    if (entry.writing) return;
    const head = entry.waiters[0];
    if (!head) return;
    if (head.mode === "write") {
      if (entry.readers > 0) return;
      entry.waiters.shift();
      entry.writing = true;
      head.resolve(() => {
        entry.writing = false;
        this.grant(entry);
      });
      return;
    }
    // Consecutive readers at the head run together; a writer among them waits for every reader
    // granted before it and stops the readers behind it, as arrival order says.
    while (entry.waiters[0]?.mode === "read") {
      const reader = entry.waiters.shift();
      if (!reader) return;
      entry.readers += 1;
      reader.resolve(() => {
        entry.readers -= 1;
        this.grant(entry);
      });
    }
  }
}

type Waiter = { mode: "read" | "write"; resolve: (release: () => void) => void };
type Entry = { readers: number; writing: boolean; waiters: Waiter[]; refs: number };
