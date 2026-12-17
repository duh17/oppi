import { isDeepStrictEqual } from "node:util";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { Conversation, Harness, DocumentWatch } from "@earendil-works/pi-durable";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import type { UIRequestHook, UIRequestHookApi } from "./durable-extension-api.js";
import {
  answerUI,
  DurableUI,
  sanitizeUIRequest,
  sanitizeUINotification,
  type UIRequest,
  type UIResponse,
  type UIState,
} from "./durable-ui.js";
import { createLogger } from "./logger.js";
import type { SessionBackendEvent } from "./pi-events.js";
import { safeErrorMessage } from "./log-utils.js";

const log = createLogger({ base: { component: "durable_ui_projection" } });

/** Dispatch a newly appeared dialog request to each selected extension's `onUIRequest` hook. */
export async function dispatchUIRequest(
  harness: Harness,
  conversation: Conversation,
  models: ModelRuntime,
  request: UIRequest,
): Promise<void> {
  try {
    const agent = await conversation.agent(BACKGROUND_CONTEXT);
    const api: UIRequestHookApi = {
      conversationId: conversation.id,
      models,
      snapshot: harness.snapshot.bind(harness),
      snapshotAsOf: harness.snapshotAsOf.bind(harness),
      entries: conversation.entries.bind(conversation),
    };
    for (const extension of agent.extensions) {
      const handler = (extension as { readonly onUIRequest?: UIRequestHook }).onUIRequest;
      if (!handler) continue;
      const copy = structuredClone(request);
      void Promise.resolve()
        .then(() => handler(copy, api, BACKGROUND_CONTEXT))
        .catch((error) => {
          log.warn("durable_ui.on_request_failed", {
            extension: extension.name,
            requestId: request.id,
            error: safeErrorMessage(error),
          });
        });
    }
  } catch (error) {
    log.warn("durable_ui.on_request_dispatch_failed", {
      requestId: request.id,
      error: safeErrorMessage(error),
    });
  }
}

/** Committed documents → the same events as SdkUiBridge, through the shared sanitizer/state owner. */
export class DurableUIProjection {
  private previous: UIState = { requests: {}, notifications: {} };
  private stopped = false;
  /** Whether the document holds composer suggestions, as last committed. */
  private suggestionsShown = false;
  private constructor(
    private readonly conversation: Conversation,
    private readonly watch: DocumentWatch<UIState>,
    private readonly emit: (event: SessionBackendEvent) => void,
    private readonly onSuggestionsShown: () => void,
    private readonly onRequestShown?: (request: UIRequest) => void,
  ) {}
  /**
   * `onSuggestionsShown` runs when composer suggestions appear (also at `start`), so an entry
   * that landed before the projection saw them still takes them down. `onRequestShown` runs
   * best-effort on live arrival after `start()` and is not replayed across session attach or
   * server restart.
   */
  static async create(
    harness: Harness,
    conversation: Conversation,
    emit: (event: SessionBackendEvent) => void,
    onSuggestionsShown: () => void,
    onRequestShown?: (request: UIRequest) => void,
  ): Promise<DurableUIProjection> {
    await conversation.commit(async (tx) => {
      await tx.doc(DurableUI, conversation.id);
    }, BACKGROUND_CONTEXT);
    const watch = await harness.watchDoc(DurableUI, conversation.id, BACKGROUND_CONTEXT);
    if (!watch) throw new Error("Durable UI document is missing");
    return new DurableUIProjection(conversation, watch, emit, onSuggestionsShown, onRequestShown);
  }
  start(): void {
    this.apply(this.watch.value, true);
    // A retired document reads as gone, as its last frame (`null`) did before pi-durable 1.5.0.
    this.watch.start(async (call) => {
      if (call.kind === "value" && !this.stopped) this.apply(call.retired ? null : call.value);
    });
  }
  /** Whether the chat has composer suggestions now, so a new entry may make them stale. */
  get hasSuggestions(): boolean {
    return this.suggestionsShown;
  }
  private apply(value: UIState | null, initial = false): void {
    const shown = value?.suggestions !== undefined;
    const appeared = shown && !this.suggestionsShown;
    this.suggestionsShown = shown;
    if (appeared) this.onSuggestionsShown();
    // Trusted host code owns this document; allowlist fields to guard against
    // accidental event-type overrides without treating it as a security sandbox.
    const current: UIState = { requests: Object.create(null), notifications: Object.create(null) };
    for (const id in value?.requests) {
      if (!Object.hasOwn(value.requests, id)) continue;
      const entry = value.requests[id];
      const request = sanitizeUIRequest(id, entry?.request);
      if (request && entry) current.requests[id] = { taskId: entry.taskId, request };
    }
    for (const slot in value?.notifications) {
      if (!Object.hasOwn(value.notifications, slot)) continue;
      const notification = sanitizeUINotification(slot, value.notifications[slot]);
      if (notification) current.notifications[slot] = notification;
    }
    const previous = this.previous;
    this.previous = current;
    // A request leaves the document when it is answered, expires, or its call stops.
    for (const id of Object.keys(previous.requests))
      if (!current.requests[id]) this.emit({ type: "extension_ui_request_settled", id });
    for (const [id, entry] of Object.entries(current.requests))
      if (!previous.requests[id]) {
        this.emit({ ...entry.request, type: "extension_ui_request" });
        if (!initial) this.onRequestShown?.(entry.request);
      }
    for (const [slot, notification] of Object.entries(current.notifications)) {
      if (!isDeepStrictEqual(previous.notifications[slot], notification))
        this.emit({ ...notification, type: "extension_ui_request" });
    }
  }
  /**
   * The app's answer: delivered to the parked call and the request taken down in one commit, so
   * the first answer wins and nothing settles before it is stored. A request whose call ended or
   * was stopped refuses it.
   */
  async respond(response: UIResponse): Promise<boolean> {
    if (this.stopped) return false;
    return this.conversation.commit(async (tx) => {
      const entry = (await tx.doc(DurableUI, this.conversation.id)).requests[response.id];
      if (!entry) return false;
      const [result] = await answerUI(tx, this.conversation.id, [
        { taskId: entry.taskId, response },
      ]);
      return result === "delivered";
    }, BACKGROUND_CONTEXT);
  }
  async stop(): Promise<void> {
    this.stopped = true;
    await this.watch.stop();
  }
}
