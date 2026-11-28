/**
 * Chrome DevTools Protocol over `--remote-debugging-pipe`: JSON messages, each ended by a NUL,
 * Chromium reading fd 3 and writing fd 4. A pipe instead of `--remote-debugging-port` opens no
 * TCP port another local program could drive the browser through, and Chromium quits when the
 * pipe closes, so a server that dies leaves no browser behind.
 */
import type { Readable, Writable } from "node:stream";

type Listener = (params: Record<string, unknown>, sessionId: string | undefined) => void;

interface Pending {
  resolve: (result: Record<string, unknown>) => void;
  reject: (error: Error) => void;
  method: string;
}

export class CdpError extends Error {}

export class CdpPipe {
  private nextId = 1;
  private readonly pending = new Map<number, Pending>();
  private readonly listeners = new Map<string, Set<Listener>>();
  private buffered: Buffer[] = [];
  private closedError: Error | undefined;

  constructor(
    private readonly output: Writable,
    input: Readable,
  ) {
    input.on("data", (chunk: Buffer) => this.read(chunk));
    input.on("close", () => this.fail(new CdpError("The browser closed")));
    input.on("error", (error) =>
      this.fail(new CdpError(`The browser pipe failed: ${error.message}`)),
    );
    output.on("error", (error) =>
      this.fail(new CdpError(`The browser pipe failed: ${error.message}`)),
    );
  }

  /** The browser's answer to `method`, or a rejection with its error or the pipe's end. */
  send<T = Record<string, unknown>>(
    method: string,
    params: object = {},
    sessionId?: string,
  ): Promise<T> {
    if (this.closedError) return Promise.reject(this.closedError);
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as Pending["resolve"], reject, method });
      this.output.write(
        `${JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) })}\0`,
      );
    });
  }

  /** Calls `listener` for every `method` event; returns the call that stops it. */
  on(method: string, listener: Listener): () => void {
    let set = this.listeners.get(method);
    if (!set) this.listeners.set(method, (set = new Set()));
    set.add(listener);
    return () => set.delete(listener);
  }

  private read(chunk: Buffer): void {
    let start = 0;
    for (let zero = chunk.indexOf(0); zero !== -1; zero = chunk.indexOf(0, start)) {
      this.buffered.push(chunk.subarray(start, zero));
      const text = Buffer.concat(this.buffered).toString("utf8");
      this.buffered = [];
      start = zero + 1;
      this.dispatch(text);
    }
    if (start < chunk.length) this.buffered.push(chunk.subarray(start));
  }

  private dispatch(text: string): void {
    let message: {
      id?: number;
      method?: string;
      params?: Record<string, unknown>;
      result?: Record<string, unknown>;
      error?: { message?: string };
      sessionId?: string;
    };
    try {
      message = JSON.parse(text);
    } catch {
      return;
    }
    if (message.id !== undefined) {
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      if (message.error)
        pending.reject(new CdpError(`${pending.method}: ${message.error.message ?? "failed"}`));
      else pending.resolve(message.result ?? {});
      return;
    }
    if (!message.method) return;
    for (const listener of this.listeners.get(message.method) ?? [])
      listener(message.params ?? {}, message.sessionId);
  }

  private fail(error: Error): void {
    if (this.closedError) return;
    this.closedError = error;
    for (const pending of this.pending.values()) pending.reject(error);
    this.pending.clear();
  }
}
