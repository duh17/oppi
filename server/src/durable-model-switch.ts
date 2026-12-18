import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import {
  AgentDoc,
  configure,
  ConversationBusy,
  defineDoc,
  LiveDoc,
  type Conversation,
  type ConversationId,
  type EntryId,
  type Harness,
  type RunFailure,
  type TaskId,
  type Tx,
} from "@earendil-works/pi-durable";
import {
  DURABLE_FAILURE_ENTRY_KIND,
  failureRunRequestId,
  recordRunFailureCard,
  switchRequestId,
} from "./durable-failure-cards.js";
import type { CardActionResult } from "./agent-backend.js";
import { DURABLE_CONTINUE_REQUEST_ID_PREFIX } from "./durable-request-ids.js";

/** Display-only transcript row: "Switched to <new>", with previous model and reason in body. */
export const MODEL_SWITCH_ENTRY_KIND = "oppi.model-switch";

/** A model a session can switch to: `provider/modelId` is its key. */
export type ModelChoice = { provider: string; modelId: string };

/**
 * A saved Agent's fallback models (`sessionDefaults.fallbackModels`), for the session that runs
 * it. Oppi switches only to these, in this order; it never picks a model itself.
 */
export interface ModelFallback {
  /** The list as the Agent says now, each resolved; an unavailable model is left out. */
  models(): readonly ModelChoice[];
  /** The session's row follows an automatic switch. */
  switched(model: ModelChoice): void;
}

/**
 * A model id as the session's registry resolves it (`resolveSessionSeedModel`), passed in so this
 * module needs no SDK backend.
 */
export type ResolveModel = (
  modelId: string,
) => { provider: string; id: string; name: string } | undefined;

/**
 * A session's `ModelFallback` from its Agent's list as it stands now (`models`), each entry
 * resolved by `resolve`; `switched` gets the new model's `provider/id`.
 */
export function agentModelFallback(
  resolve: ResolveModel,
  models: () => readonly string[] | undefined,
  switched: (model: string) => void,
): ModelFallback {
  return {
    models: () =>
      (models() ?? []).flatMap((id) => {
        const model = resolve(id);
        return model ? [{ provider: model.provider, modelId: model.id }] : [];
      }),
    switched: (model) => switched(modelKey(model)),
  };
}

/**
 * The automatic switches of the newest failed request: `after` is the failed run the last switch
 * continued, and `tried` every model that request ran on. A run that continues `after` and fails
 * again belongs to the same request, so each model is tried at most once for it.
 */
export const ModelFallbackDoc = defineDoc<{ after: number; tried: string[] }>({
  kind: "oppi.model-fallback",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ after: 0, tried: [] }),
  // Written once per automatic switch; a base bounds its replay.
  checkpointWhen: (_value, _ops, { deltasSinceBase }) => deltasSinceBase >= 64,
});

const QUOTA =
  /(?<![a-z0-9])429(?![a-z0-9])|rate.?limit|too many requests|quota|resource.?exhausted/i;

/** A run that failed on its model's quota or rate limit, after pi-durable's own retries. */
export function isQuotaFailure(failure: Pick<RunFailure, "reason" | "detail">): boolean {
  return failure.reason === "model_error" && QUOTA.test(failure.detail ?? "");
}

const modelKey = (model: ModelChoice): string => `${model.provider}/${model.modelId}`;

/** The reason a "Switched to" card names: `429` for a 429, else the error's first line, short. */
function shortReason(text: string | undefined): string {
  if (!text?.trim()) return "failed";
  if (/(?<![a-z0-9])429(?![a-z0-9])/i.test(text)) return "429";
  const line = text.trim().split("\n", 1)[0]?.trim() ?? "";
  return line.length <= 60 ? line : `${line.slice(0, 59)}…`;
}

/**
 * Switch the conversation to `to` and write its "Switched to" card, in the caller's commit after
 * its reads. `requestId` makes a retry write nothing.
 */
async function switchInCommit(
  tx: Tx,
  id: ConversationId,
  to: ModelChoice,
  from: ModelChoice | undefined,
  reason: string,
  requestId?: string,
): Promise<void> {
  await configure(tx, id, { model: { provider: to.provider, modelId: to.modelId } });
  const cause = from ? `${from.modelId}: ${reason}` : reason;
  const entry = await tx.appendEntry(id, {
    kind: MODEL_SWITCH_ENTRY_KIND,
    data: {
      card: {
        title: `Switched to ${to.modelId}`,
        body: `${cause}\n\nThis session stays on ${modelKey(to)} until you pick another model.`,
        accent: "info",
        at: Date.now(),
      },
    },
  });
  if (requestId)
    await tx.createSubmission({
      conversationId: id,
      requestId,
      type: "write",
      status: "done",
      entry: entry.id,
    });
}

function continueRequestId(taskId: TaskId | number): string {
  return `${DURABLE_CONTINUE_REQUEST_ID_PREFIX}${taskId}`;
}

/**
 * Continue failed run `taskId` on the context as it is; false when the conversation is busy
 * (someone sent something since, which then runs on the new model). One continue per failed run:
 * the queued-inputs continue (`continueAfterFailedRun`) shares its request id.
 */
async function continueRun(conversation: Conversation, taskId: TaskId | number): Promise<boolean> {
  try {
    await conversation.submit({ type: "continue", requestId: continueRequestId(taskId) }, context);
    return true;
  } catch (error) {
    if (error instanceof ConversationBusy) return false;
    throw error;
  }
}

/** The next fallback model this request has not tried, and the request's tried list so far. */
function pickNextFallback(
  models: readonly ModelChoice[],
  current: ModelChoice | undefined,
  doc: { after: number; tried: string[] } | undefined,
  chained: number | undefined,
): { next: ModelChoice; tried: string[] } | undefined {
  const tried =
    chained !== undefined && chained === doc?.after
      ? doc.tried
      : current
        ? [modelKey(current)]
        : [];
  const next = models.find(
    (model) =>
      !tried.includes(modelKey(model)) && (!current || modelKey(model) !== modelKey(current)),
  );
  return next ? { next, tried } : undefined;
}

/**
 * Whether an automatic fallback switch will take `failure` over (or already committed its switch
 * for `failure.taskId`), so the classic-event facade holds its settle instead of flashing `error`.
 */
export async function willFallbackSwitch(
  harness: Harness,
  conversationId: ConversationId,
  failure: RunFailure,
  fallback: ModelFallback | undefined,
): Promise<boolean> {
  if (!fallback || !isQuotaFailure(failure)) return false;
  const doc = await harness.snapshot(ModelFallbackDoc, conversationId, context);
  if (doc?.after === Number(failure.taskId)) return true;
  const models = fallback.models();
  if (!models.length) return false;
  const [chained, agent] = await Promise.all([
    continuedRun(harness, failure),
    harness.snapshot(AgentDoc, conversationId, context),
  ]);
  return pickNextFallback(models, agent?.model, doc, chained) !== undefined;
}

/**
 * On attach, if an automatic model switch committed for `failure` (`oppi-switch:run:<taskId>`)
 * before a crash could submit its continue (`oppi-continue:<taskId>`), submit it now as long as
 * `failure` is still the latest failure and no run is active.
 */
export async function resumeUncontinuedSwitch(
  harness: Harness,
  conversation: Conversation,
  failure: RunFailure,
): Promise<boolean> {
  const live = await harness.snapshot(LiveDoc, conversation.id, context);
  if (live?.run !== undefined || live?.runFailure?.taskId !== failure.taskId) return false;
  const needsContinue = await conversation.commit(async (tx) => {
    const id = conversation.id;
    if (!(await tx.submissionByRequest(id, switchRequestId(failure.taskId)))) return false;
    return (await tx.submissionByRequest(id, continueRequestId(failure.taskId))) === undefined;
  }, context);
  if (!needsContinue) return false;
  return continueRun(conversation, failure.taskId);
}

/** The failed run an Oppi continue in `failure`'s inputs continued, if any. */
async function continuedRun(harness: Harness, failure: RunFailure): Promise<number | undefined> {
  for (const id of failure.inputs) {
    const record = await (await harness.submission(id, context))?.status(context);
    const requestId = record?.type === "continue" ? record.requestId : undefined;
    if (requestId?.startsWith(DURABLE_CONTINUE_REQUEST_ID_PREFIX)) {
      const run = Number(requestId.slice(DURABLE_CONTINUE_REQUEST_ID_PREFIX.length));
      if (Number.isSafeInteger(run)) return run;
    }
  }
  return undefined;
}

/**
 * After a run that ended without an answer: on a quota or rate-limit failure, switch to the next
 * fallback model this request has not run on and continue it, leaving one "Switched to" card
 * (`"continued"`); otherwise, or once the list runs out, write the run's failure card, which
 * offers Switch model (`"failed"`). The switch's request id makes a second caller for the same
 * run idempotent.
 */
export async function settleRunFailure(
  harness: Harness,
  conversation: Conversation,
  failure: RunFailure,
  fallback: ModelFallback | undefined,
): Promise<"continued" | "failed"> {
  const models = fallback && isQuotaFailure(failure) ? fallback.models() : [];
  if (fallback && models.length) {
    const chained = await continuedRun(harness, failure);
    const switched = await conversation.commit(async (tx) => {
      const id = conversation.id;
      // Reads first: a table read after a table write is rejected.
      if (await tx.submissionByRequest(id, switchRequestId(failure.taskId))) return "switched";
      if (await tx.submissionByRequest(id, failureRunRequestId(failure.taskId))) return "failed";
      const current = (await tx.doc(AgentDoc, id)).model;
      const doc = await tx.doc(ModelFallbackDoc, id);
      const picked = pickNextFallback(models, current, doc, chained);
      if (!picked) return undefined;
      doc.after = Number(failure.taskId);
      doc.tried = [...picked.tried, modelKey(picked.next)];
      await switchInCommit(
        tx,
        id,
        picked.next,
        current,
        shortReason(failure.detail),
        switchRequestId(failure.taskId),
      );
      return picked.next;
    }, context);
    if (switched === "failed") return "failed";
    if (switched === "switched") {
      await continueRun(conversation, failure.taskId);
      return "continued";
    }
    if (switched) {
      fallback.switched(switched);
      await continueRun(conversation, failure.taskId);
      return "continued";
    }
  }
  await recordRunFailureCard(harness, conversation, failure);
  return "failed";
}

/** What `run_card_action`'s Switch model did. */
type SwitchResult = { switched: boolean; continued: boolean };

/**
 * `run_card_action` on a durable session: resolve the picked `model`, then Switch model… on the
 * card (`switchModelFromCard`). The answer names the model as `set_model`'s does, so the session
 * row follows it.
 */
export async function runSwitchModelAction(
  target: { harness: Harness; conversation: Conversation; resolve: ResolveModel },
  action: { entryId: EntryId; actionId: string; model: string | undefined },
  thinkingLevel: () => Promise<string | undefined>,
): Promise<CardActionResult> {
  if (!action.model) throw new Error("A model is required");
  const resolved = target.resolve(action.model);
  if (!resolved) throw new Error(`Model unavailable: ${action.model}`);
  const result = await switchModelFromCard(
    target.harness,
    target.conversation,
    action.entryId,
    action.actionId,
    { provider: resolved.provider, modelId: resolved.id },
  );
  const level = await thinkingLevel();
  return {
    success: true,
    provider: resolved.provider,
    id: resolved.id,
    name: resolved.name,
    ...(level ? { thinkingLevel: level } : {}),
    ...result,
  };
}

/**
 * Switch model… on failure card `entryId`: switch the conversation to `to`, with a "Switched to"
 * card when the model changes, then continue the failed run, unless anything ran since or the
 * conversation is busy: then the switch alone applies, and what was sent runs on the new model.
 */
async function switchModelFromCard(
  harness: Harness,
  conversation: Conversation,
  entryId: EntryId,
  actionId: string,
  to: ModelChoice,
): Promise<SwitchResult> {
  const { run, switched } = await conversation.commit(async (tx) => {
    const id = conversation.id;
    const entry = await tx.entry(entryId);
    const data =
      entry?.conversationId === id &&
      entry.kind === DURABLE_FAILURE_ENTRY_KIND &&
      entry.data &&
      typeof entry.data === "object" &&
      !Array.isArray(entry.data)
        ? entry.data
        : undefined;
    const card = data?.card;
    const actions =
      card && typeof card === "object" && !Array.isArray(card) ? card.actions : undefined;
    const offered =
      Array.isArray(actions) &&
      actions.some(
        (action) =>
          action !== null &&
          typeof action === "object" &&
          !Array.isArray(action) &&
          action.id === actionId &&
          action.kind === "pickModel",
      );
    const run = data?.run;
    if (!offered || typeof run !== "number")
      throw new Error(`Entry ${entryId} offers no action ${actionId}`);
    const current = (await tx.doc(AgentDoc, id)).model;
    if (current && modelKey(current) === modelKey(to)) return { run, switched: false };
    const body = card && typeof card === "object" && !Array.isArray(card) ? card.body : undefined;
    await switchInCommit(tx, id, to, current, shortReason(typeof body === "string" ? body : ""));
    return { run, switched: true };
  }, context);
  const live = await harness.snapshot(LiveDoc, conversation.id, context);
  const latest = live?.run === undefined && Number(live?.runFailure?.taskId) === run;
  return { switched, continued: latest && (await continueRun(conversation, run)) };
}
