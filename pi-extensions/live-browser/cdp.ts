/**
 * Chrome DevTools Protocol over a browser's WebSocket endpoint (`--remote-debugging-port`), for a
 * browser something else runs and drives. The live view only watches it, so the client sends only
 * the methods in `OBSERVE_ONLY`: nothing here can open, close, focus, or navigate a tab, run script
 * in a page, or close the browser. Anything else is refused before it is sent.
 */

type Listener = (params: Record<string, unknown>, sessionId: string | undefined) => void;

interface Pending {
  resolve: (result: Record<string, unknown>) => void;
  reject: (error: Error) => void;
  method: string;
}

/** What the live view may ask of a browser: target discovery and a page's screencast. */
export const OBSERVE_ONLY: ReadonlySet<string> = new Set([
  "Target.setDiscoverTargets",
  "Target.getTargets",
  "Target.attachToTarget",
  "Target.detachFromTarget",
  "Page.startScreencast",
  "Page.stopScreencast",
  "Page.screencastFrameAck",
]);

export class CdpError extends Error {}

/** A browser's `/json/version` and `/json/list` base for an endpoint: `http://host:port`. */
export function httpBase(endpoint: string): string {
  const url = new URL(endpoint);
  const protocol = url.protocol === "wss:" || url.protocol === "https:" ? "https:" : "http:";
  return `${protocol}//${url.host}`;
}

/** The browser-level WebSocket URL of an endpoint: given as `ws://…`, or read from `/json/version`. */
export async function browserSocketUrl(endpoint: string, timeoutMs = 2_000): Promise<string> {
  if (/^wss?:/.test(endpoint)) return endpoint;
  const response = await fetch(`${httpBase(endpoint)}/json/version`, {
    signal: AbortSignal.timeout(timeoutMs),
  });
  const version = (await response.json()) as { webSocketDebuggerUrl?: string };
  if (!version.webSocketDebuggerUrl) throw new CdpError(`${endpoint} names no browser socket`);
  return version.webSocketDebuggerUrl;
}

export class CdpSocket {
  /** Settles when the socket closes, for whatever reason. */
  readonly closed: Promise<void>;
  private nextId = 1;
  private readonly pending = new Map<number, Pending>();
  private readonly listeners = new Map<string, Set<Listener>>();
  private closedError: Error | undefined;

  private constructor(private readonly socket: WebSocket) {
    this.closed = new Promise((resolve) => {
      socket.addEventListener("close", () => {
        this.fail(new CdpError("The browser connection closed"));
        resolve();
      });
    });
    socket.addEventListener("message", (event) => this.dispatch(String(event.data)));
  }

  static async connect(url: string, timeoutMs = 3_000): Promise<CdpSocket> {
    const socket = new WebSocket(url);
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => {
        socket.close();
        reject(new CdpError(`No answer from ${url}`));
      }, timeoutMs);
      socket.addEventListener("open", () => {
        clearTimeout(timer);
        resolve();
      });
      socket.addEventListener("error", () => {
        clearTimeout(timer);
        reject(new CdpError(`Could not connect to ${url}`));
      });
    });
    return new CdpSocket(socket);
  }

  get isClosed(): boolean {
    return this.closedError !== undefined;
  }

  /** The browser's answer to `method`; rejects for a method outside `OBSERVE_ONLY`. */
  send<T = Record<string, unknown>>(
    method: string,
    params: object = {},
    sessionId?: string,
  ): Promise<T> {
    if (!OBSERVE_ONLY.has(method))
      return Promise.reject(new CdpError(`${method}: the live view only watches the browser`));
    if (this.closedError) return Promise.reject(this.closedError);
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as Pending["resolve"], reject, method });
      this.socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }

  /** Calls `listener` for every `method` event; returns the call that stops it. */
  on(method: string, listener: Listener): () => void {
    let set = this.listeners.get(method);
    if (!set) this.listeners.set(method, (set = new Set()));
    set.add(listener);
    return () => set.delete(listener);
  }

  /** Closes the connection; the browser and its tabs stay as they are. */
  close(): void {
    this.fail(new CdpError("The browser connection closed"));
    this.socket.close();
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
