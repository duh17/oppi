// The host app's own tools (`__native.hostTools`), for code mode scripts only (`callers: ["tools"]`): the model is
// never offered them directly; scripts call `tools.<name>()` and find them through code mode's listing and `api()`,
// with their input and output schemas. Each call goes to the app through `__native.hostToolCall`; the app owns what
// the tool does and any approval it asks for. A tool with an output schema gives scripts its structured value. None is replayed after a restart: a call a kill cut off ends as interrupted, and a tool that must not act twice
// takes its own idempotency key.
import type { Context } from "@earendil-works/chord/context";
import { defineExtension, defineTool, type Extension, type ToolExecutionApi } from "@earendil-works/pi-durable";

type HostToolDefinition = {
	name: string;
	description: string;
	inputSchema: string;
	outputSchema?: string;
};

type HostToolAnswer = { text: string; structured?: string; isError: boolean };

/** Runs one call in the app; a stopped turn cancels it there. */
function callHost(name: string, args: unknown, caller: unknown, context: Context): Promise<HostToolAnswer> {
	const signal = context.abortSignal;
	signal?.throwIfAborted();
	return new Promise((resolve, reject) => {
		const id = __native.hostToolCall(name, JSON.stringify(args ?? {}), JSON.stringify(caller), (json) => {
			signal?.removeEventListener("abort", onAbort);
			resolve(JSON.parse(json) as HostToolAnswer);
		});
		const onAbort = () => {
			__native.hostToolCancel(id);
			reject(signal?.reason ?? new Error("Operation aborted"));
		};
		signal?.addEventListener("abort", onAbort, { once: true });
	});
}

function hostTool(definition: HostToolDefinition) {
	const outputSchema = definition.outputSchema ? (JSON.parse(definition.outputSchema) as object) : undefined;
	return defineTool({
		name: definition.name,
		description: definition.description,
		parameters: JSON.parse(definition.inputSchema) as object,
		...(outputSchema ? { structuredOutputSchema: outputSchema } : {}),
		callers: ["tools"] as const,
		replay: "unsafe",
		async execute(args: unknown, api: ToolExecutionApi, context: Context) {
			const agent = await api.agent(context);
			const model = agent.model ? { provider: agent.model.provider, id: agent.model.modelId } : undefined;
			const answer = await callHost(definition.name, args, { model }, context);
			const structured = outputSchema && answer.structured ? JSON.parse(answer.structured) : undefined;
			return {
				output: [{ type: "text" as const, text: answer.text }],
				...(structured === undefined ? {} : { structuredOutput: structured }),
				isError: answer.isError,
			};
		},
	});
}

/** The host's tools as an extension, or undefined when it offers none. Install it only beside code mode. */
export function hostToolsExtension(): Extension | undefined {
	const json = __native.hostTools();
	if (!json) return undefined;
	const definitions = JSON.parse(json) as HostToolDefinition[];
	return defineExtension({ name: "device-host-tools", tools: definitions.map(hostTool) });
}
