import { sanitizeTranscriptCard, type TranscriptCard } from "./transcript-card.js";
import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import type { JsonValue } from "@earendil-works/chord/json";
import { bool, obj, opt, str } from "@earendil-works/pi-schema";
import type { Message } from "@earendil-works/pi-ai";
import {
  defineDoc,
  defineSignal,
  ResetEntry,
  type Conversation,
  type ConversationId,
  type EntryId,
  type EntryRecord,
  type Harness,
  type SignalResult,
  type ToolExecutionApi,
  type SignalKey,
  type TaskId,
  type Tx,
} from "@earendil-works/pi-durable";

// Structural Pi/Oppi UI payloads. No classic factory or server runtime is loaded.
// Re-export the pure helper; classic trace imports it without loading Durable.
export { sanitizeTranscriptCard, type TranscriptCard } from "./transcript-card.js";

/**
 * A note from the server in a conversation's context. Its message is user-role, as the model
 * reads it, but it is not `pi.user`: it starts no turn and is nobody's input.
 */
export const CONTEXT_NOTE_ENTRY_KIND = "oppi.context-note";

/**
 * How an entry whose user-role text is nobody's message shows instead of that text. A context
 * note, as classic shows the Pi entry it came from (`durable-pi-import.ts`): not at all when
 * `data.display` is false, or as its `data.card`. A reset (`pi.reset`, a fresh start in the same
 * conversation) as a "Fresh start" card whose body is its hand-off, which only the model reads as
 * a user message. Undefined for any other entry, which shows its own content.
 */
export function entryDisplay(
  entry: Pick<EntryRecord, "kind" | "data" | "model">,
): { hidden: true } | { card: TranscriptCard & { kind: "custom" } } | undefined {
  const { kind, data } = entry;
  if (kind === ResetEntry.kind) {
    const card = resetCard(entry.model?.[0]);
    return card ? { card } : undefined;
  }
  if (kind !== CONTEXT_NOTE_ENTRY_KIND || !data || typeof data !== "object" || Array.isArray(data))
    return undefined;
  const record = data as Record<string, unknown>;
  if (record.display === false) return { hidden: true };
  const card = sanitizeTranscriptCard(record.card);
  return card ? { card } : undefined;
}

/**
 * The card a reset shows: its hand-off text, when it carries one, as the body. A plain reset
 * (`Conversation.reset()` without a hand-off) has no message, so no time to date a card by, and
 * shows none.
 */
function resetCard(
  message: Message | undefined,
): (TranscriptCard & { kind: "custom" }) | undefined {
  if (message?.role !== "user") return undefined;
  const handoff =
    typeof message.content === "string"
      ? message.content
      : message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("\n");
  // Through the sanitizer, which bounds the body as for any card.
  return sanitizeTranscriptCard({
    title: "Fresh start",
    ...(handoff.trim() ? { status: "hand-off", body: handoff } : {}),
    accent: "info",
    at: message.timestamp,
  });
}

export type UIRequest = {
  id: string;
  method: "ask" | "select" | "confirm" | "input" | "editor";
  title?: string;
  message?: string;
  options?: string[];
  placeholder?: string;
  prefill?: string;
  questions?: Array<{
    id: string;
    question: string;
    context?: string;
    options: Array<{ value: string; label: string; description?: string; detail?: string }>;
    multiSelect?: boolean;
  }>;
  allowCustom?: boolean;
  /**
   * A `confirm` that asks the person to open this address: shown whole, with its host named, and
   * opened in a browser the app cannot read. Only an MCP server's URL-mode question sets it.
   */
  url?: string;
  timeout?: number;
  timeoutAt?: number;
  extensionScopeId?: string;
  extensionDisplayName?: string;
};
export type UIResponse = {
  id: string;
  value?: string;
  confirmed?: boolean;
  cancelled?: boolean;
};
export type UINotification = {
  id: string;
  method:
    "setStatus" | "setWidget" | "setWorkingMessage" | "setWorkingIndicator" | "setWorkingVisible";
  statusKey?: string;
  statusText?: string;
  widgetKey?: string;
  widgetLines?: string[];
  widgetPlacement?: "aboveEditor" | "belowEditor";
  nativeSurface?: { [key: string]: JsonValue };
  message?: string;
  workingIndicator?: { frames: string[]; intervalMs: number };
  workingVisible?: boolean;
  extensionScopeId?: string;
  extensionDisplayName?: string;
};
export type UIState = {
  /** Open requests only: an answer takes its request down in the commit that delivers it. */
  requests: Record<string, { taskId: TaskId; request: UIRequest }>;
  // Keys identify replacement slots, not extension identities. Keep explicit
  // empty notifications to clear previous client state (including after restart).
  notifications: Record<string, UINotification>;
  /**
   * When the owner last stopped this conversation's Session from a client, epoch ms. Stop also
   * dismisses: a parent's subagent pill keeps a failed child under Needs You until it is
   * messaged or stopped after the failure. An idle Session's own auto-stop does not write it.
   */
  stoppedAt?: number;
  /**
   * The chat's composer suggestions (`oppiHost().composerSuggestions`): what a tap puts in the
   * empty composer, either for the turn that ended with entry `after` (dropped once another entry
   * lands) or for a pending typed-answer dialog `request` (dropped when that request settles).
   */
  suggestions?: StoredComposerSuggestions;
};

/** Stored composer suggestions in `DurableUI`: either turn-scoped (`after`) or request-scoped (`request`). */
export type StoredComposerSuggestions = {
  after?: EntryId;
  request?: string;
  items: ComposerSuggestion[];
};

/** Options for `OppiComposerSuggestions.set`: scope a set to a finished turn or a pending request. */
export type ComposerSuggestionsOptions =
  { after: EntryId; request?: undefined } | { request: string; after?: undefined };

/** One composer suggestion: a short next message the person may send, put in the composer on tap. */
export type ComposerSuggestion = { text: string };
/** A chat shows at most this many suggestions. */
export const COMPOSER_SUGGESTIONS_MAX = 3;
/** A suggestion's text is one line of at most this many characters. */
export const COMPOSER_SUGGESTION_MAX_CHARS = 100;

/** Why `text` is no suggestion, or undefined. */
function suggestionProblem(text: unknown): string | undefined {
  if (typeof text !== "string") return "text must be a string";
  const trimmed = text.trim();
  if (!trimmed) return "text is empty";
  if (trimmed !== text) return "text has leading or trailing whitespace";
  if (/[\r\n]/.test(text)) return "text must be one line";
  if (Array.from(text).length > COMPOSER_SUGGESTION_MAX_CHARS)
    return `text is over ${COMPOSER_SUGGESTION_MAX_CHARS} characters`;
  return undefined;
}

/**
 * A plugin's suggestions, checked: at most `COMPOSER_SUGGESTIONS_MAX`, each one trimmed line of at
 * most `COMPOSER_SUGGESTION_MAX_CHARS` characters, none repeated. Throws with the first problem.
 */
export function validComposerSuggestions(items: unknown): ComposerSuggestion[] {
  if (!Array.isArray(items)) throw new TypeError("Composer suggestions must be an array");
  if (items.length > COMPOSER_SUGGESTIONS_MAX)
    throw new RangeError(`At most ${COMPOSER_SUGGESTIONS_MAX} composer suggestions`);
  const seen = new Set<string>();
  return items.map((item: unknown, index) => {
    const text = (item as { text?: unknown } | null)?.text;
    const problem = suggestionProblem(text) ?? (seen.has(text as string) ? "repeated" : undefined);
    if (problem) throw new TypeError(`Composer suggestion ${index}: ${problem}`);
    seen.add(text as string);
    return { text: text as string };
  });
}

/**
 * Whether a pending extension-UI request accepts a typed answer in the composer: a single-question
 * `ask` whose custom answer is not disabled, or an `input` dialog. Multi-question asks, approvals
 * (`confirm`), fixed-option selects (`select`), and `editor` sheets return false.
 */
export function uiRequestAcceptsTypedAnswer(request: UIRequest | undefined): boolean {
  if (!request) return false;
  if (request.method === "input") return true;
  if (request.method === "ask") {
    return (
      Array.isArray(request.questions) &&
      request.questions.length === 1 &&
      request.allowCustom !== false
    );
  }
  return false;
}

/** Remove one pending request and any composer suggestions scoped to it. */
export function clearUIRequest(ui: UIState, id: string): void {
  delete ui.requests[id];
  if (ui.suggestions?.request === id) delete ui.suggestions;
}

/** The suggestions clients see: the valid ones of a stored value, at most the cap. */
function clientSuggestions(
  value: StoredComposerSuggestions | undefined,
  requests: Record<string, UIRequest>,
): { suggestions: ComposerSuggestion[]; suggestionsRequest?: string } | undefined {
  if (!value || typeof value !== "object") return undefined;
  const request = typeof value.request === "string" && value.request ? value.request : undefined;
  if (request !== undefined && !uiRequestAcceptsTypedAnswer(requests[request])) return undefined;
  const items = (value as { items?: unknown }).items;
  if (!Array.isArray(items)) return undefined;
  const valid: ComposerSuggestion[] = [];
  for (const item of items as unknown[]) {
    const text = (item as { text?: unknown } | null)?.text;
    if (suggestionProblem(text) === undefined && !valid.some((shown) => shown.text === text))
      valid.push({ text: text as string });
  }
  const capped = valid.slice(0, COMPOSER_SUGGESTIONS_MAX);
  if (!capped.length) return undefined;
  return request !== undefined
    ? { suggestions: capped, suggestionsRequest: request }
    : { suggestions: capped };
}

/** Only protocol UI fields may cross the document → session-event boundary. */
export function sanitizeUIRequest(id: string, value: unknown): UIRequest | undefined {
  if (!value || typeof value !== "object") return undefined;
  const data = value as Record<string, unknown>;
  const method = data.method;
  if (
    method !== "ask" &&
    method !== "select" &&
    method !== "confirm" &&
    method !== "input" &&
    method !== "editor"
  )
    return undefined;
  return {
    ...pickUIFields(data, [
      "title",
      "message",
      "options",
      "placeholder",
      "prefill",
      "questions",
      "allowCustom",
      "url",
      "timeout",
      "timeoutAt",
      "extensionScopeId",
      "extensionDisplayName",
    ]),
    id,
    method,
  } as UIRequest;
}

export function sanitizeUINotification(id: string, value: unknown): UINotification | undefined {
  if (!value || typeof value !== "object") return undefined;
  const data = value as Record<string, unknown>;
  const method = data.method;
  if (
    method !== "setStatus" &&
    method !== "setWidget" &&
    method !== "setWorkingMessage" &&
    method !== "setWorkingIndicator" &&
    method !== "setWorkingVisible"
  )
    return undefined;
  return {
    ...pickUIFields(data, [
      "statusKey",
      "statusText",
      "widgetKey",
      "widgetLines",
      "widgetPlacement",
      "nativeSurface",
      "message",
      "workingIndicator",
      "workingVisible",
      "extensionScopeId",
      "extensionDisplayName",
    ]),
    id,
    method,
  } as UINotification;
}

function pickUIFields(
  data: Record<string, unknown>,
  fields: readonly string[],
): Record<string, unknown> {
  const result: Record<string, unknown> = {};
  for (const field of fields)
    if (Object.hasOwn(data, field) && data[field] !== undefined) result[field] = data[field];
  return result;
}

// Follows pi.live (pi-durable harness/live.ts, spec §3.5): store a complete base
// whenever no run is shown, so the stored chain spans at most one run and an idle
// conversation keeps no history. A run shows a working message; idle clears it.
// Unlike pi.live, a run's chain carries a once-per-second elapsed-time message,
// so a long run also stores a base every 500 deltas (warm replay is ~1.6 ms per
// 1,000). History is latest: the next write of an existing chain drops it.
const EXTENSION_UI_CHECKPOINT_DELTAS = 500;
const showsRun = (value: Readonly<UIState>): boolean =>
  Object.values(value.notifications).some(
    (notification) => notification.method === "setWorkingMessage" && !!notification.message,
  );

export const DurableUI = defineDoc<UIState>({
  kind: "oppi.extension-ui",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ requests: {}, notifications: {} }),
  checkpointWhen: (value, _ops, info) =>
    !showsRun(value) || info.deltasSinceBase >= EXTENSION_UI_CHECKPOINT_DELTAS,
});

/**
 * Conversation stream visibility: clients replicate the open requests and the
 * notification slots, allowlisted like the event projection. Task ids stay on
 * the server.
 */
export const DurableUIClientDoc = {
  doc: DurableUI,
  client: true,
  view(value: UIState): {
    requests: Record<string, UIRequest>;
    notifications: Record<string, UINotification>;
    suggestions?: ComposerSuggestion[];
    suggestionsRequest?: string;
  } {
    const requests: Record<string, UIRequest> = Object.create(null);
    const notifications: Record<string, UINotification> = Object.create(null);
    for (const id in value.requests) {
      if (!Object.hasOwn(value.requests, id)) continue;
      const request = sanitizeUIRequest(id, value.requests[id]?.request);
      if (request) requests[id] = request;
    }
    for (const slot in value.notifications) {
      if (!Object.hasOwn(value.notifications, slot)) continue;
      const notification = sanitizeUINotification(slot, value.notifications[slot]);
      if (notification) notifications[slot] = notification;
    }
    const shown = clientSuggestions(value.suggestions, requests);
    return shown ? { requests, notifications, ...shown } : { requests, notifications };
  },
} as const;

/**
 * Replace the conversation's composer suggestions with `items` (none clears them), scoped either
 * to the turn that ended with entry `after` or to a pending typed-answer dialog `request`.
 *
 * - `{ after }`: false when `after` is no longer the conversation's newest entry, or when a
 *   dialog request is pending (or request-scoped suggestions are active).
 * - `{ request }`: false when `request` is not a currently pending request that accepts a typed
 *   answer (single-question `ask` allowing custom answers, or `input`).
 */
export async function setComposerSuggestions(
  conversation: Conversation,
  items: readonly ComposerSuggestion[],
  options: ComposerSuggestionsOptions,
  context: Context,
): Promise<boolean> {
  if (!options || typeof options !== "object") return false;
  return conversation.commit(async (tx) => {
    if ("request" in options && options.request !== undefined) {
      const requestId = options.request;
      if (typeof requestId !== "string" || !requestId) return false;
      const ui = await tx.doc(DurableUI, conversation.id);
      const pending = ui.requests[requestId]?.request;
      if (!uiRequestAcceptsTypedAnswer(pending)) return false;
      if (items.length)
        ui.suggestions = { request: requestId, items: items.map(({ text }) => ({ text })) };
      else delete ui.suggestions;
      return true;
    }
    const after = options.after;
    if (after === undefined || (await tx.latestEntryId(conversation.id)) !== after) return false;
    const ui = await tx.doc(DurableUI, conversation.id);
    if (Object.keys(ui.requests).length > 0 || ui.suggestions?.request !== undefined) return false;
    if (items.length) ui.suggestions = { after, items: items.map(({ text }) => ({ text })) };
    else delete ui.suggestions;
    return true;
  }, context);
}

/**
 * Core's rule for composer suggestions: turn-scoped sets stand only while `after` is the
 * conversation's newest entry; request-scoped sets stand only while `request` is still pending.
 * The caller runs it only while the document holds suggestions (`DurableUIProjection.hasSuggestions`).
 */
export async function dropStaleComposerSuggestions(conversation: Conversation): Promise<void> {
  const id = conversation.id;
  await conversation.commit(async (tx) => {
    const latest = await tx.latestEntryId(id);
    const ui = await tx.doc(DurableUI, id);
    if (!ui.suggestions) return;
    if (ui.suggestions.request !== undefined) {
      if (!ui.requests[ui.suggestions.request]) delete ui.suggestions;
    } else if (ui.suggestions.after !== latest) {
      delete ui.suggestions;
    }
  }, BACKGROUND_CONTEXT);
}

/**
 * Records that the owner stopped a conversation's Session from a client (`stoppedAt`). A parent's
 * subagent pill reads it: Stop also dismisses a failed child.
 */
export async function recordOwnerStop(harness: Harness, id: ConversationId): Promise<void> {
  const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
  await conversation?.commit(async (tx) => {
    (await tx.doc(DurableUI, id)).stoppedAt = Date.now();
  }, BACKGROUND_CONTEXT);
}

/**
 * The answer to one request, delivered to the asking call's task under the request id. pi-durable
 * keeps it in the task until the task ends, so a rerun after a crash reads the same answer.
 */
export const UIAnswer = defineSignal({
  name: "oppi.ui-answer",
  version: 1,
  schema: obj({ id: str(), value: opt(str()), confirmed: opt(bool()), cancelled: opt(bool()) }),
});

/**
 * The park `requestUI` returns: a tool returns it from `execute()` as is; a `beforeTool` hook
 * returns a gate sleep built from `signals` and `until`.
 */
export type UIPark = {
  readonly kind: "sleep";
  readonly checkpoint: { ui: string };
  readonly signals: readonly SignalKey<unknown>[];
  readonly until?: number;
};

/** What `requestUI` gives its caller: the answer, or the park to wait in until one comes. */
export type UIOutcome =
  { response: UIResponse; park?: undefined } | { park: UIPark; response?: undefined };

/**
 * Ask through the app from a replay-safe tool. The first run publishes the request and returns a
 * park: the tool returns it from `execute()`, and the call holds no process until the answer (or
 * the request's `timeoutAt`) wakes it; a restart meanwhile runs no tool code. The woken run calls
 * `requestUI` again with the same request and gets the answer; a deadline that came first answers
 * `cancelled`. Give the tool `cancel: withdrawUI`, so a stopped call takes its request down.
 * A `beforeTool` hook passes its runtime as `api` and returns a gate sleep from the park; every wake
 * runs it again, so it reaches the answer the same way.
 */
export async function requestUI(
  api: ToolExecutionApi,
  request: UIRequest,
  context: Context,
): Promise<UIOutcome> {
  const payload = sanitizeUIRequest(request.id, request);
  if (!payload) throw new Error("Unsupported durable UI request method");
  const state = await api.readSignal(UIAnswer, request.id, context);
  if (state !== undefined) {
    // An answer took the request down when it was delivered; an expired deadline did not, nor did
    // an answer that arrived before the request went up.
    if ((await api.snapshot(DurableUI, api.conversationId, context))?.requests[request.id])
      await api.commit(async (tx) => {
        clearUIRequest(await tx.doc(DurableUI, api.conversationId), request.id);
      }, context);
    return state.kind === "value"
      ? { response: state.value }
      : { response: { id: request.id, cancelled: true } };
  }
  const timeoutAt = await api.commit(async (tx) => {
    const ui = await tx.doc(DurableUI, api.conversationId);
    const existing = ui.requests[request.id];
    if (existing && existing.taskId !== api.taskId)
      throw new Error("Durable UI request belongs to another task");
    // A rerun that never parked keeps the committed request and its original absolute deadline.
    if (existing) return existing.request.timeoutAt;
    if (payload.timeout && payload.timeoutAt === undefined)
      payload.timeoutAt = api.now() + payload.timeout;
    ui.requests[request.id] = { taskId: api.taskId, request: payload };
    return payload.timeoutAt;
  }, context);
  return {
    park: {
      kind: "sleep",
      checkpoint: { ui: request.id },
      signals: [UIAnswer.key(request.id)],
      ...(timeoutAt === undefined ? {} : { until: timeoutAt }),
    },
  };
}

/** A tool's `cancel` for a call parked by `requestUI`: takes the call's open request down. */
export async function withdrawUI(
  _args: unknown,
  api: ToolExecutionApi,
  context: Context,
): Promise<void> {
  const id = (api.checkpoint as { ui?: unknown } | undefined)?.ui;
  if (typeof id !== "string") return;
  await api.commit(async (tx) => {
    clearUIRequest(await tx.doc(DurableUI, api.conversationId), id);
  }, context);
}

/**
 * Deliver each answer to its call's task and take its request down, in the caller's commit. A
 * request whose call already has an answer, ended, or was stopped (`duplicate`, `closed`,
 * `not_found`) is taken down too: nothing can answer it any more, as when a gate's call was
 * aborted (a gate has no `cancel`). Only an `invalid` answer leaves the request up. Every delivery
 * starts before any lands: a delivery stages its task, and a `Tx` refuses reads after a write.
 */
export async function answerUI(
  tx: Tx,
  conversationId: ConversationId,
  answers: ReadonlyArray<{ taskId: TaskId; response: UIResponse }>,
): Promise<SignalResult[]> {
  const ui = await tx.doc(DurableUI, conversationId);
  const results = await Promise.all(
    answers.map(({ taskId, response }) =>
      tx.signal(taskId, UIAnswer, response.id, {
        id: response.id,
        ...(response.value === undefined ? {} : { value: response.value }),
        ...(response.confirmed === undefined ? {} : { confirmed: response.confirmed }),
        ...(response.cancelled === undefined ? {} : { cancelled: response.cancelled }),
      }),
    ),
  );
  answers.forEach(({ response }, index) => {
    if (results[index] !== "invalid") clearUIRequest(ui, response.id);
  });
  return results;
}

/**
 * Stop's sweep: every open request of the conversation answered `cancelled` and taken down, in the
 * caller's commit. Stop aborts the calls first, so their deliveries are `closed`; a call Stop did
 * not abort wakes with `cancelled` instead of sleeping on a card nobody can see.
 */
export async function cancelAllUI(tx: Tx, conversationId: ConversationId): Promise<void> {
  const ui = await tx.doc(DurableUI, conversationId);
  await answerUI(
    tx,
    conversationId,
    Object.entries(ui.requests).map(([id, { taskId }]) => ({
      taskId,
      response: { id, cancelled: true },
    })),
  );
  ui.requests = {};
  if (ui.suggestions?.request !== undefined) delete ui.suggestions;
}

/** Display metadata for extension-generated inputs, keyed by stable submission
 * request ID. Publish BEFORE submit so live projection cannot expose raw input
 * while waiting for metadata. Model content and admission remain Harness-owned.
 * This is not an extension-name or message-text rendering convention.
 */
export const DurableInputCards = defineDoc<{
  requests: Record<string, TranscriptCard>;
}>({
  kind: "oppi.input-cards",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ requests: {} }),
  // Written for every extension-generated input; a base bounds its replay.
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});
