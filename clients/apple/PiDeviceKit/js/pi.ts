// The device's Pi session: one Harness on one per-session SQLite store, the confined workspace as its environment,
// the read/write/edit/ls/find/grep tools, and the system prompt in the server's sections: this runtime's own base
// prompt (prompt.ts), the workspace's AGENTS file, and the workspace's instructions as Oppi's append. Swift calls `globalThis.PiDevice` with JSON strings and gets promises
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
	createRegistry,
	defineExtension,
	type EntryRecord,
	Harness,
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
// The server's Context panel code, run here as the server runs it for a durable session.
import { durableCacheMissHistory, readDurableHistoryEntries } from "../../../../server/src/cache-miss.ts";
import { buildDurableSessionStats, readDurablePromptRows } from "../../../../server/src/durable-session-stats.ts";
import { asRecord } from "../../../../server/src/json-shape.ts";
import type { OppiAppend } from "../../../../server/src/oppi-docs.ts";
import type { PiMessage } from "../../../../server/src/pi-events.ts";
import {
	CONTEXT_FILE_NAMES,
	type ContextFile,
	renderProjectContext,
} from "../../../../server/src/project-context-files.ts";
import { promptSectionText } from "../../../../server/src/prompt-sections.ts";
import {
	type CodemodeHostConfig,
	type CodemodeStatus,
	codemodeStatus,
	deviceCodemodeExtension,
	scriptOnlyTools,
} from "./codemode.ts";
import { ConfinedEnv } from "./env.ts";
import { connectMcpServer, type DeviceMcpConnection, inProcessMcpServers } from "./mcp.ts";
import { RUNTIME_RULES, runtimePreamble, runtimeTools } from "./prompt.ts";
import { validateFetchURL } from "./runtime.ts";
import { DeviceSessionStream } from "./session-stream.ts";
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

// ── Runtime state (one Harness + one root conversation per store) ──

/** A scripted model step for offline runs; `hang` reports `faux-hang` to the host and answers only a stop. */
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
	/** What the prompt calls this device ("iPhone", "iPad"); iPhone when unset. */
	device?: string;
	/** The host's session id, which the session's frames are translated for. */
	sessionId?: string;
};

/** The Harness's model-request retries, which the classic `auto_retry_start` reports too. */
const RETRY = { enabled: true, maxRetries: 3, baseDelayMs: 10 };

type Session = {
	conversation: Conversation;
	stream: DeviceSessionStream;
	/** Set by the run's first streamed answer since the last submit (`first-partial`). */
	firstPartialAt?: number;
};

let harness: Harness | undefined;
let activeModels: MutableModels | undefined;
let customEndpoints: CustomEndpointRegistry | undefined;
let openConfig: OpenConfig | undefined;
let rootSession: Promise<Session> | undefined;
// Read on every request, so a change reaches the model on its next one.
let workspacePrompt: string | undefined;
// The workspace's AGENTS file, read again when the root opens and before each submit.
let contextFiles: ContextFile[] = [];
let codemodeLimits: CodemodeHostConfig | undefined;
/** The session's connected MCP servers, closed with it. */
let mcpConnections: DeviceMcpConnection[] = [];
let codemodeState: CodemodeStatus = { available: false, reason: "PiDevice.open has not run" };

/** Largest AGENTS file the prompt takes; a larger one is left out, as a server sandbox leaves it out. */
const CONTEXT_FILE_MAX_BYTES = 1024 * 1024;

/**
 * The first of Pi's context-file names at the workspace root that opens as a regular file, as a server sandbox finds
 * it: a link is followed while its target stays in the workspace. Reading stops past the size limit, so a file that
 * grows while it is read is still left out.
 */
async function readContextFiles(): Promise<ContextFile[]> {
	const env = new ConfinedEnv();
	for (const name of CONTEXT_FILE_NAMES) {
		const opened = await env.openBinaryReader(name, undefined, context);
		if (!opened.ok) continue;
		const bytes = await opened.value.read(0, CONTEXT_FILE_MAX_BYTES + 1);
		await opened.value.close();
		if (!bytes.ok) continue;
		if (bytes.value.length > CONTEXT_FILE_MAX_BYTES) {
			console.warn(`Skipping ${name}: larger than ${CONTEXT_FILE_MAX_BYTES} bytes`);
			continue;
		}
		const path = await env.absolutePath(name, context);
		if (path.ok) return [{ path: path.value, content: new TextDecoder().decode(bytes.value) }];
	}
	return [];
}

/** Oppi's appends on this device: the workspace's instructions. */
function oppiAppends(): OppiAppend[] {
	return workspacePrompt ? [{ part: "workspace", text: workspacePrompt }] : [];
}

function fauxStep(step: FauxStep): FauxResponseStep {
	switch (step.type) {
		case "text":
			return fauxAssistantMessage(fauxText(step.text));
		case "toolCall":
			return fauxAssistantMessage(fauxToolCall(step.name, step.arguments, { id: step.id }), { stopReason: "toolUse" });
		case "hang":
			// Answers only a stop, as a provider's request ends when the run is aborted.
			return (_context, options) => {
				__native.emit("faux-hang", "{}");
				return new Promise((resolve) =>
					options?.signal?.addEventListener(
						"abort",
						() => resolve(fauxAssistantMessage("", { stopReason: "aborted" })),
						{ once: true },
					),
				);
			};
	}
}

function requireHarness(): Harness {
	if (!harness || !openConfig) throw new Error("PiDevice.open has not run");
	return harness;
}

/**
 * The root conversation and its session stream, which sends the host the session's frames (`frames`, and
 * `conversation` for one socket), its run starts and settlements (`run`) and its record's facts (`facts`).
 */
function ensureRoot(): Promise<Session> {
	rootSession ??= openRoot();
	return rootSession;
}

async function openRoot(): Promise<Session> {
	const active = requireHarness();
	const config = openConfig!;
	const agentConfig: { model: OpenConfig["model"]; cwd: string; thinkingLevel?: NonNullable<OpenConfig["thinkingLevel"]> } = {
		model: config.model,
		cwd: __native.fsRoot(),
	};
	if (config.thinkingLevel) {
		agentConfig.thinkingLevel = config.thinkingLevel;
	}
	const conversation = await active.root(context, { agent: agentConfig });
	// A run this open resumes sends the file as it is now.
	contextFiles = await readContextFiles();
	const session: Partial<Session> & { conversation: Conversation } = { conversation };
	session.stream = await DeviceSessionStream.open({
		harness: active,
		conversation,
		sessionId: config.sessionId ?? "device",
		context,
		maxRetries: RETRY.maxRetries,
		contextWindow: (provider, modelId) => activeModels?.getModel(provider, modelId)?.contextWindow,
		host: {
			frames: (frames) => __native.emit("frames", JSON.stringify({ frames })),
			conversation: (socket, generation, frame) =>
				__native.emit("conversation", JSON.stringify({ socket, generation, frame })),
			run: (state) => __native.emit("run", JSON.stringify(state)),
			facts: (facts) => __native.emit("facts", JSON.stringify(facts)),
			streamed: () => {
				if (session.firstPartialAt !== undefined) return;
				session.firstPartialAt = performance.now();
				__native.emit("first-partial", JSON.stringify({ conversationId: conversation.id, at: session.firstPartialAt }));
			},
		},
	});
	return session as Session;
}

/**
 * The workspace tools and the prompt, in the server's section order (`PROMPT_SECTIONS`) and keys, so the server's
 * Context panel code reads them as it reads a server session's.
 */
const Workspace = defineExtension({
	name: "device-workspace",
	sections: [
		section("preamble", () => runtimePreamble(openConfig?.device ?? "iPhone"), { tag: false }),
		section("tools", (input) => runtimeTools(input.agent.tools, codemodeLimits)),
		section("rules", () => RUNTIME_RULES),
		section("project_context", () => renderProjectContext(contextFiles)),
		section("oppi_append", () => {
			const appends = oppiAppends();
			return appends.length > 0 ? appends.map((append) => append.text).join("\n\n") : undefined;
		}),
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
	const codemodeJson = __native.codemodeConfig();
	const codemodeConfig = codemodeJson ? (JSON.parse(codemodeJson) as CodemodeHostConfig) : null;
	codemodeState = codemodeStatus(codemodeConfig);
	codemodeLimits = codemodeState.available && codemodeConfig ? codemodeConfig : undefined;
	if (codemodeLimits) {
		// With code mode, every tool but the direct ones is script-only; without it, every tool is offered directly.
		registry.install(scriptOnlyTools(Workspace));
		registry.install(deviceCodemodeExtension(codemodeLimits));
		// MCP servers' tools exist only where code mode runs, and only scripts call them.
		const connected = await Promise.all(inProcessMcpServers().map(connectMcpServer));
		mcpConnections = connected.filter((connection) => connection !== undefined);
		for (const connection of mcpConnections) registry.install(scriptOnlyTools(connection.extension));
	} else {
		registry.install(Workspace);
	}
	const openedStorage = await SqliteStorage.open(new NativeSqliteDatabase());
	const opened = await Harness.open(
		openedStorage,
		{
			models,
			registry,
			env: () => new ConfinedEnv(),
			settings: {
				retry: RETRY,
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

/** The `snapshot` frame a fresh attach gets now, and the session record's facts: `{ frame, facts }`. */
async function snapshot(): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify({ frame: await session.stream.snapshot(), facts: session.stream.facts() });
}

/**
 * Every entry of the conversation, oldest first, as its conversation stream shows them, and the session record's
 * facts: `{ entries, facts }`.
 */
async function entries(): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify({ entries: await session.stream.entries(), facts: session.stream.facts() });
}

/** The queue as `get_queue` answers it: `{ steering, followUp }`. */
async function queue(): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify(await session.stream.queue());
}

/**
 * Attaches socket `socket` with a client `attach` frame (JSON); answers its first frame. Its later frames carry
 * `generation`, the host's number for this attach.
 */
async function attach(socket: string, generation: string, json: string): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify(
		await session.stream.attach(socket, Number(generation), JSON.parse(json) as Record<string, unknown>),
	);
}

/** Ends socket `socket`'s conversation stream. */
async function detach(socket: string): Promise<string> {
	if (rootSession) (await rootSession).stream.detach(socket);
	return "{}";
}

/** Socket `socket`'s `older` page for a client `older` frame (JSON). */
async function older(socket: string, json: string): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify(await session.stream.older(socket, JSON.parse(json) as Record<string, unknown>));
}

/**
 * Shows composer suggestions (`[{ text }]`, JSON) for the turn that ended with entry `after`, as the server's
 * `composer-suggestions` plugin does; `{ shown: false }` when that turn is no longer the newest.
 */
async function suggest(json: string, after: string): Promise<string> {
	const session = await ensureRoot();
	return JSON.stringify({ shown: await session.stream.setSuggestions(JSON.parse(json), Number(after)) });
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
	// An edit to the AGENTS file reaches the model with this prompt.
	contextFiles = await readContextFiles();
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
	const root = rootSession;
	rootSession = undefined;
	if (root) await root.then((session) => session.stream.close(), () => {});
	harness = undefined;
	activeModels = undefined;
	customEndpoints = undefined;
	openConfig = undefined;
	workspacePrompt = undefined;
	contextFiles = [];
	codemodeLimits = undefined;
	const connections = mcpConnections;
	mcpConnections = [];
	await active.close(context);
	await Promise.all(connections.map((connection) => connection.client.close()));
	return "{}";
}

// ── Session commands: the server's handlers for the ones this runtime runs ──

/** What the server's Context panel code reads of a durable session; this device has no Agents or Skills, and its MCP tools are script-only. */
function promptRowsTarget(session: Session) {
	return {
		harness: requireHarness(),
		conversation: session.conversation,
		// No extension registers a provider that streams itself here, so none reports its prompt.
		modelRuntime: { getRegisteredProviderConfig: () => undefined },
		resources: { appends: oppiAppends(), contextFiles, skills: [] },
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
	entries,
	queue,
	attach,
	detach,
	older,
	suggest,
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
