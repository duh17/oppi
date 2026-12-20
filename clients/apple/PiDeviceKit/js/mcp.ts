// The session's MCP servers, reached as the server's host sessions reach theirs: pi-mcp's `McpClient` over a transport
// per server, each tool named `mcp__<server>__<tool>` under the server's codemode namespace (`mcp__<server>`), with
// the server's own mapping of results (`server/src/mcp-tool-mapping.ts`). Installed only beside code mode, where they
// are script-only (`scriptOnlyTools`): a tool with an output schema gives scripts its `structuredContent`, and a
// failure's `{ error: { code, message } }`. After a restart a tool reruns by its server's replay rule
// (`DeviceMcpServer.replayReadOnly`). A stopped turn aborts the request, which sends `notifications/cancelled`. Each `tools/call` names its caller in `_meta["oppi/caller"]`:
// the host's name for the session and the call's model.
//
// Servers are the host app's in-process ones (`__native.mcp*`) and the network servers the owner added in the app,
// over Streamable HTTP (`remoteMcpServers`); a server is a name, a request timeout and a transport. A server that
// does not connect stays listed as an unavailable namespace with no tools, and the session runs on.
import type { Context } from "@earendil-works/chord/context";
import type { Extension, ToolExecutionApi, ToolRegistration } from "@earendil-works/pi-durable";
import {
	type CallToolResult,
	createMcpToolName,
	type JsonRpcMessage,
	limitMcpContent,
	McpClient,
	McpConnectionClosedError,
	type McpTransport,
	mcpNamespace,
	mcpServerSummary,
	normalizeMcpInputSchema,
	StreamableHttpTransport,
	type Tool,
	toMcpModelContent,
} from "@earendil-works/pi-mcp";
import { mcpReplay, mcpScriptSchema, mcpScriptValue } from "../../../../server/src/mcp-tool-mapping.ts";

/** One MCP server of the session. */
export type DeviceMcpServer = {
	name: string;
	/** How long a request waits for the server's answer. */
	timeoutMs: number;
	/** Rerun after a restart only a read-only tool (the `phone` server's rule); else a read-only or idempotent one. */
	replayReadOnly: boolean;
	/**
	 * How long connecting and listing the tools may take before the server is unavailable for the session; none for the
	 * host's in-process servers.
	 */
	connectTimeoutMs?: number;
	/** Asks the host before every call, saying whether the tool is read-only; rejects with the refusal the script sees. */
	approve?: (
		tool: string,
		readOnly: boolean,
		args: Record<string, unknown>,
		caller: Record<string, unknown>,
		signal: AbortSignal | undefined,
	) => Promise<void>;
	transport: () => McpTransport;
};

/** A server of the session: its client, closed with the session, or none when it did not connect. */
export type DeviceMcpConnection = { client?: McpClient; extension: Extension };

const CALLER_META_KEY = "oppi/caller";

/** The host app's in-process MCP servers. */
export function inProcessMcpServers(): DeviceMcpServer[] {
	const servers = JSON.parse(__native.mcpServers()) as Array<{
		name: string;
		timeoutMs: number;
		replayReadOnly: boolean;
	}>;
	return servers.map((server) => ({ ...server, transport: () => new InProcessTransport(server.name) }));
}

/**
 * The network MCP servers the owner added in the host app, over Streamable HTTP with the runtime's `fetch`. The host
 * adds each server's credentials to the requests for that server's own origin, so no token reaches this context. Every
 * call first asks the host, which checks the server is still on and allowed; one of a tool that is not read-only then
 * waits for the owner's answer on the host's sheet.
 */
export function remoteMcpServers(): DeviceMcpServer[] {
	const servers = JSON.parse(__native.mcpRemoteServers()) as Array<{
		name: string;
		url: string;
		timeoutMs: number;
		connectTimeoutMs: number;
	}>;
	return servers.map((server) => ({
		name: server.name,
		timeoutMs: server.timeoutMs,
		connectTimeoutMs: server.connectTimeoutMs,
		replayReadOnly: false,
		approve: (tool, readOnly, args, caller, signal) =>
			new Promise<void>((resolve, reject) => {
				signal?.throwIfAborted();
				// A stopped turn takes the question off the owner's screen.
				const onAbort = () => {
					__native.mcpApproveCancel(id);
					reject(signal?.reason);
				};
				const id = __native.mcpApprove(server.name, tool, readOnly, JSON.stringify(args), JSON.stringify(caller), (refusal) => {
					signal?.removeEventListener("abort", onAbort);
					if (refusal === null) resolve();
					else reject(new Error(refusal));
				});
				signal?.addEventListener("abort", onAbort, { once: true });
			}),
		transport: () => new StreamableHttpTransport({ url: server.url }),
	}));
}

/** One connection to a host app's in-process server: JSON-RPC messages as JSON text through `__native.mcp*`. */
class InProcessTransport implements McpTransport {
	private id = 0;
	private readonly messageListeners = new Set<(message: JsonRpcMessage) => void>();
	private readonly errorListeners = new Set<(error: Error) => void>();
	private readonly closeListeners = new Set<() => void>();

	constructor(private readonly server: string) {}

	async start(): Promise<void> {
		this.id = __native.mcpConnect(this.server, (json) => {
			let message: JsonRpcMessage;
			try {
				message = JSON.parse(json) as JsonRpcMessage;
			} catch (error) {
				for (const listener of this.errorListeners) listener(error as Error);
				return;
			}
			for (const listener of this.messageListeners) listener(message);
		});
		if (!this.id) throw new McpConnectionClosedError(`No MCP server named ${this.server} runs in the app`);
	}

	async send(message: JsonRpcMessage): Promise<void> {
		if (!this.id) throw new McpConnectionClosedError(`MCP server ${this.server} is closed`);
		__native.mcpSend(this.id, JSON.stringify(message));
	}

	async close(): Promise<void> {
		if (!this.id) return;
		__native.mcpClose(this.id);
		this.id = 0;
		for (const listener of this.closeListeners) listener();
	}

	onMessage(listener: (message: JsonRpcMessage) => void): () => void {
		this.messageListeners.add(listener);
		return () => this.messageListeners.delete(listener);
	}

	onError(listener: (error: Error) => void): () => void {
		this.errorListeners.add(listener);
		return () => this.errorListeners.delete(listener);
	}

	onClose(listener: () => void): () => void {
		this.closeListeners.add(listener);
		return () => this.closeListeners.delete(listener);
	}
}

function sessionName(): Promise<string | null> {
	return new Promise((resolve) => __native.sessionName(resolve));
}

/** Who calls: the session's name, and the model making the call, read per call (a model switch names the new one). */
async function callerOf(api: ToolExecutionApi, context: Context): Promise<Record<string, unknown>> {
	const [name, agent] = await Promise.all([sessionName(), api.agent(context)]);
	return {
		...(name ? { sessionName: name } : {}),
		...(agent.model ? { model: { provider: agent.model.provider, id: agent.model.modelId } } : {}),
	};
}

function mcpTool(server: DeviceMcpServer, client: McpClient, tool: Tool, name: string): ToolRegistration {
	const outputSchema = tool.outputSchema as Record<string, unknown> | undefined;
	return {
		name,
		description: tool.description ?? "",
		parameters: normalizeMcpInputSchema(tool.inputSchema as Record<string, unknown>),
		...(outputSchema ? { structuredOutputSchema: mcpScriptSchema(outputSchema) } : {}),
		replay: mcpReplay(tool.annotations, server.replayReadOnly),
		async execute(args, api, context) {
			const caller = await callerOf(api, context);
			await server.approve?.(
				tool.name,
				tool.annotations?.readOnlyHint === true,
				args as Record<string, unknown>,
				caller,
				context.abortSignal,
			);
			const result = await client.request<CallToolResult>(
				"tools/call",
				{ name: tool.name, arguments: args as Record<string, unknown>, _meta: { [CALLER_META_KEY]: caller } },
				context.abortSignal ? { signal: context.abortSignal } : {},
			);
			const isError = result.isError === true;
			// A server may answer with `structuredContent` alone; an error with no text gets the server's fallback text.
			const converted = await toMcpModelContent(server.name, { ...result, content: result.content ?? [] });
			if (isError && !converted.some((block) => block.type === "text" && block.text !== "")) {
				converted.push({ type: "text", text: `MCP tool ${server.name}/${tool.name} returned an error` });
			}
			const { content } = await limitMcpContent(converted);
			const value = outputSchema ? mcpScriptValue(result.structuredContent, isError) : undefined;
			return {
				output: content,
				...(value !== undefined ? { structuredOutput: value } : {}),
				...(isError ? { isError } : {}),
			};
		},
	};
}

/** Connects `server` and lists its tools; when it cannot, a warning and its namespace alone, marked unavailable. */
export async function connectMcpServer(server: DeviceMcpServer): Promise<DeviceMcpConnection> {
	const client = new McpClient({ name: "oppi-device", version: "1", requestTimeoutMs: server.timeoutMs });
	try {
		const listing = client.connect(server.transport()).then(() => client.listTools());
		const tools =
			server.connectTimeoutMs === undefined ? await listing : await withDeadline(listing, server.connectTimeoutMs);
		const taken = new Set<string>();
		const registrations = tools.map((tool) => {
			const name = createMcpToolName(server.name, tool.name, (candidate) => taken.has(candidate));
			taken.add(name);
			return mcpTool(server, client, tool, name);
		});
		const summary = mcpServerSummary(undefined, client.instructions);
		return {
			client,
			extension: {
				name: `device-mcp/${server.name}`,
				namespace: {
					name: mcpNamespace(server.name),
					description: summary || `Tools of the MCP server "${server.name}".`,
					...(client.instructions ? { instructions: client.instructions } : {}),
				},
				tools: registrations,
			},
		};
	} catch (error) {
		const reason = error instanceof Error ? error.message : String(error);
		console.warn(`MCP server ${server.name} did not connect: ${reason}`);
		await client.close();
		return {
			extension: {
				name: `device-mcp/${server.name}`,
				namespace: { name: mcpNamespace(server.name), description: `Unavailable: it did not connect (${reason}).` },
				tools: [],
			},
		};
	}
}

/** `work`, or a rejection once `ms` passed first; closing the client then fails `work`, which nobody reads. */
async function withDeadline<T>(work: Promise<T>, ms: number): Promise<T> {
	work.catch(() => {});
	let timer: ReturnType<typeof setTimeout> | undefined;
	try {
		return await Promise.race([
			work,
			new Promise<never>((_, reject) => {
				timer = setTimeout(() => reject(new Error(`no answer within ${ms / 1000} s`)), ms);
			}),
		]);
	} finally {
		clearTimeout(timer);
	}
}
