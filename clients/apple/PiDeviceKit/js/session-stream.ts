// A durable session's socket traffic as a server sends it, from the server's own code: each socket's conversation
// stream (`snapshot`, `update`, `older`: server/src/durable-conversation-stream.ts), and the classic frames a durable
// socket still gets (run boundaries and errors: durable-classic-events.ts, translated by session-protocol.ts and
// filtered by its `restatedByConversationStream`). The host (Swift) keeps the session record: it gets run starts and
// settlements and the record's facts, and sends `state` and `session_summary` itself.
//
// Package imports here are types only, so a server test can import this module beside the server's own stack.
import type { Context } from "@earendil-works/chord/context";
import type {
	AgentState,
	Conversation,
	EntryId,
	EntryRecord,
	Harness,
	LiveState,
	UsageState,
} from "@earendil-works/pi-durable";
import type { BackendRunState } from "../../../../server/src/agent-backend.ts";
import {
	type ClassicFrame,
	DurableClassicEvents,
	isContinuedStop,
	ShownRunErrors,
	tellClassicFrame,
} from "../../../../server/src/durable-classic-events.ts";
import {
	attachConversationStream,
	CONVERSATION_OLDER_MAX,
	type ConversationStreamSubscription,
	readOlderConversationEntries,
} from "../../../../server/src/durable-conversation-stream.ts";
import {
	continueAfterFailedRun,
	recordTaskFailure,
	runFailureText,
} from "../../../../server/src/durable-failure-cards.ts";
import { resolveQueuedInputs } from "../../../../server/src/durable-input-cards.ts";
import { settleRunFailure } from "../../../../server/src/durable-model-switch.ts";
import { readQueuedInput } from "../../../../server/src/durable-request-content.ts";
import { durableContextTokens, durableUsageTotals } from "../../../../server/src/durable-session-stats.ts";
import {
	DurableUI,
	dropStaleComposerSuggestions,
	setComposerSuggestions,
	validComposerSuggestions,
} from "../../../../server/src/durable-ui.ts";
import { MobileRendererRegistry } from "../../../../server/src/mobile-renderer.ts";
import { parseConversationStreamAttach, parseConversationStreamOlder } from "../../../../server/src/session-command-parse.ts";
import {
	extractAssistantText,
	normalizeUserFacingError,
	restatedByConversationStream,
	type TranslationContext,
	translatePiEvent,
} from "../../../../server/src/session-protocol.ts";
import { ToolOutputSnapshots } from "../../../../server/src/tool-output-snapshots.ts";
import type { PiMessage } from "../../../../server/src/pi-events.ts";
import type {
	ConversationEntryView,
	ConversationStreamServerMessage,
	MessageQueueItem,
	ServerMessage,
} from "../../../../server/src/types.ts";

/** A run started, or settled with nothing left to run (`answered`: it ended without a failure or a stop). */
export type DeviceRunState = { state: "started" } | { state: "settled"; answered: boolean };

/** What the host's session record shows of the conversation, sent whenever it changes. */
export type SessionFacts = {
	tokens: { input: number; output: number; cacheRead: number; cacheWrite: number };
	cost: number;
	/** The context's size, and the model's window when known. */
	context: { tokens: number; window?: number };
	/** `provider/modelId` and thinking level from `pi.agent`. */
	model?: string;
	thinkingLevel?: string;
	/** User and assistant messages in the active context. */
	messageCount: number;
	firstMessage?: string;
	lastMessage?: string;
	/** A run holds the conversation (`pi.live.run`). */
	running: boolean;
};

export interface SessionStreamHost {
	/** Classic frames every socket of the session gets, in order. */
	frames(frames: ServerMessage[]): void;
	/** A frame of socket `socket`'s conversation stream, for its attach `generation`. */
	conversation(socket: string, generation: number, frame: ConversationStreamServerMessage): void;
	run(state: DeviceRunState): void;
	facts(facts: SessionFacts): void;
	/** The run streamed its answer (a `message_update`). */
	streamed?(): void;
}

export type SessionStreamOptions = {
	harness: Harness;
	conversation: Conversation;
	sessionId: string;
	context: Context;
	/** The Harness's retry policy, which the classic `auto_retry_start` reports. */
	maxRetries: number;
	/** The model's context window, when the host knows the model. */
	contextWindow(provider: string, modelId: string): number | undefined;
	host: SessionStreamHost;
};

type SocketStream = { subscription: ConversationStreamSubscription; full: boolean; previewBytes?: number };

function messageText(entry: EntryRecord): { role?: string; text: string } {
	const message = entry.model?.[0];
	if (message?.role !== "user" && message?.role !== "assistant") return { text: "" };
	return { role: message.role, text: extractAssistantText(message as PiMessage) };
}

/** One session's sockets over its root conversation, for one Harness. */
export class DeviceSessionStream {
	/** This iPhone's phone tools go by their own names. */
	private readonly renderers = new MobileRendererRegistry({ phoneToolPrefix: "" });
	private readonly sockets = new Map<string, SocketStream>();
	private readonly shownRunErrors = new ShownRunErrors();
	private readonly translation: TranslationContext;
	private messageCount = 0;
	private firstMessage?: string;
	private lastMessage?: string;
	private lastFacts = "";
	/** A failure ended part of the run that runs now. */
	private failed = false;
	private frame?: ClassicFrame;
	private closed = false;

	private constructor(
		private readonly options: SessionStreamOptions,
		private readonly events: DurableClassicEvents,
	) {
		this.translation = {
			sessionId: options.sessionId,
			toolOutputSnapshots: new ToolOutputSnapshots(),
			mobileRenderers: this.renderers,
			toolNames: new Map(),
			toolArgs: new Map(),
			streamingToolUpdatesSeen: new Map(),
			shellPreviewLastSent: new Map(),
		};
	}

	/**
	 * Starts the classic events as a durable backend's attachment does (`DurableBackend.startEvents`): a run it finds
	 * keeps the session busy, and the events that re-bind it go first.
	 */
	static async open(options: SessionStreamOptions): Promise<DeviceSessionStream> {
		const { harness, conversation } = options;
		const events = await DurableClassicEvents.open(harness, conversation, () => ({ maxRetries: options.maxRetries }));
		const stream = new DeviceSessionStream(options, events);
		// Entries past the events' first value arrive as appended entries; count the rest here.
		const tip = Math.max(0, ...events.view.entries.map((entry) => entry.id));
		for (const entry of (await conversation.context(options.context)).entries) if (entry.id <= tip) stream.count(entry);
		if ((events.view.docs["pi.live"] as LiveState | undefined)?.run !== undefined) stream.runState("started");
		for (const event of events.snapshot(false)) stream.tell(event);
		events.start((frame) => stream.tellFrame(frame));
		stream.sendFacts();
		return stream;
	}

	/** The session record's facts now. */
	facts(): SessionFacts {
		const view = this.events.view;
		const { tokens, cost } = durableUsageTotals(view.docs["pi.usage"] as UsageState | undefined);
		const agent = view.docs["pi.agent"] as AgentState | undefined;
		const model = agent?.model;
		const window = model ? this.options.contextWindow(model.provider, model.modelId) : undefined;
		return {
			tokens: { input: tokens.input, output: tokens.output, cacheRead: tokens.cacheRead, cacheWrite: tokens.cacheWrite },
			cost,
			context: { tokens: durableContextTokens(view.entries), ...(window ? { window } : {}) },
			...(model ? { model: `${model.provider}/${model.modelId}` } : {}),
			...(agent?.thinkingLevel ? { thinkingLevel: agent.thinkingLevel } : {}),
			messageCount: this.messageCount,
			...(this.firstMessage !== undefined ? { firstMessage: this.firstMessage } : {}),
			...(this.lastMessage !== undefined ? { lastMessage: this.lastMessage } : {}),
			running: (view.docs["pi.live"] as LiveState | undefined)?.run !== undefined,
		};
	}

	/**
	 * Attaches socket `socket` (a client `attach` frame) and answers its first frame; later frames go to
	 * `host.conversation` tagged with `generation`, the host's number for this attach, so the host can drop frames
	 * an earlier attach of the socket sent and it has not delivered yet. One stream per socket: a new attach
	 * replaces it. A room that fails re-attaches from the socket's cursor, as the server's session host does.
	 */
	async attach(
		socket: string,
		generation: number,
		frame: Record<string, unknown>,
	): Promise<ConversationStreamServerMessage> {
		const parsed = parseConversationStreamAttach(frame);
		if (!parsed.ok) throw new Error(parsed.error);
		const request = parsed.message;
		const conversationId = this.options.conversation.id;
		if (request.conversationId !== undefined && request.conversationId !== conversationId)
			throw new Error(`Conversation ${request.conversationId} is not this session's`);
		this.detach(socket);
		let first: ConversationStreamServerMessage | undefined;
		const send = (sent: ConversationStreamServerMessage) => {
			if (first === undefined) first = sent;
			else this.options.host.conversation(socket, generation, sent);
		};
		const subscribe = async (afterEntryId: number | undefined): Promise<ConversationStreamSubscription> =>
			attachConversationStream({
				harness: this.options.harness,
				conversationId,
				renderers: this.renderers,
				mode: request.mode ?? "full",
				...(afterEntryId !== undefined ? { afterEntryId } : {}),
				...(request.previewBytes !== undefined ? { previewBytes: request.previewBytes } : {}),
				send,
				onLost: () => {
					const lost = this.sockets.get(socket);
					if (!lost || this.closed) return;
					void subscribe(lost.subscription.cursor || undefined).then(
						(subscription) => {
							if (this.sockets.get(socket) === lost) lost.subscription = subscription;
							else subscription.dispose();
						},
						(error: unknown) => console.warn(`conversation stream re-attach failed: ${String(error)}`),
					);
				},
			});
		const subscription = await subscribe(request.afterEntryId);
		const full = request.mode !== "live";
		this.sockets.set(socket, {
			subscription,
			full,
			...(full && request.previewBytes !== undefined ? { previewBytes: request.previewBytes } : {}),
		});
		if (first === undefined) throw new Error("The conversation stream sent no first frame");
		return first;
	}

	detach(socket: string): void {
		this.sockets.get(socket)?.subscription.dispose();
		this.sockets.delete(socket);
	}

	/** The `older` page for socket `socket` (a client `older` frame): its attach's `previewBytes` cuts it. */
	async older(socket: string, frame: Record<string, unknown>): Promise<ConversationStreamServerMessage> {
		const parsed = parseConversationStreamOlder(frame);
		if (!parsed.ok) throw new Error(parsed.error);
		const own = this.sockets.get(socket);
		if (!own?.full) throw new Error("Send attach before older");
		return readOlderConversationEntries({
			harness: this.options.harness,
			conversationId: this.options.conversation.id,
			renderers: this.renderers,
			beforeEntryId: parsed.message.beforeEntryId,
			...(parsed.message.limit !== undefined ? { limit: parsed.message.limit } : {}),
			...(own.previewBytes !== undefined ? { previewBytes: own.previewBytes } : {}),
		});
	}

	/**
	 * Every entry of the conversation, oldest first, as its stream's `older` pages show them: the history the
	 * server's trace pages read, not only the newest ones a snapshot holds.
	 */
	async entries(): Promise<ConversationEntryView[]> {
		const pages: ConversationEntryView[][] = [];
		let beforeEntryId = Number.MAX_SAFE_INTEGER;
		for (;;) {
			const page = await readOlderConversationEntries({
				harness: this.options.harness,
				conversationId: this.options.conversation.id,
				renderers: this.renderers,
				beforeEntryId,
				limit: CONVERSATION_OLDER_MAX,
			});
			pages.push(page.entries);
			const oldest = page.entries[0];
			if (!page.hasOlder || oldest === undefined) break;
			beforeEntryId = oldest.id;
		}
		return pages.reverse().flat();
	}

	/**
	 * The queue as a server's `get_queue` answers it: the queued user inputs, steers and follow-ups in inbox order,
	 * without generated ones (input-card receipts), read with the cards in one commit as the server's controller does.
	 */
	async queue(): Promise<{ steering: MessageQueueItem[]; followUp: MessageQueueItem[] }> {
		const { harness, conversation, context } = this.options;
		const { items, generated } = await conversation.commit((tx) => resolveQueuedInputs(tx, conversation.id), context);
		const queue: { steering: MessageQueueItem[]; followUp: MessageQueueItem[] } = { steering: [], followUp: [] };
		for (const item of items)
			if (item.mode !== "write" && !generated.has(item.id))
				queue[item.mode === "steer" ? "steering" : "followUp"].push(
					await readQueuedInput(harness, conversation.id, item),
				);
		return queue;
	}

	/** The `snapshot` a fresh attach gets now. */
	async snapshot(): Promise<ConversationStreamServerMessage> {
		let first: ConversationStreamServerMessage | undefined;
		const subscription = await attachConversationStream({
			harness: this.options.harness,
			conversationId: this.options.conversation.id,
			renderers: this.renderers,
			send: (frame) => {
				first ??= frame;
			},
		});
		subscription.dispose();
		if (first === undefined) throw new Error("The conversation stream sent no snapshot");
		return first;
	}

	/**
	 * Shows `items` as the composer suggestions for the turn that ended with entry `after`
	 * (`setComposerSuggestions`); false when that turn is no longer the newest.
	 */
	async setSuggestions(items: unknown, after: number): Promise<boolean> {
		return setComposerSuggestions(
			this.options.conversation,
			validComposerSuggestions(items),
			{ after: after as EntryId },
			this.options.context,
		);
	}

	async close(): Promise<void> {
		this.closed = true;
		for (const socket of [...this.sockets.keys()]) this.detach(socket);
		await this.events.stop();
	}

	/**
	 * One classic frame, told as a durable backend's attachment tells it (`DurableBackend.startEvents`): a failed
	 * run's error and card, a faulted task's, and the continue of a run Oppi picks up again. This device has no
	 * fallback models, so no failure switches model.
	 */
	private async tellFrame(frame: ClassicFrame): Promise<void> {
		if (this.closed) return;
		const { harness, conversation } = this.options;
		// The record's facts first, so a run's settlement finds them current when the host saves the record.
		for (const entry of frame.appended) this.count(entry);
		this.sendFacts();
		this.frame = frame;
		this.shownRunErrors.begin(frame);
		tellClassicFrame(
			frame,
			() => this.events.isCompacting,
			(state) => this.runState(state),
			(event) => {
				this.shownRunErrors.told(event);
				this.tell(event);
			},
		);
		const failure = frame.runFailure;
		if (failure && !isContinuedStop(frame)) {
			this.showRunError(runFailureText(failure));
			await this.logged("run card", () => settleRunFailure(harness, conversation, failure, undefined));
		}
		// Composer suggestions answer the newest turn only: the next message, or any other entry, takes them down.
		if (frame.appended.length > 0 && (await this.hasSuggestions()))
			await this.logged("suggestions", () => dropStaleComposerSuggestions(conversation));
		for (const fault of frame.taskFailures) {
			this.showRunError(fault.message.trim() || fault.kind);
			await this.logged("task card", () =>
				recordTaskFailure(conversation, { id: fault.taskId, kind: fault.kind, message: fault.message }),
			);
		}
		// A run that failed with inputs queued behind it, or a host stop cut off: its card is written, so continue it;
		// the frame held the run's settle, which goes now if nothing runs.
		const failed = frame.continuation;
		if (failed !== undefined && !this.closed) {
			const next = (await this.logged("continue", () => continueAfterFailedRun(harness, conversation, failed))) ?? "idle";
			if (next === "idle") {
				for (const event of this.events.settle()) this.tell(event);
				this.runState("settled");
			}
		}
		this.shownRunErrors.end(frame);
		this.frame = undefined;
		this.sendFacts();
	}

	/** Runs `work`, logging its failure as the server does, so one failed write never stops the frames. */
	private async logged<T>(what: string, work: () => Promise<T>): Promise<T | undefined> {
		try {
			return await work();
		} catch (error) {
			console.warn(`session stream ${what} failed: ${error instanceof Error ? error.message : String(error)}`);
			return undefined;
		}
	}

	private async hasSuggestions(): Promise<boolean> {
		const ui = await this.options.harness.snapshot(DurableUI, this.options.conversation.id, this.options.context);
		return ui?.suggestions !== undefined;
	}

	private runState(state: BackendRunState): void {
		if (state === "started") {
			this.failed = false;
			this.options.host.run({ state: "started" });
		} else if (state === "settled") {
			const answered = !this.failed && !this.frame?.runFailure && this.frame?.continuation === undefined;
			this.failed = false;
			this.options.host.run({ state: "settled", answered });
		} else if (state.failure !== undefined) this.failed = true;
	}

	/** One classic event as the session socket gets it: translated, less what the conversation stream restates. */
	private tell(event: ClassicFrame["events"][number]): void {
		if (event.type === "message_update") this.options.host.streamed?.();
		const frames = translatePiEvent(event, this.translation).filter((message) => !restatedByConversationStream(message));
		if (frames.length) this.options.host.frames(frames);
	}

	/** A run's failure, once per text (`prompt_error`, normalized as the session socket shows it). */
	private showRunError(error: string | undefined): void {
		if (this.shownRunErrors.claim(error)) this.options.host.frames([{ type: "error", error: normalizeUserFacingError(error) }]);
	}

	private count(entry: EntryRecord): void {
		const { role, text } = messageText(entry);
		if (!role) return;
		this.messageCount += 1;
		if (!text) return;
		if (role === "user") this.firstMessage ??= text;
		else this.lastMessage = text;
	}

	private sendFacts(): void {
		const facts = this.facts();
		const json = JSON.stringify(facts);
		if (json === this.lastFacts) return;
		this.lastFacts = json;
		this.options.host.facts(facts);
	}
}
