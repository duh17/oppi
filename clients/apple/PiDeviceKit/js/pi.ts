// The device's Pi session: one Harness on one per-session SQLite store, the confined workspace as its environment,
// and the read/write/edit/ls/find/grep tools. Swift calls `globalThis.PiDevice` with JSON strings and gets promises
// of JSON strings.
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { anthropicMessagesApi } from "@earendil-works/pi-ai/api/anthropic-messages.lazy";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import {
	type Credential,
	type CredentialStore,
	createModels,
	createProvider,
	type Message,
	ModelsError,
	type MutableModels,
	type Provider,
} from "@earendil-works/pi-ai/models";
import { anthropicProvider } from "@earendil-works/pi-ai/providers/anthropic";
import { CompatSchemasByApi } from "@earendil-works/pi-ai/providers/compat-schema";
import { openaiProvider } from "@earendil-works/pi-ai/providers/openai";
import { openrouterProvider } from "@earendil-works/pi-ai/providers/openrouter";
import { compile } from "@earendil-works/pi-schema";
import {
	type FauxResponseStep,
	fauxAssistantMessage,
	fauxProvider,
	fauxText,
	fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import {
	AgentDoc,
	type AgentChange,
	DEFAULT_COMPACTION_POLICY,
	type Conversation,
	type ConversationView,
	createRegistry,
	defineExtension,
	type EntryRecord,
	Harness,
	InboxDoc,
	type InboxState,
	LiveDoc,
	type LiveState,
	section,
	type SubmissionId,
	UsageDoc,
} from "@earendil-works/pi-durable";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { createEditTool, createReadTool, createWriteTool } from "@earendil-works/pi-durable/tools";
// Not package exports: pi-ai loads OAuth flows through a variable import a bundle cannot follow, and this is the
// hook its own Bun binary uses to supply them statically. The ChatGPT flow's `node:http` and `node:crypto` are the
// host's (node-http.ts, node-crypto.ts; build-bundle.ts maps them).
import { registerBundledOAuthFlowLoaders } from "../../../../server/node_modules/@earendil-works/pi-ai/dist/auth/oauth/load.js";
import { openaiChatGPTOAuth } from "../../../../server/node_modules/@earendil-works/pi-ai/dist/auth/oauth/openai-chatgpt.js";
// The server's own nested-call and tool-fact projections, so codemode and other built-in tools reach the timeline in the same shape.
import {
	BUILTIN_INPUT_PRESENTATIONS,
	BUILTIN_OUTPUT_PRESENTATIONS,
	resolveOutputPresentation,
} from "../../../../server/src/mobile-renderer-facts.ts";
import { durableNestedCallsWith, liveNestedCallsWith } from "../../../../server/src/tool-nested-calls-core.ts";
// The server's Context panel code, run here as the server runs it for a durable session.
import { durableCacheMissHistory, readDurableHistoryEntries } from "../../../../server/src/cache-miss.ts";
import {
	buildDurableSessionStats,
	durableContextTokens,
	readDurablePromptRows,
} from "../../../../server/src/durable-session-stats.ts";
import type { PiMessage } from "../../../../server/src/pi-events.ts";
import { promptSectionText } from "../../../../server/src/prompt-sections.ts";
import { type CodemodeHostConfig, type CodemodeStatus, codemodeStatus, deviceCodemodeExtension } from "./codemode.ts";
import { ConfinedEnv } from "./env.ts";
import { validateFetchURL } from "./runtime.ts";
import { NativeSqliteDatabase } from "./sqlite.ts";
import { createFindTool, createGrepTool, createLsTool } from "./tools.ts";

const context = BACKGROUND_CONTEXT;

const unavailableFlow = () => {
	throw new Error("this OAuth flow is not bundled in PiDeviceKit");
};
registerBundledOAuthFlowLoaders({
	anthropic: unavailableFlow,
	openaiCodex: unavailableFlow,
	openaiChatGPT: () => openaiChatGPTOAuth,
	githubCopilot: unavailableFlow,
	googleAiUltra: unavailableFlow,
	openrouter: unavailableFlow,
	kimiCoding: unavailableFlow,
	meta: unavailableFlow,
	xai: unavailableFlow,
	radius: unavailableFlow,
} as unknown as Parameters<typeof registerBundledOAuthFlowLoaders>[0]);

function parseCredential(json: string | null | undefined): Credential | undefined {
	if (json === null || json === undefined || json === "") return undefined;
	let parsed: unknown;
	try {
		parsed = JSON.parse(json);
	} catch {
		throw new Error("credential provider returned invalid JSON");
	}
	const credential = parsed as Credential;
	if (!credential || typeof credential !== "object" || (credential.type !== "api_key" && credential.type !== "oauth")) {
		throw new Error("credential provider returned an unsupported credential");
	}
	return credential;
}

/** OAuth 2.0's `invalid_grant` (RFC 6749 §5.2) anywhere in an error's cause chain: the refresh token is dead. */
function isInvalidGrant(error: unknown): boolean {
	let current: unknown = error;
	for (let depth = 0; depth < 6 && current; depth += 1) {
		if (current instanceof Error && current.message.includes("invalid_grant")) return true;
		current = (current as { cause?: unknown }).cause;
	}
	return false;
}

/**
 * pi-ai's credential store over the host's (the app's Keychain). Reads go to the host per request. Writes run
 * under the host's per-provider lock, which every runtime of the app shares, so pi-ai's own OAuth refresh runs once
 * per provider however many sessions need it, and the rotated token is stored before any of them uses it.
 * A refresh the provider answers with `invalid_grant` deletes the credential under the same lock and fails with
 * "Sign in again".
 */
export class HostCredentialStore implements CredentialStore {
	constructor(
		private readonly providerName: (providerId: string) => string = (providerId) => providerId,
		private readonly onChange?: (providerId: string) => void,
	) {}

	async read(providerId: string): Promise<Credential | undefined> {
		const json = await new Promise<string | null>((resolve, reject) => {
			__native.credentialRead(providerId, (error, credentialJson) => {
				if (error) reject(new Error(error));
				else resolve(credentialJson);
			});
		});
		return parseCredential(json);
	}

	async list() {
		const json = await new Promise<string | null>((resolve, reject) => {
			__native.credentialList((error, listJson) => {
				if (error) reject(new Error(error));
				else resolve(listJson);
			});
		});
		return JSON.parse(json ?? "[]") as Array<{ providerId: string; type: Credential["type"] }>;
	}

	/**
	 * `signal` drops a call still waiting for the lock (a cancelled turn does not wait behind another's refresh).
	 * Once `fn` runs it finishes and its credential is stored: a refresh rotates the refresh token.
	 */
	async modify(
		providerId: string,
		fn: (current: Credential | undefined) => Promise<Credential | undefined>,
		options?: { signal?: AbortSignal },
	) {
		const signal = options?.signal;
		signal?.throwIfAborted();
		let failure: { error: unknown } | undefined;
		let changed = false;
		const stored = await new Promise<string | null>((resolve, reject) => {
			let started = false;
			let settled = false;
			const onAbort = () => {
				if (started || settled) return;
				settled = true;
				__native.credentialModifyCancel(call);
				reject(signal?.reason);
			};
			const call = __native.credentialModify(
				providerId,
				async (currentJson) => {
					// Aborted while the lock was on its way: keep the credential as it is.
					if (settled) return null;
					started = true;
					signal?.removeEventListener("abort", onAbort);
					try {
						const next = await fn(parseCredential(currentJson));
						if (next === undefined) return null;
						changed = true;
						return JSON.stringify(next);
					} catch (error) {
						failure = { error };
						if (!isInvalidGrant(error)) throw error;
						changed = true;
						return "";
					}
				},
				(error, storedJson) => {
					signal?.removeEventListener("abort", onAbort);
					if (settled) return;
					settled = true;
					if (error) reject(failure ? failure.error : new Error(error));
					else resolve(storedJson);
				},
			);
			signal?.addEventListener("abort", onAbort, { once: true });
		});
		if (changed) this.onChange?.(providerId);
		if (failure) {
			throw new ModelsError(
				"oauth",
				`Your ${this.providerName(providerId)} sign-in has ended. Sign in again in Model Providers.`,
				{ cause: failure.error },
			);
		}
		return parseCredential(stored);
	}

	async delete(providerId: string) {
		await new Promise<void>((resolve, reject) => {
			__native.credentialDelete(providerId, (error) => {
				if (error) reject(new Error(error));
				else resolve();
			});
		});
		this.onChange?.(providerId);
	}
}

// ── Client projection (mirrors server/src/durable-conversation-view.ts & durable-tool-result-content.ts) ──

type ToolDiagnostic = { readonly severity: "info" | "warn" | "error"; readonly message: string };

const CLIENT_MESSAGE_FIELDS = new Map<string, readonly string[]>([
	["user", ["role", "content", "timestamp"]],
	["assistant", ["role", "content", "timestamp", "stopReason", "errorMessage"]],
	["toolResult", ["role", "content", "timestamp", "toolCallId", "toolName", "isError", "details"]],
	["system", ["role", "timestamp"]],
]);

const CLIENT_BLOCK_FIELDS = new Map<string, readonly string[]>([
	["text", ["type", "text"]],
	["thinking", ["type", "thinking"]],
	["toolCall", ["type", "id", "name", "arguments"]],
	["image", ["type", "data", "mimeType", "attachment"]],
]);

function asRecord(value: unknown): Record<string, unknown> | undefined {
	return typeof value === "object" && value !== null && !Array.isArray(value)
		? (value as Record<string, unknown>)
		: undefined;
}

function pick(source: Record<string, unknown>, fields: readonly string[]): Record<string, unknown> {
	const picked: Record<string, unknown> = {};
	for (const field of fields) if (source[field] !== undefined) picked[field] = source[field];
	return picked;
}

function resolveToolArguments(block: Record<string, unknown>): Record<string, unknown> | undefined {
	if (block.arguments) return asRecord(block.arguments);
	if (typeof block.partialJson !== "string") return undefined;
	try {
		return asRecord(JSON.parse(block.partialJson));
	} catch {
		return undefined;
	}
}

function storedDiagnostics(data: unknown): ToolDiagnostic[] | undefined {
	const listed = (data as { diagnostics?: unknown } | null | undefined)?.diagnostics;
	if (!Array.isArray(listed) || listed.length === 0) return undefined;
	const diagnostics: ToolDiagnostic[] = [];
	for (const raw of listed) {
		const { severity, message } = (raw ?? {}) as { severity?: unknown; message?: unknown };
		if (severity !== "info" && severity !== "warn" && severity !== "error") return undefined;
		if (typeof message !== "string") return undefined;
		diagnostics.push({ severity, message });
	}
	return diagnostics;
}

function renderedDiagnostics(diagnostics: readonly ToolDiagnostic[]): string {
	const lines = diagnostics.map((diagnostic) => `[${diagnostic.severity}] ${diagnostic.message}`).join("\n");
	return `<harness>\n${lines}\n</harness>`;
}

function joinText(text: string, note: string): string {
	if (text === "") return note;
	return text.endsWith("\n") ? `${text}${note}` : `${text}\n${note}`;
}

function clientToolResult(message: Message, data: unknown): Message {
	if (message.role !== "toolResult") return message;
	const diagnostics = storedDiagnostics(data);
	if (!diagnostics) return message;
	const content = message.content;
	if (!Array.isArray(content) || content.length === 0) return message;
	const appended = content[content.length - 1];
	if (appended?.type !== "text" || appended.text !== renderedDiagnostics(diagnostics)) return message;
	const kept = content.slice(0, -1);
	const note = diagnostics
		.filter((diagnostic) => diagnostic.severity !== "info")
		.map((diagnostic) => diagnostic.message)
		.join("\n");
	if (note === "") return { ...message, content: kept };
	const tail = kept[kept.length - 1];
	if (tail?.type !== "text") return { ...message, content: [...kept, { type: "text", text: note }] };
	return { ...message, content: [...kept.slice(0, -1), { ...tail, text: joinText(tail.text, note) }] };
}

function projectBlock(block: unknown): unknown {
	const record = asRecord(block);
	const fields = typeof record?.type === "string" ? CLIENT_BLOCK_FIELDS.get(record.type) : undefined;
	if (!record || !fields) return block;
	const view = pick(record, fields);
	if (record.type !== "toolCall") return view;
	const args = resolveToolArguments(record);
	if (args === undefined) delete view.arguments;
	else view.arguments = args;
	return view;
}

function projectMessage(message: Message): Record<string, unknown> {
	const record = message as unknown as Record<string, unknown>;
	const fields = typeof record.role === "string" ? CLIENT_MESSAGE_FIELDS.get(record.role) : undefined;
	if (!fields) return record;
	const view = pick(record, fields);
	if (Array.isArray(view.content)) {
		view.content = view.content.map(projectBlock);
	}
	return view;
}

type ProjectedToolCallView = {
	inputPresentation?: unknown;
	outputPresentation?: unknown;
};

type ProjectedToolResultView = {
	nestedCalls?: unknown;
	outputPresentation?: unknown;
};

type ProjectedEntry = {
	id: number;
	kind: string;
	model?: Record<string, unknown>[];
	/** As the server's `ConversationEntryView.toolCalls`; the host merges its renderers' segments. */
	toolCalls?: Record<string, ProjectedToolCallView>;
	/** As the server's `ConversationEntryView.toolResult`; the host adds its renderers' presentation. */
	toolResult?: ProjectedToolResultView;
};

/** Nested calls carry no display metadata here: the device has no mobile renderer registry. */
const noNestedDisplay = () => undefined;

function toolCallFacts(name: string): ProjectedToolCallView | undefined {
	const inputPresentation = BUILTIN_INPUT_PRESENTATIONS[name];
	const outputPresentation = BUILTIN_OUTPUT_PRESENTATIONS[name];
	if (!inputPresentation && !outputPresentation) return undefined;
	return {
		...(inputPresentation ? { inputPresentation } : {}),
		...(outputPresentation ? { outputPresentation } : {}),
	};
}

function projectEntry(entry: EntryRecord): ProjectedEntry {
	const view: ProjectedEntry = { id: entry.id, kind: entry.kind };
	if (entry.model?.length) {
		view.model = entry.model.map((message) => projectMessage(clientToolResult(message, entry.data)));
		const toolCalls: Record<string, ProjectedToolCallView> = {};
		for (const message of entry.model) {
			if (message.role === "toolResult") {
				const nestedCalls = durableNestedCallsWith(message.toolCallId, message.details, noNestedDisplay);
				const outputPresentation = resolveOutputPresentation(
					BUILTIN_OUTPUT_PRESENTATIONS[message.toolName],
					message.details,
				);
				if (nestedCalls || outputPresentation) {
					view.toolResult = {
						...(nestedCalls ? { nestedCalls } : {}),
						...(outputPresentation ? { outputPresentation } : {}),
					};
				}
			} else if (message.role === "assistant" && Array.isArray(message.content)) {
				for (const block of message.content) {
					if (block.type !== "toolCall") continue;
					const facts = toolCallFacts(block.name);
					if (facts) toolCalls[block.id] = facts;
				}
			}
		}
		if (Object.keys(toolCalls).length > 0) view.toolCalls = toolCalls;
	}
	return view;
}

function projectLiveDoc(raw: unknown): Record<string, unknown> {
	const source = asRecord(raw) as (LiveState & Record<string, unknown>) | undefined;
	if (!source) return {};
	let live: Record<string, unknown> = source;
	if (source.nestedTools) {
		const { nestedTools, ...rest } = source;
		const nestedCalls = liveNestedCallsWith(nestedTools, noNestedDisplay);
		live = Object.keys(nestedCalls).length ? { ...rest, nestedCalls } : rest;
	}
	const toolCalls: Record<string, ProjectedToolCallView> = {};
	const generation = asRecord(live.generation);
	const message = generation ? asRecord(generation.message) : undefined;
	if (message && Array.isArray(message.content)) {
		for (const block of message.content) {
			const record = asRecord(block);
			if (record?.type !== "toolCall" || typeof record.id !== "string" || typeof record.name !== "string") continue;
			const facts = toolCallFacts(record.name);
			if (facts) toolCalls[record.id] = facts;
		}
	}
	if (Array.isArray(source.tools)) {
		for (const slot of source.tools) {
			const facts = toolCallFacts(slot.name);
			if (facts) toolCalls[slot.callId] = facts;
		}
	}
	if (generation && message) {
		live = {
			...live,
			generation: {
				...generation,
				message: projectMessage(message as unknown as Message),
			},
		};
	}
	if (Object.keys(toolCalls).length > 0) {
		live = { ...live, toolCalls };
	}
	return live;
}

function projectInboxDoc(raw: unknown): {
	steering: Array<{ id: string; message: string; createdAt: number }>;
	followUp: Array<{ id: string; message: string; createdAt: number }>;
} {
	const queue: {
		steering: Array<{ id: string; message: string; createdAt: number }>;
		followUp: Array<{ id: string; message: string; createdAt: number }>;
	} = { steering: [], followUp: [] };
	const items = (asRecord(raw) as InboxState | undefined)?.items ?? [];
	for (const item of items) {
		if (item.mode === "write") continue;
		const content = item.content;
		const text =
			typeof content === "string"
				? content
				: Array.isArray(content)
					? content.map((block) => (block.type === "text" ? block.text : "")).join("")
					: "";
		const entry = { id: String(item.id), message: text, createdAt: 0 };
		if (item.mode === "steer") queue.steering.push(entry);
		else queue.followUp.push(entry);
	}
	return queue;
}

function projectDocs(rawDocs: Record<string, unknown> | undefined): Record<string, unknown> {
	const out: Record<string, unknown> = {};
	if (!rawDocs) return out;
	if ("pi.live" in rawDocs) out["pi.live"] = projectLiveDoc(rawDocs["pi.live"]);
	if ("pi.inbox" in rawDocs) out["pi.inbox"] = projectInboxDoc(rawDocs["pi.inbox"]);
	if ("pi.agent" in rawDocs && rawDocs["pi.agent"] !== undefined) out["pi.agent"] = rawDocs["pi.agent"];
	if ("pi.usage" in rawDocs && rawDocs["pi.usage"] !== undefined) out["pi.usage"] = rawDocs["pi.usage"];
	return out;
}

// ── Runtime state (one Harness + one root conversation per store) ──

/** A scripted model step for offline runs; `hang` reports `faux-hang` to the host and never answers. */
type FauxStep =
	| { type: "text"; text: string }
	| { type: "toolCall"; name: string; arguments: Record<string, unknown>; id?: string }
	| { type: "hang" };

type CustomEndpointApi = "openai-completions" | "anthropic-messages";

type CustomEndpointModelConfig = {
	id: string;
	name?: string;
	contextWindow?: number;
	maxTokens?: number;
	reasoning?: boolean;
};

export type CustomEndpointConfig = {
	id: string;
	name: string;
	api: CustomEndpointApi;
	baseUrl: string;
	models: CustomEndpointModelConfig[];
	compat?: Record<string, unknown>;
};

/** The store and the workspace folder are the host's (`PiRuntime.Configuration`), not the script's. */
type OpenConfig = {
	model: { provider: string; modelId: string };
	/** Built-in provider ids enabled by the host; defaults to every bundled built-in provider. */
	providers?: string[];
	/** User-configured custom endpoints enabled by the host. */
	customEndpoints?: CustomEndpointConfig[];
	thinkingLevel?: AgentChange["thinkingLevel"];
	faux?: FauxStep[];
	baseUrl?: string;
	partialIntervalMs?: number;
	/** The workspace's instructions, appended to the system prompt as the server appends them. */
	workspacePrompt?: string;
};

type Session = {
	conversation: Conversation;
	watch: Awaited<ReturnType<Conversation["watch"]>>;
	firstPartialAt?: number;
	emittedEntries: Map<number, { raw: EntryRecord; json: string }>;
	lastDocsJson: Map<string, string>;
	/** The last `context` sent, so a view carries it only when it changed. */
	lastContextJson?: string;
};

let harness: Harness | undefined;
let activeModels: MutableModels | undefined;
let customEndpoints: CustomEndpointRegistry | undefined;
let openConfig: OpenConfig | undefined;
let rootSession: Session | undefined;
// Read on every request, so a change reaches the model on its next one.
let workspacePrompt: string | undefined;
let codemodeState: CodemodeStatus = { available: false, reason: "PiDevice.open has not run" };

function fauxStep(step: FauxStep): FauxResponseStep {
	switch (step.type) {
		case "text":
			return fauxAssistantMessage(fauxText(step.text));
		case "toolCall":
			return fauxAssistantMessage(fauxToolCall(step.name, step.arguments, { id: step.id }), { stopReason: "toolUse" });
		case "hang":
			return () => {
				__native.emit("faux-hang", "{}");
				return new Promise(() => {});
			};
	}
}

function requireHarness(): Harness {
	if (!harness || !openConfig) throw new Error("PiDevice.open has not run");
	return harness;
}

function emitIncrementalView(session: Session, value: ConversationView): void {
	const changedEntries: ProjectedEntry[] = [];
	for (const entry of value.entries) {
		const prev = session.emittedEntries.get(entry.id);
		if (prev && prev.raw === entry) continue;
		const projected = projectEntry(entry);
		const json = JSON.stringify(projected);
		if (prev && prev.json === json) {
			session.emittedEntries.set(entry.id, { raw: entry, json });
			continue;
		}
		session.emittedEntries.set(entry.id, { raw: entry, json });
		changedEntries.push(projected);
	}

	const projectedDocs = projectDocs(value.docs as Record<string, unknown>);
	const changedDocs: Record<string, unknown> = {};
	let hasDocChanges = false;
	for (const [kind, docValue] of Object.entries(projectedDocs)) {
		const json = JSON.stringify(docValue);
		if (session.lastDocsJson.get(kind) === json) continue;
		session.lastDocsJson.set(kind, json);
		changedDocs[kind] = docValue;
		hasDocChanges = true;
	}

	// The context's size moves with entries; its window with the model in `pi.agent`.
	let changedContext: ContextUsage | undefined;
	if (changedEntries.length > 0 || "pi.agent" in changedDocs) {
		const usage = contextUsage(value.entries, value.docs["pi.agent"]);
		const json = JSON.stringify(usage);
		if (session.lastContextJson !== json) {
			session.lastContextJson = json;
			changedContext = usage;
		}
	}

	if (changedEntries.length === 0 && !hasDocChanges && !changedContext) return;

	const payload: Record<string, unknown> = {
		conversationId: session.conversation.id,
		before: value.before,
	};
	if (changedEntries.length > 0) payload.entries = changedEntries;
	if (hasDocChanges) payload.docs = changedDocs;
	if (changedContext) payload.context = changedContext;
	__native.emit("view", JSON.stringify(payload));
}

function seedViewState(session: Session, value: ConversationView): void {
	for (const entry of value.entries) {
		const projected = projectEntry(entry);
		session.emittedEntries.set(entry.id, { raw: entry, json: JSON.stringify(projected) });
	}
	const projectedDocs = projectDocs(value.docs as Record<string, unknown>);
	for (const [kind, docValue] of Object.entries(projectedDocs)) {
		session.lastDocsJson.set(kind, JSON.stringify(docValue));
	}
	session.lastContextJson = JSON.stringify(contextUsage(value.entries, value.docs["pi.agent"]));
}

/** The session row's context usage: the model's window, and the context's size as the server estimates it. */
type ContextUsage = { window?: number; tokens: number };

function contextUsage(entries: readonly EntryRecord[], agentDoc: unknown): ContextUsage {
	const model = asRecord(asRecord(agentDoc)?.model);
	const provider = typeof model?.provider === "string" ? model.provider : openConfig?.model.provider;
	const modelId = typeof model?.modelId === "string" ? model.modelId : openConfig?.model.modelId;
	const window = provider && modelId ? activeModels?.getModel(provider, modelId)?.contextWindow : undefined;
	return { ...(window ? { window } : {}), tokens: durableContextTokens(entries) };
}

function watchValue(session: Session, value: ConversationView): void {
	if (session.firstPartialAt === undefined) {
		const partial = (value.docs as { "pi.live"?: { generation?: { message?: { content?: unknown[] } } } })["pi.live"]
			?.generation?.message;
		if (partial?.content?.length) {
			session.firstPartialAt = performance.now();
			__native.emit("first-partial", JSON.stringify({ conversationId: session.conversation.id, at: session.firstPartialAt }));
		}
	}
	emitIncrementalView(session, value);
}

async function ensureRoot(): Promise<Session> {
	if (rootSession) return rootSession;
	const active = requireHarness();
	const agentConfig: { model: OpenConfig["model"]; cwd: string; thinkingLevel?: NonNullable<OpenConfig["thinkingLevel"]> } = {
		model: openConfig!.model,
		cwd: __native.fsRoot(),
	};
	if (openConfig!.thinkingLevel) {
		agentConfig.thinkingLevel = openConfig!.thinkingLevel;
	}
	const conversation = await active.root(context, { agent: agentConfig });
	const watch = await conversation.watch(context, { min: 100, max: 200 });
	const session: Session = {
		conversation,
		watch,
		emittedEntries: new Map(),
		lastDocsJson: new Map(),
	};
	rootSession = session;
	// Seed dedupe state from the initial watch snapshot without emitting a synthetic "view" event;
	// callers read initial state via `snapshot()`, and only subsequent watch deltas emit "view".
	seedViewState(session, watch.value);
	watch.start(async (call) => {
		if (call.kind !== "value") return;
		watchValue(session, call.value);
	});
	return session;
}

const Workspace = defineExtension({
	name: "device-workspace",
	sections: [
		section("workspace", (input) =>
			input.env ? `Your files live in ${input.env.cwd}. Use paths relative to it; nothing outside it exists.` : undefined,
		),
		section("workspace-prompt", () => workspacePrompt, { tag: false }),
	],
	tools: [
		createReadTool(),
		createWriteTool(),
		createEditTool(),
		createLsTool(),
		createFindTool(),
		createGrepTool(),
	],
});

type BuiltInProvider = ReturnType<typeof anthropicProvider>;

/** Providers whose sign-in flow this bundle runs; every other built-in offers its API key only. */
const DEVICE_SIGN_IN_PROVIDERS = new Set(["openai"]);

function deviceProvider(factory: () => BuiltInProvider): () => BuiltInProvider {
	return () => {
		const provider = factory();
		if (!provider.auth.oauth || DEVICE_SIGN_IN_PROVIDERS.has(provider.id)) return provider;
		return { ...provider, auth: { apiKey: provider.auth.apiKey } } as BuiltInProvider;
	};
}

export const BUILT_IN_PROVIDERS: Record<string, () => BuiltInProvider> = {
	anthropic: deviceProvider(anthropicProvider),
	openai: deviceProvider(openaiProvider),
	openrouter: deviceProvider(openrouterProvider),
};

const compatValidators = {
	"openai-completions": compile(CompatSchemasByApi["openai-completions"]),
	"anthropic-messages": compile(CompatSchemasByApi["anthropic-messages"]),
};

function validateCustomEndpointCompat(api: CustomEndpointApi, compat: unknown, endpointId: string): Record<string, unknown> | undefined {
	if (compat === undefined || compat === null) return undefined;
	const record = asRecord(compat);
	if (!record) {
		throw new Error(`Custom endpoint "${endpointId}": compat must be a JSON object`);
	}
	const result = compatValidators[api].validate(record);
	if (!result.ok) {
		const first = result.errors[0];
		const path = first?.path ? `${first.path}: ` : "";
		throw new Error(`Custom endpoint "${endpointId}" compat is invalid (${path}${first?.message ?? "schema validation failed"})`);
	}
	return record;
}

function buildCustomEndpointProvider(endpoint: CustomEndpointConfig): Provider {
	const id = typeof endpoint.id === "string" ? endpoint.id.trim() : "";
	if (!id) throw new Error("Custom endpoint id is required");
	if (Object.hasOwn(BUILT_IN_PROVIDERS, id) || id === "faux" || id === "probe") {
		throw new Error(`Custom endpoint id "${id}" conflicts with a reserved provider`);
	}
	if (endpoint.api !== "openai-completions" && endpoint.api !== "anthropic-messages") {
		throw new Error(`Custom endpoint "${id}": unsupported api "${String(endpoint.api)}"`);
	}
	const baseUrl = typeof endpoint.baseUrl === "string" ? endpoint.baseUrl.trim() : "";
	const urlCheck = validateFetchURL(baseUrl);
	if (!urlCheck.ok) {
		throw new Error(`Custom endpoint "${id}": ${urlCheck.message}`);
	}
	if (!Array.isArray(endpoint.models) || endpoint.models.length === 0) {
		throw new Error(`Custom endpoint "${id}": at least one model is required`);
	}
	const compat = validateCustomEndpointCompat(endpoint.api, endpoint.compat, id);
	const hasThinkingCompat = Boolean(
		compat && (compat.thinkingFormat || compat.chatTemplateKwargs || compat.forceAdaptiveThinking),
	);
	const displayName = (typeof endpoint.name === "string" && endpoint.name.trim()) || id;
	const models = endpoint.models.map((entry) => {
		const modelId = typeof entry.id === "string" ? entry.id.trim() : "";
		if (!modelId) throw new Error(`Custom endpoint "${id}": model id is required`);
		return {
			id: modelId,
			name: (typeof entry.name === "string" && entry.name.trim()) || modelId,
			api: endpoint.api,
			provider: id,
			baseUrl,
			reasoning: entry.reasoning ?? hasThinkingCompat,
			input: ["text"] as ("text" | "image")[],
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow: typeof entry.contextWindow === "number" && entry.contextWindow > 0 ? entry.contextWindow : 128_000,
			maxTokens: typeof entry.maxTokens === "number" && entry.maxTokens > 0 ? entry.maxTokens : 16_384,
			...(compat ? { compat } : {}),
		};
	});

	const apiMap =
		endpoint.api === "openai-completions"
			? { "openai-completions": openAICompletionsApi() }
			: { "anthropic-messages": anthropicMessagesApi() };

	return createProvider({
		id,
		name: displayName,
		baseUrl,
		auth: {
			apiKey: {
				name: `${displayName} API key`,
				login: async (interaction) => {
					const key = await interaction.prompt({ type: "secret", message: `Enter ${displayName} API key` });
					return { type: "api_key", key };
				},
				resolve: async ({ credential }) => {
					const key = credential?.key?.trim();
					if (key) return { auth: { apiKey: key }, source: "API key" };
					return { auth: { apiKey: "not-needed" }, source: "No key" };
				},
			},
		},
		models,
		api: apiMap,
	} as Parameters<typeof createProvider>[0]);
}

/** The custom endpoints registered on one `Models`, and why any others were skipped. */
export class CustomEndpointRegistry {
	ids = new Set<string>();
	failed = new Map<string, string>();

	/** Replaces the registered endpoints with `endpoints`. */
	apply(models: MutableModels, endpoints: CustomEndpointConfig[] | undefined): void {
		const next = applyCustomEndpoints(models, endpoints, this.ids);
		this.ids = next.ids;
		this.failed = next.failed;
	}
}

function applyCustomEndpoints(
	models: MutableModels,
	endpoints: CustomEndpointConfig[] | undefined,
	registeredIds: ReadonlySet<string>,
): { ids: Set<string>; failed: Map<string, string> } {
	const nextProviders: Provider[] = [];
	const nextIds = new Set<string>();
	const nextFailed = new Map<string, string>();
	for (const endpoint of endpoints ?? []) {
		const rawId = typeof endpoint?.id === "string" ? endpoint.id.trim() : "";
		try {
			const provider = buildCustomEndpointProvider(endpoint);
			nextProviders.push(provider);
			nextIds.add(provider.id);
			nextFailed.delete(provider.id);
		} catch (error) {
			const message = error instanceof Error ? error.message : String(error);
			console.warn(`Skipping invalid custom endpoint${rawId ? ` "${rawId}"` : ""}: ${message}`);
			if (rawId) {
				nextFailed.set(rawId, message);
			}
		}
	}
	for (const existingId of registeredIds) {
		if (!nextIds.has(existingId)) {
			models.deleteProvider(existingId);
		}
	}
	for (const provider of nextProviders) {
		models.setProvider(provider);
	}
	return { ids: nextIds, failed: nextFailed };
}

function configuredProvider(base: BuiltInProvider, baseUrl: string | undefined): BuiltInProvider {
	if (!baseUrl) return base;
	return {
		...base,
		baseUrl,
		getModels: () => base.getModels().map((model) => ({ ...model, baseUrl })),
		...(base.getAllModels
			? { getAllModels: () => base.getAllModels!().map((model) => ({ ...model, baseUrl })) }
			: {}),
	} as BuiltInProvider;
}

/** A `Models` over the host's credentials with the given built-in providers (every one when none is named). */
export function createDeviceModels(
	providerIds: readonly string[] | undefined,
	baseUrl: string | undefined,
	onCredentialChange?: (providerId: string) => void,
): MutableModels {
	let models: MutableModels | undefined;
	const credentials = new HostCredentialStore(
		(providerId) => models?.getProvider(providerId)?.name ?? providerId,
		onCredentialChange,
	);
	models = createModels({
		credentials,
		authContext: { env: async () => undefined, fileExists: async () => false },
	});
	const enabled = providerIds && providerIds.length > 0 ? providerIds : Object.keys(BUILT_IN_PROVIDERS);
	for (const providerId of enabled) {
		const factory = Object.hasOwn(BUILT_IN_PROVIDERS, providerId) ? BUILT_IN_PROVIDERS[providerId] : undefined;
		if (!factory) throw new Error(`Unknown built-in provider: ${providerId}`);
		models.setProvider(configuredProvider(factory(), baseUrl));
	}
	return models;
}

async function open(json: string): Promise<string> {
	if (harness) throw new Error("PiDevice is already open");
	const config = JSON.parse(json) as OpenConfig;
	const models = createDeviceModels(config.providers, config.baseUrl);
	customEndpoints = new CustomEndpointRegistry();
	if (config.customEndpoints?.length) {
		customEndpoints.apply(models, config.customEndpoints);
	}
	if (config.faux) {
		const faux = fauxProvider({ provider: "faux", models: [{ id: config.model.modelId }] });
		faux.setResponses(config.faux.map(fauxStep));
		models.setProvider(faux.provider);
	}
	const registry = createRegistry();
	registry.install(Workspace);
	const codemodeJson = __native.codemodeConfig();
	const codemodeConfig = codemodeJson ? (JSON.parse(codemodeJson) as CodemodeHostConfig) : null;
	codemodeState = codemodeStatus(codemodeConfig);
	if (codemodeState.available && codemodeConfig) registry.install(deviceCodemodeExtension(codemodeConfig));
	const openedStorage = await SqliteStorage.open(new NativeSqliteDatabase());
	const opened = await Harness.open(
		openedStorage,
		{
			models,
			registry,
			env: () => new ConfinedEnv(),
			settings: {
				retry: { enabled: true, maxRetries: 3, baseDelayMs: 10 },
				progress: { partialIntervalMs: config.partialIntervalMs ?? 100 },
			},
			onReport: (report) => console.warn(`pi-durable report ${report.kind}: ${String(report.error)}`),
		},
		context,
	);
	harness = opened;
	activeModels = models;
	openConfig = config;
	rootSession = undefined;
	workspacePrompt = config.workspacePrompt || undefined;
	return "{}";
}

/** Replaces the registered custom endpoints on an open session runtime. */
async function setCustomEndpoints(json: string): Promise<string> {
	requireHarness();
	if (!activeModels) throw new Error("PiDevice.open has not run");
	const endpoints = JSON.parse(json) as CustomEndpointConfig[];
	if (!Array.isArray(endpoints)) throw new Error("customEndpoints must be an array");
	customEndpoints ??= new CustomEndpointRegistry();
	customEndpoints.apply(activeModels, endpoints);
	return "{}";
}

/** Replaces the workspace's instructions; an empty text removes them. */
async function setWorkspacePrompt(text: string): Promise<string> {
	requireHarness();
	workspacePrompt = text || undefined;
	return "{}";
}

async function snapshot(): Promise<string> {
	const session = await ensureRoot();
	const active = requireHarness();
	const ctx = await session.conversation.context(context);
	const [live, inbox, agent, usage] = await Promise.all([
		active.snapshot(LiveDoc, session.conversation.id, context),
		active.snapshot(InboxDoc, session.conversation.id, context),
		active.snapshot(AgentDoc, session.conversation.id, context),
		active.snapshot(UsageDoc, session.conversation.id, context),
	]);
	const entries = ctx.entries.map((entry) => {
		const projected = projectEntry(entry);
		session.emittedEntries.set(entry.id, { raw: entry, json: JSON.stringify(projected) });
		return projected;
	});
	const docs = {
		"pi.live": projectLiveDoc(live ?? {}),
		"pi.inbox": projectInboxDoc(inbox ?? { items: [] }),
		...(agent !== undefined ? { "pi.agent": agent } : {}),
		...(usage !== undefined ? { "pi.usage": usage } : {}),
	};
	for (const [kind, docValue] of Object.entries(docs)) {
		session.lastDocsJson.set(kind, JSON.stringify(docValue));
	}
	const usageNow = contextUsage(ctx.entries, agent);
	session.lastContextJson = JSON.stringify(usageNow);
	return JSON.stringify({
		id: session.conversation.id,
		head: ctx.head?.id ?? 0,
		entries,
		docs,
		context: usageNow,
	});
}

async function submit(text: string, requestId: string, whenBusy?: string): Promise<string> {
	const session = await ensureRoot();
	const agent = await requireHarness().snapshot(AgentDoc, session.conversation.id, context);
	const activeProvider =
		(agent as { model?: { provider?: string } } | undefined)?.model?.provider ?? openConfig?.model.provider;
	if (activeProvider) {
		const endpointError = customEndpoints?.failed.get(activeProvider);
		if (endpointError) {
			throw new Error(endpointError);
		}
	}
	session.firstPartialAt = undefined;
	const at = performance.now();
	const mode = whenBusy === "steer" || whenBusy === "followUp" || whenBusy === "reject" ? whenBusy : undefined;
	const submission = await session.conversation.submit(
		{ type: "input", content: text, requestId, ...(mode ? { whenBusy: mode } : {}) },
		context,
	);
	return JSON.stringify({ submissionId: String(submission.id), at });
}

async function abort(): Promise<string> {
	const session = await ensureRoot();
	await session.conversation.abort(context, { background: true });
	return "{}";
}

async function configure(json: string): Promise<string> {
	const session = await ensureRoot();
	const change = JSON.parse(json) as AgentChange;
	await session.conversation.configure(change, context);
	return "{}";
}

async function wait(submissionId: string): Promise<string> {
	const session = await ensureRoot();
	const submission = await requireHarness().submission(Number(submissionId) as SubmissionId, context);
	if (!submission) throw new Error(`no submission ${submissionId}`);
	const settled = await submission.wait(context);
	let error: string | undefined;
	if (settled.status === "unanswered") {
		const page = await session.conversation.entries({ order: "descending" }, 20, undefined, context);
		for (const entry of page.items) {
			const message = entry.model?.find((item) => (item as { errorMessage?: string }).errorMessage) as
				| { errorMessage?: string }
				| undefined;
			if (message?.errorMessage) {
				error = message.errorMessage;
				break;
			}
		}
	}
	return JSON.stringify({
		status: settled.status,
		reason: settled.status === "unanswered" ? settled.reason : undefined,
		error,
	});
}

function entryText(entry: EntryRecord): string {
	const parts: string[] = [];
	for (const message of entry.model ?? []) {
		const content = (message as { content?: unknown }).content;
		if (typeof content === "string") parts.push(content);
		else if (Array.isArray(content)) {
			for (const block of content as { type: string; text?: string; name?: string }[]) {
				if (block.type === "text" && block.text) parts.push(block.text);
				if (block.type === "toolCall" && block.name) parts.push(`[toolCall ${block.name}]`);
			}
		}
	}
	return parts.join("\n");
}

/** The root transcript, oldest first, as `{ kind, text, isError? }`. */
async function transcript(): Promise<string> {
	const session = await ensureRoot();
	const ctx = await session.conversation.context(context);
	return JSON.stringify(
		ctx.entries.map((entry) => ({
			kind: entry.kind,
			text: entryText(entry),
			isError: entry.model?.some((message) => (message as { isError?: boolean }).isError === true) || undefined,
		})),
	);
}

async function resume(): Promise<string> {
	await ensureRoot();
	requireHarness().resume();
	return "{}";
}

async function close(): Promise<string> {
	const active = requireHarness();
	if (rootSession) {
		rootSession.watch.stop();
		rootSession = undefined;
	}
	harness = undefined;
	activeModels = undefined;
	customEndpoints = undefined;
	openConfig = undefined;
	workspacePrompt = undefined;
	await active.close(context);
	return "{}";
}

// ── Session commands: the server's handlers for the ones this runtime runs ──

/** What the server's Context panel code reads of a durable session; this device has no Agents, AGENTS files, Skills, appends or MCP. */
function promptRowsTarget(session: Session) {
	return {
		harness: requireHarness(),
		conversation: session.conversation,
		// No extension registers a provider that streams itself here, so none reports its prompt.
		modelRuntime: { getRegisteredProviderConfig: () => undefined },
		resources: { appends: [], contextFiles: [], skills: [] },
		addendumParts: () => [],
	};
}

type SessionCommand = { type: string; [field: string]: unknown };

/**
 * The session commands this runtime runs, by client command type, each answering the `data` of the server's
 * `command_result`. `PiDeviceSessionCommands.forwarded` (Swift) lists the same names.
 */
const SESSION_COMMANDS: Record<string, (command: SessionCommand, sessionId: string) => Promise<unknown>> = {
	get_session_stats: async (_command, sessionId) => {
		const session = await ensureRoot();
		const active = requireHarness();
		const models = activeModels;
		const entries = (await session.conversation.context(context)).entries;
		return buildDurableSessionStats({
			...promptRowsTarget(session),
			sessionId,
			entries,
			messages: entries.flatMap((entry) => entry.model ?? []) as PiMessage[],
			usage: await active.snapshot(UsageDoc, session.conversation.id, context),
			registry: { find: (provider, modelId) => models?.getModel(provider, modelId) },
			cacheMissHistory: durableCacheMissHistory(await readDurableHistoryEntries(session.conversation)).history,
			// The device's Harness sets no compaction settings, so it compacts by pi-durable's defaults.
			compaction: {
				enabled: DEFAULT_COMPACTION_POLICY.enabled,
				reserveTokens: DEFAULT_COMPACTION_POLICY.reserveTokens,
			},
		});
	},
	get_prompt_section: async (command) => {
		if (typeof command.key !== "string" || !command.key.trim()) throw new Error("get_prompt_section needs a key");
		const session = await ensureRoot();
		const agent = await session.conversation.agent(context);
		const entries = (await session.conversation.context(context)).entries;
		const { rows } = await readDurablePromptRows(promptRowsTarget(session), entries, agent);
		return promptSectionText(rows, command.key.trim());
	},
};

/** Runs one client command frame (JSON) of session `sessionId`; answers its result `data` as JSON. */
async function command(json: string, sessionId: string): Promise<string> {
	const frame = JSON.parse(json) as SessionCommand;
	const handler = Object.hasOwn(SESSION_COMMANDS, frame.type) ? SESSION_COMMANDS[frame.type] : undefined;
	if (!handler) throw new Error("Command not supported on this device");
	return JSON.stringify((await handler(frame, sessionId)) ?? null);
}

/** The command types `command` runs. */
async function commands(): Promise<string> {
	return JSON.stringify(Object.keys(SESSION_COMMANDS));
}

async function providerModels(providerId: string): Promise<string> {
	const factory = Object.hasOwn(BUILT_IN_PROVIDERS, providerId) ? BUILT_IN_PROVIDERS[providerId] : undefined;
	if (!factory) throw new Error(`Unknown built-in provider: ${providerId}`);
	const ids = factory()
		.getModels()
		.map((model) => model.id);
	return JSON.stringify(ids);
}

async function anthropicModels(): Promise<string> {
	return providerModels("anthropic");
}

/** Whether this session offers `codemode`, and why not (`{ available, reason? }`). */
async function codemode(): Promise<string> {
	return JSON.stringify(codemodeState);
}

// Internal test API only; not part of PiDevice and not reachable through agent tools.
(globalThis as Record<string, unknown>).__PiDeviceInternal = { SqliteDatabase: NativeSqliteDatabase };
globalThis.PiDevice = {
	open,
	snapshot,
	submit,
	abort,
	configure,
	setWorkspacePrompt,
	setCustomEndpoints,
	wait,
	transcript,
	resume,
	close,
	anthropicModels,
	providerModels,
	codemodeStatus: codemode,
	command,
	commands,
};
