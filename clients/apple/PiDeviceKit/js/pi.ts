// The device's Pi session: one Harness on SQLite storage, the confined workspace as its environment, and the
// read/write/edit/ls/find/grep tools. Swift calls `globalThis.PiDevice` with JSON strings and gets promises of JSON strings.
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { type Credential, type CredentialStore, createModels } from "@earendil-works/pi-ai/models";
import { anthropicProvider } from "@earendil-works/pi-ai/providers/anthropic";
import {
	type FauxResponseStep,
	fauxAssistantMessage,
	fauxProvider,
	fauxText,
	fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import {
	type Conversation,
	createRegistry,
	defineExtension,
	type EntryRecord,
	Harness,
	section,
	type SubmissionId,
} from "@earendil-works/pi-durable";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { createEditTool, createReadTool, createWriteTool } from "@earendil-works/pi-durable/tools";
// Not a package export: pi-ai loads OAuth flows through a variable import a bundle cannot follow, and this is the
// hook its own Bun binary uses to supply them statically.
import { registerBundledOAuthFlowLoaders } from "../../../../server/node_modules/@earendil-works/pi-ai/dist/auth/oauth/load.js";
import { ConfinedEnv } from "./env.ts";
import { NativeSqliteDatabase } from "./sqlite.ts";
import { createFindTool, createGrepTool, createLsTool } from "./tools.ts";

const context = BACKGROUND_CONTEXT;

// Subscription tokens are used as they are and never refreshed here: a refresh rotates the refresh token, which
// would sign out every other holder of the same credential. The host checks expiry before it hands one over.
const deviceAnthropicOAuth = {
	name: "Anthropic (Claude Pro/Max)",
	isSubscription: true,
	login: async () => {
		throw new Error("OAuth login is not available in PiDeviceKit yet");
	},
	refresh: async () => {
		throw new Error("OAuth refresh is disabled in PiDeviceKit");
	},
	toAuth: async (credential: { access: string }) => ({ apiKey: credential.access }),
};
const unavailableFlow = () => {
	throw new Error("this OAuth flow is not bundled in PiDeviceKit");
};
registerBundledOAuthFlowLoaders({
	anthropic: () => deviceAnthropicOAuth,
	openaiCodex: unavailableFlow,
	openaiChatGPT: unavailableFlow,
	githubCopilot: unavailableFlow,
	googleAiUltra: unavailableFlow,
	openrouter: unavailableFlow,
	kimiCoding: unavailableFlow,
	meta: unavailableFlow,
	xai: unavailableFlow,
	radius: unavailableFlow,
} as unknown as Parameters<typeof registerBundledOAuthFlowLoaders>[0]);

/** Reads credentials from the host's closure per request; nothing is cached or written here. */
class HostCredentialStore implements CredentialStore {
	async read(providerId: string): Promise<Credential | undefined> {
		const json = await new Promise<string | null>((resolve, reject) => {
			__native.credentialRead(providerId, (error, credentialJson) => {
				if (error) reject(new Error(error));
				else resolve(credentialJson);
			});
		});
		if (json === null || json === undefined) return undefined;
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
	async list() {
		return [];
	}
	async modify(_providerId: string, _fn: (current: Credential | undefined) => Promise<Credential | undefined>) {
		throw new Error("PiDeviceKit credentials are read-only; OAuth refresh and credential changes are not supported");
	}
	async delete(_providerId: string) {
		throw new Error("PiDeviceKit credentials are read-only; credential deletion is not supported");
	}
}

/** A scripted model step for offline runs; `hang` reports `faux-hang` to the host and never answers. */
type FauxStep =
	| { type: "text"; text: string }
	| { type: "toolCall"; name: string; arguments: Record<string, unknown>; id?: string }
	| { type: "hang" };

/** The store and the workspace folder are the host's (`PiRuntime.Configuration`), not the script's. */
type OpenConfig = {
	model: { provider: string; modelId: string };
	faux?: FauxStep[];
	baseUrl?: string;
	partialIntervalMs?: number;
};

type Session = { harness: Harness; root: Conversation; firstPartialAt?: number };
let session: Session | undefined;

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

function current(): Session {
	if (!session) throw new Error("PiDevice.open has not run");
	return session;
}

const Workspace = defineExtension({
	name: "device-workspace",
	sections: [
		section("workspace", (input) =>
			input.env ? `Your files live in ${input.env.cwd}. Use paths relative to it; nothing outside it exists.` : undefined,
		),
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

function configuredAnthropicProvider(baseUrl: string | undefined) {
	const base = anthropicProvider();
	if (!baseUrl) return base;
	return {
		...base,
		baseUrl,
		getModels: () => base.getModels().map((model) => ({ ...model, baseUrl })),
		...(base.getAllModels
			? { getAllModels: () => base.getAllModels!().map((model) => ({ ...model, baseUrl })) }
			: {}),
	};
}

async function open(json: string): Promise<string> {
	if (session) throw new Error("PiDevice is already open");
	const config = JSON.parse(json) as OpenConfig;
	const models = createModels({
		credentials: new HostCredentialStore(),
		authContext: { env: async () => undefined, fileExists: async () => false },
	});
	models.setProvider(configuredAnthropicProvider(config.baseUrl));
	if (config.faux) {
		const faux = fauxProvider({ provider: "faux", models: [{ id: config.model.modelId }] });
		faux.setResponses(config.faux.map(fauxStep));
		models.setProvider(faux.provider);
	}
	const registry = createRegistry();
	registry.install(Workspace);
	const workspace = __native.fsRoot();
	const storage = await SqliteStorage.open(new NativeSqliteDatabase());
	const harness = await Harness.open(
		storage,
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
	const root = await harness.root(context, { agent: { model: config.model, cwd: workspace } });
	session = { harness, root };
	const watch = await root.watch(context);
	watch.start(async (call) => {
		if (call.kind !== "value" || !session || session.firstPartialAt !== undefined) return;
		const partial = (call.value.docs as { "pi.live"?: { generation?: { message?: { content?: unknown[] } } } })[
			"pi.live"
		]?.generation?.message;
		if (partial?.content?.length) {
			session.firstPartialAt = performance.now();
			__native.emit("first-partial", JSON.stringify({ at: session.firstPartialAt }));
		}
	});
	return "{}";
}

async function submit(text: string, requestId: string): Promise<string> {
	const active = current();
	active.firstPartialAt = undefined;
	const at = performance.now();
	const submission = await active.root.submit({ type: "input", content: text, requestId }, context);
	return JSON.stringify({ submissionId: String(submission.id), at });
}

async function wait(submissionId: string): Promise<string> {
	const { harness } = current();
	const submission = await harness.submission(Number(submissionId) as SubmissionId, context);
	if (!submission) throw new Error(`no submission ${submissionId}`);
	const settled = await submission.wait(context);
	let error: string | undefined;
	if (settled.status === "unanswered") {
		const page = await current().root.entries({ order: "descending" }, 20, undefined, context);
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
	const page = await current().root.entries({ order: "ascending" }, 1000, undefined, context);
	return JSON.stringify(
		page.items.map((entry) => ({
			kind: entry.kind,
			text: entryText(entry),
			isError: entry.model?.some((message) => (message as { isError?: boolean }).isError === true) || undefined,
		})),
	);
}

async function resume(): Promise<string> {
	current().harness.resume();
	return "{}";
}

async function close(): Promise<string> {
	const { harness } = current();
	session = undefined;
	await harness.close(context);
	return "{}";
}

async function anthropicModels(): Promise<string> {
	const ids = anthropicProvider()
		.getModels()
		.map((model) => model.id);
	return JSON.stringify(ids);
}

// Internal test API only; not part of PiDevice and not reachable through agent tools.
(globalThis as Record<string, unknown>).__PiDeviceInternal = { SqliteDatabase: NativeSqliteDatabase };
globalThis.PiDevice = { open, submit, wait, transcript, resume, close, anthropicModels };
