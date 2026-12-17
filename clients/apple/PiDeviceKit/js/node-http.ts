// `node:http` for pi-ai's OAuth login flows: just `createServer` on a loopback port, served by the host
// (`__native.httpListen`, an NWListener) for as long as the flow keeps it open. build-bundle.ts maps the import
// of the flows it bundles here; nothing else in the bundle may use it.

type Handler = (request: IncomingRequest, response: ServerResponse) => void;
type Listener = (...args: unknown[]) => void;

class IncomingRequest {
	constructor(
		readonly method: string,
		readonly url: string,
	) {}
	readonly headers: Record<string, string> = {};
}

class ServerResponse {
	#status = 200;
	#headers: string[] = [];
	#ended = false;

	constructor(private readonly requestId: number) {}

	writeHead(status: number, headers?: Record<string, string>): this {
		this.#status = status;
		this.#headers = Object.entries(headers ?? {}).flat();
		return this;
	}

	end(body?: string): void {
		if (this.#ended) return;
		this.#ended = true;
		__native.httpRespond(this.requestId, this.#status, this.#headers, body ?? "");
	}
}

class Server {
	#serverId: number | undefined;
	#closed = false;
	readonly #listeners = new Map<string, Array<{ listener: Listener; once: boolean }>>();

	constructor(private readonly handler: Handler) {}

	listen(port: number, host: string, onListening?: () => void): this {
		__native.httpListen(
			port,
			host,
			(requestId, method, target) => {
				const response = new ServerResponse(requestId);
				try {
					this.handler(new IncomingRequest(method, target), response);
				} catch (error) {
					response.writeHead(500, { "Content-Type": "text/plain; charset=utf-8" });
					response.end("Internal error");
					this.#emit("error", error);
				}
			},
			(error, serverId) => {
				if (error) {
					this.#emit("error", Object.assign(new Error(error.message), { code: error.code }));
					return;
				}
				if (this.#closed) {
					__native.httpClose(serverId);
					return;
				}
				this.#serverId = serverId;
				onListening?.();
			},
		);
		return this;
	}

	close(callback?: () => void): this {
		this.#closed = true;
		if (this.#serverId !== undefined) __native.httpClose(this.#serverId);
		this.#serverId = undefined;
		callback?.();
		return this;
	}

	/** The host closes each connection once answered, so there is none left to drop. */
	closeAllConnections(): void {}

	on(event: string, listener: Listener): this {
		return this.#add(event, listener, false);
	}

	once(event: string, listener: Listener): this {
		return this.#add(event, listener, true);
	}

	removeListener(event: string, listener: Listener): this {
		const kept = (this.#listeners.get(event) ?? []).filter((entry) => entry.listener !== listener);
		this.#listeners.set(event, kept);
		return this;
	}

	off(event: string, listener: Listener): this {
		return this.removeListener(event, listener);
	}

	#add(event: string, listener: Listener, once: boolean): this {
		const entries = this.#listeners.get(event) ?? [];
		entries.push({ listener, once });
		this.#listeners.set(event, entries);
		return this;
	}

	#emit(event: string, ...args: unknown[]): void {
		const entries = this.#listeners.get(event) ?? [];
		this.#listeners.set(
			event,
			entries.filter((entry) => !entry.once),
		);
		for (const entry of entries) entry.listener(...args);
	}
}

export function createServer(handler: Handler): Server {
	return new Server(handler);
}
