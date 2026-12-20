// Functions the Swift host installs on `globalThis.__native` before the bundle runs (PiRuntime.swift).
// Every call happens on the JS thread; file and SQLite calls are synchronous and throw an Error with `code`.

type NativeFetchCallbacks = {
	response(status: number, statusText: string, headers: string[], url: string): void;
	chunk(bytes: Uint8Array): void;
	end(error: string | null): void;
};

type NativeSqliteValue = null | number | string | Uint8Array;

interface PiDeviceNative {
	log(level: number, message: string): void;
	emit(name: string, json: string): void;
	/** Reads the host's credential JSON for a provider id, or null; a string error on failure. */
	credentialRead(providerId: string, callback: (error: string | null, credentialJson: string | null) => void): void;
	/** The stored credentials' provider ids and types, as JSON `[{providerId, type}]`. */
	credentialList(callback: (error: string | null, listJson: string | null) => void): void;
	/**
	 * Runs `update` under the host's per-provider lock, shared by every runtime of the app, and stores what it
	 * resolves to before `callback`: a credential's JSON, `""` to delete, or null to keep the current one.
	 * `callback` gets the stored credential's JSON afterwards, or an error when `update` rejected or storage failed.
	 * Returns the call's id for `credentialModifyCancel`.
	 */
	credentialModify(
		providerId: string,
		update: (currentJson: string | null) => Promise<string | null>,
		callback: (error: string | null, storedJson: string | null) => void,
	): number;
	/** Drops a `credentialModify` call still waiting for the lock; its `callback` then gets an error. No-op otherwise. */
	credentialModifyCancel(id: number): void;
	/** Deletes a provider's credential under the same lock. */
	credentialDelete(providerId: string, callback: (error: string | null) => void): void;
	now(): number;
	timeOrigin: number;
	setTimer(milliseconds: number, callback: () => void): number;
	clearTimer(id: number): void;
	randomBytes(target: Uint8Array): void;
	sha256(bytes: Uint8Array): Uint8Array;

	/**
	 * Starts an HTTP listener on a loopback address (OAuth callbacks); `callback` reports it ready or failed
	 * (`code` EADDRINUSE when the port is taken). Each request arrives through `onRequest` and is answered once
	 * with `httpRespond`, after which the host closes its connection.
	 */
	httpListen(
		port: number,
		host: string,
		onRequest: (requestId: number, method: string, target: string) => void,
		callback: (error: { message: string; code: string } | null, serverId: number) => void,
	): void;
	httpRespond(requestId: number, status: number, headers: string[], body: string): void;
	httpClose(serverId: number): void;

	fetchStart(
		method: string,
		url: string,
		headers: string[],
		body: string | Uint8Array | null,
		callbacks: NativeFetchCallbacks,
	): number;
	fetchCancel(id: number): void;

	/** Opens the store file the host configured; one connection per context. */
	sqliteOpen(): void;
	sqliteExec(sql: string): void;
	/** Modes: 0 run, 1 run and return the change count, 2 first row or null, 3 every row. */
	sqliteQuery(sql: string, params: NativeSqliteValue[], mode: number): unknown;
	sqliteClose(): void;

	/** The workspace folder the host configured, canonical. Every fs call is confined to it. */
	fsRoot(): string;
	/** The absolute path, `.` and `..` applied, after the confinement check. */
	fsResolve(cwd: string, path: string): string;
	/** The absolute path with links resolved; the path must exist. */
	fsCanonical(cwd: string, path: string): string;
	fsRead(cwd: string, path: string): Uint8Array;
	fsWrite(cwd: string, path: string, content: string | Uint8Array, append: boolean): void;
	fsTruncate(cwd: string, path: string, size: number): void;
	fsFlush(cwd: string, path: string): void;
	fsRename(cwd: string, source: string, destination: string): void;
	fsInfo(cwd: string, path: string): unknown;
	fsList(cwd: string, path: string): unknown[];
	fsExists(cwd: string, path: string): boolean;
	fsMkdir(cwd: string, path: string, recursive: boolean): void;
	fsRemove(cwd: string, path: string, recursive: boolean, force: boolean): void;
	fsTemp(prefix: string, suffix: string, directory: boolean): string;
	fsOpen(cwd: string, path: string, noFollow: boolean): number;
	fsFdInfo(fd: number): unknown;
	fsFdRead(fd: number, offset: number, length: number): Uint8Array;
	fsFdClose(fd: number): void;

	/**
	 * The host's codemode limits as JSON (`{ memoryLimitBytes, computeBudgetMs, wallClockLimitMs, maxConcurrent }`), or
	 * null when codemode is off.
	 */
	codemodeConfig(): string | null;
	/**
	 * Starts a codemode VM with pi-codemode's `VmStartData` (JSON) on a worker of its own and returns its id.
	 * `onMessage` gets each protocol message as JSON; `onFailure` a failure outside the protocol (the compute budget
	 * or wall-clock cap ran out, the app aborted the script). Throws when the host already runs its maximum.
	 */
	codemodeStart(
		dataJson: string,
		onMessage: (json: string) => void,
		onFailure: (kind: "timeout" | "aborted" | "sandbox", message: string) => void,
	): number;
	/** Delivers a host-to-worker protocol message (JSON) to a running VM. */
	codemodePost(id: number, json: string): void;
	/** Stops a VM; its callbacks fire no more. */
	codemodeStop(id: number): void;

	/** The MCP servers the host app runs in process, as JSON `[{ name, timeoutMs, replayReadOnly }]`. */
	mcpServers(): string;
	/**
	 * Opens a connection to the in-process MCP server `name`; `onMessage` gets each JSON-RPC message the server sends,
	 * as JSON text. Returns the connection's id, 0 when no such server exists.
	 */
	mcpConnect(name: string, onMessage: (json: string) => void): number;
	/** Sends one JSON-RPC message (JSON text) on a connection. */
	mcpSend(id: number, json: string): void;
	/** Closes a connection; its `onMessage` fires no more. */
	mcpClose(id: number): void;
	/**
	 * The network MCP servers the owner added in the host app, as JSON `[{ name, url, timeoutMs, connectTimeoutMs }]`. `fetchStart` adds
	 * each one's credentials to requests for its own origin; they never reach this context.
	 */
	mcpRemoteServers(): string;
	/**
	 * Asks the host whether a call of `tool` on the network server `server` may go out (`readOnly` whether the server
	 * marks the tool read-only, `argsJson` its arguments, `callerJson` the session and model); every call asks.
	 * `callback` gets null when the host allowed it, else the refusal. Returns the question's id for `mcpApproveCancel`.
	 */
	mcpApprove(
		server: string,
		tool: string,
		readOnly: boolean,
		argsJson: string,
		callerJson: string,
		callback: (refusal: string | null) => void,
	): number;
	/** Withdraws a question still waiting for the owner; its `callback` fires no more. */
	mcpApproveCancel(id: number): void;
	/** The host's name for this session, or null. */
	sessionName(callback: (name: string | null) => void): void;
}

declare var __native: PiDeviceNative;
declare var PiDevice: Record<string, (...args: string[]) => Promise<string>>;
