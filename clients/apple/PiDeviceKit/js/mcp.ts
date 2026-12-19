// The session's MCP servers, reached as the server's host sessions reach theirs: pi-mcp's `McpClient` over a transport
// per server, each tool named `mcp__<server>__<tool>` under the server's codemode namespace (`mcp__<server>`), with
// the server's own mapping of results (`server/src/mcp-tool-mapping.ts`). Installed only beside code mode, where they
// are script-only (`scriptOnlyTools`): a tool with an output schema gives scripts its `structuredContent`, and a
// failure's `{ error: { code, message } }`. After a restart a tool reruns by its server's replay rule
// (`DeviceMcpServer.replayReadOnly`). A stopped turn aborts the request, which sends `notifications/cancelled`. Each `tools/call` names its caller in `_meta["oppi/caller"]`:
// the host's name for the session and the call's model.
//
// Servers today are the host app's in-process ones (`__native.mcp*`); a server is a name, a request timeout and a
// transport, so other transports fit the same list.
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
	transport: () => McpTransport;
};

/** A connected server: its client, closed with the session. */
export type DeviceMcpConnection = { client: McpClient; extension: Extension };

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
			const result = await client.request<CallToolResult>(
				"tools/call",
				{ name: tool.name, arguments: args as Record<string, unknown>, _meta: { [CALLER_META_KEY]: await callerOf(api, context) } },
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

/** Connects `server` and lists its tools; undefined, with a warning, when it cannot. */
export async function connectMcpServer(server: DeviceMcpServer): Promise<DeviceMcpConnection | undefined> {
	const client = new McpClient({ name: "oppi-device", version: "1", requestTimeoutMs: server.timeoutMs });
	try {
		await client.connect(server.transport());
		const tools = await client.listTools();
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
		console.warn(`MCP server ${server.name} did not connect: ${error instanceof Error ? error.message : String(error)}`);
		await client.close();
		return undefined;
	}
}
