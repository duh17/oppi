// One session (or one of its subagents, `<session>.<conversation>`), held as the signed-in person: Roam's own rules
// decide what they see and may do.

import {
  awaitWithContext,
  type Ctx,
  type Host,
  idOf,
  isChordError,
  type PiRoamPrincipal,
  type SessionId,
  sessionOf,
  sleep,
  ThingsList,
  until,
  withAbortSignal,
  Workspace,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import type { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import { type MentionPart, Mentions } from "@earendil-works/pi-roam/v1/mentions";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { nearestDefaults } from "@earendil-works/pi-roam/v1/server/sessions";
import { AgentConversation, AgentKind, SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { AnsweringModel } from "./context.ts";
import { Gone, isGone, refused } from "./follow.ts";

/** A chat id the app sends: either a session's main chat (`<session>`) or one of its subagents (`<session>.<conversation>`). */
export type ChatTarget =
  | { readonly kind: "session"; readonly id: string; readonly session: string }
  | { readonly kind: "subagent"; readonly id: string; readonly session: string; readonly conversation: ConversationKey };

const CONVERSATION_KEY = /^[1-9]\d*$/;

/** Parses an Oppi chat id; rejects malformed subagent ids with `Gone`. */
export function parseChatId(id: string): ChatTarget {
  if (!id) throw new Gone("This is no session.");
  if (!id.includes(".")) return { kind: "session", id, session: id };
  const parts = id.split(".");
  if (parts.length !== 2) throw new Gone("This is no subagent.");
  const [session = "", conversation = ""] = parts;
  if (!session || !CONVERSATION_KEY.test(conversation)) throw new Gone("This is no subagent.");
  return { kind: "subagent", id, session, conversation: conversation as ConversationKey };
}

/** Session `id`'s workspace. A place's id is refused: what a phone does to a session must never reach a project. */
export async function sessionAt(ctx: Ctx, id: string) {
  const held = await ctx.get(Workspace, { workspace: id as WorkspaceId }).catch((error) => {
    if (refused(error) || isChordError(error, "invalid") || isChordError(error, "gone")) throw new Gone("This session is not available.");
    throw error;
  });
  if (held.info.value.kind !== SessionWorkspace.name) throw new Gone("This is no session.");
  return held;
}

/** Session `id`'s agent, as Roam's server has it: its worker isn't woken. */
export async function agentOf(ctx: Ctx, id: string) {
  const held = await sessionAt(ctx, id);
  const session: SessionId = sessionOf(id as WorkspaceId);
  const things = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
  const [row] = (await until(things.list, (list) => list.rows.length > 0, ctx)).rows;
  const thing = row && idOf(AgentKind, row);
  if (!thing) throw new Error("This session has no agent.");
  const agent = await ctx.get(AgentKind.contract, { workspace: session, thing });
  const main = await until(agent.main, (key) => key !== null, ctx);
  if (main === null) throw new Error("This session has no conversation.");
  return { session, name: held.info.value.name, agent, main };
}

/** How long a session's worker may take to say which model it has; one that sleeps starts for it, as for a message. */
const ASKED_MS = 2_500;
/** How long it may take to have the one chosen: it hears of a choice a moment later. */
const TAKES_UP_MS = 1_000;
const AGAIN_MS = 50;
const STARTING = "Pi Roam is still starting this chat. Nothing was sent. Try again.";
type Named = Pick<ModelChoice, "provider" | "model">;

/**
 * Every model that may answer the next message of conversation `conversation`, read as the server (`root`): the one its
 * session's worker has, once that is the one chosen for it. Both when the worker still has another after a while. It
 * throws when the worker has none or doesn't say, and never goes by the choice alone: the worker may answer with an
 * earlier one, whatever the server was told. `next`: the default a chat without a model is about to get.
 */
export async function answeringModels(root: Ctx, { session, agent }: Pick<OpenSession, "session" | "agent">, conversation: ConversationKey, next?: Named): Promise<Named[]> {
  const chosenNow = async () => (await until(agent.settings, () => true, root)).rows.find((row) => row.conversation === conversation)?.model ?? undefined;
  const first = withAbortSignal(AbortSignal.timeout(ASKED_MS), root);
  const worker = root.get(AnsweringModel, { session }, { readyTimeout: ASKED_MS });
  // Awaited below, where a failure is told.
  worker.catch(() => {});
  let late: number | undefined;
  for (;;) {
    // First the choice: one made after it was read is a change after the check.
    const chosen = await chosenNow();
    let has: Named | null;
    try {
      const ctx = late === undefined ? first : root;
      has = await awaitWithContext(worker.then((held) => held.read({ conversation }, ctx)), ctx);
    } catch (error) {
      if (root.abortSignal?.aborted) throw error;
      // Its start failed or takes long, or it runs this plugin from before it could say.
      throw new Error(STARTING);
    }
    late ??= Date.now() + TAKES_UP_MS;
    if (has && (chosen === undefined || (chosen.provider === has.provider && chosen.model === has.model))) return next && !chosen ? [next, has] : [has];
    if (!has && !chosen && next) return [next];
    if (Date.now() >= late) {
      if (!has || !chosen) throw new Error(`${STARTING} If it stays so, choose another model.`);
      return [chosen, has];
    }
    await sleep(AGAIN_MS, root);
  }
}

/** Which of `mentions` the agents of this chat may read now, in their order: none of a thing they have no right to, nor of a type Roam reads nothing of. */
export async function agentsRead({ session, conversation }: Pick<OpenSession, "session" | "conversation">, mentions: readonly MentionPart[], ctx: Ctx): Promise<readonly boolean[]> {
  const limited = withAbortSignal(AbortSignal.timeout(ASKED_MS), ctx);
  try {
    const worker = await ctx.get(Mentions, { session, conversation }, { readyTimeout: ASKED_MS });
    try {
      const check = withTicks(worker, "send")?.check({ mentions: mentions.map(({ type, subject }) => ({ type, subject })) }, limited);
      return (await allowed(check, "send to it")).map((found) => found === "readable");
    } finally {
      worker.release();
    }
  } catch (error) {
    if (ctx.abortSignal?.aborted || refused(error) || !(isChordError(error) || limited.abortSignal?.aborted)) throw error;
    throw new Error(STARTING);
  }
}

/** The name of subagent `conversation`; throws `Gone` for one that is none of this agent's. */
export async function subagentName({ agent, main }: Awaited<ReturnType<typeof agentOf>>, conversation: ConversationKey, ctx: Ctx): Promise<string> {
  if (conversation === main) throw new Gone("This is not a subagent.");
  const name = (await until(agent.settings, () => true, ctx)).rows.find((each) => each.conversation === conversation)?.name;
  if (name === undefined) throw new Gone("This subagent is not in this session.");
  return name;
}

/**
 * Session `id`'s agent and conversation (main, or the named subagent for `<session>.<conversation>`).
 * Roam refuses a session the person may not read, and a subagent id must name a registered subagent of that exact session.
 */
export async function openSession(ctx: Ctx, id: string) {
  const target = parseChatId(id);
  const of = await agentOf(ctx, target.session);
  const { session, agent, main } = of;
  if (target.kind === "subagent") {
    const name = await subagentName(of, target.conversation, ctx);
    const feed = await ctx.get(AgentConversation, { session, conversation: target.conversation });
    return { id: target.id, session, agent, conversation: target.conversation, feed, sessionName: of.name, subagentName: name };
  }
  const feed = await ctx.get(AgentConversation, { session, conversation: main });
  return { id: target.id, session, agent, conversation: main, feed, sessionName: of.name, subagentName: undefined };
}
export type OpenSession = Awaited<ReturnType<typeof openSession>>;

/** What a tick gives (`withTicks`), or an error in the reader's words when their role doesn't give it. */
export function allowed<T>(held: T | undefined, act: string): T {
  if (held === undefined) throw new Error(`Your role here doesn't let you ${act}.`);
  return held;
}

/**
 * Checks as the person (`ctx`) that `place` exists, is visible to them, and lets them create a session.
 * Refused/missing/invalid places throw `Gone` (404) so nothing leaks through server-privileged reads.
 */
export async function placeForNewSession(ctx: Ctx, place: string) {
  const held = await ctx.get(Workspace, { workspace: place as WorkspaceId }).catch((error) => {
    if (refused(error) || isChordError(error, "invalid") || isChordError(error, "gone")) throw new Gone("This place is not available.");
    throw error;
  });
  // One who may make other places here may not make sessions.
  return allowed(held.makes?.value.includes(SessionWorkspace.name) ? held.makeWorkspace : undefined, "start a session here");
}
/** Whether `placeForNewSession` lets them. */
export const mayStartIn = (ctx: Ctx, place: string): Promise<boolean> =>
  placeForNewSession(ctx, place).then(
    () => true,
    () => false,
  );

export async function createSession(
  ctx: Ctx,
  place: string,
  { name, model }: { name?: string | undefined; model?: { provider: string; model: string; thinking: string } | undefined },
): Promise<string> {
  const make = await placeForNewSession(ctx, place);
  const made = await make(
    {
      kind: SessionWorkspace.name,
      name: name ?? "New session",
      input: { ...(model ? { model } : {}), ...(name ? {} : { nameFromFirstMessage: true }) },
    },
    ctx,
  );
  return made.workspace;
}

export async function rename(ctx: Ctx, session: string, name: string): Promise<void> {
  const target = parseChatId(session);
  if (target.kind === "subagent") throw new Error("Subagents can't be renamed.");
  const trimmed = name.trim();
  if (trimmed === "") throw new Error("A session needs a name.");
  const held = allowed(withTicks(await sessionAt(ctx, target.session), "rename"), "rename it");
  await held.setName({ name: trimmed }, ctx);
}

/** Archives the session — or the subagent alone when `session` is `<session>.<conversation>`, never its parent session. */
export async function archive(ctx: Ctx, session: string): Promise<void> {
  const target = parseChatId(session);
  if (target.kind === "subagent") {
    const { agent, conversation } = await openSession(ctx, session);
    await allowed(withTicks(agent, "archive"), "archive it").archiveAgent({ conversation, archived: true }, ctx);
    return;
  }
  const { parent } = (await sessionAt(ctx, target.session)).info.value;
  const place = allowed(withTicks(await ctx.get(Workspace, { workspace: parent as WorkspaceId }), "move"), "archive it");
  await place.archiveWorkspace({ workspace: target.session as WorkspaceId, archived: true }, ctx);
}

/** A model as the app names it: `<provider>/<model>`, the provider a short name for Roam's provider thing. */
export type Model = {
  readonly id: string;
  readonly provider: string;
  /** What its person calls that provider, in Roam as in the app: for the eye alone, nothing is bound to it. */
  readonly providerName: string;
  readonly thing: string;
  readonly model: string;
  readonly name: string;
  readonly contextWindow: number;
  readonly reasoning: boolean;
};

export type Root = Pick<Host<PiRoamPrincipal>, "root">;
/**
 * What `work` reads as `ctx`'s person, in a scope of its own. A ctx keeps every reference it got until it ends, and that of an
 * open chat or a phone's event stream lasts for hours: what is read there again and again is read apart from it. `limit`:
 * how long it may take.
 */
export const apart = <T>(host: Root, work: (own: Ctx) => Promise<T>, ctx: Ctx, limit?: AbortSignal): Promise<T> =>
  host.root((own) => work(own as Ctx), limit ? withAbortSignal(limit, ctx) : ctx, { principal: ctx.principal as PiRoamPrincipal });

/** Runs `work` as the server, for the few reads Roam gives only to server code. */
export type AsServer = <T>(work: (root: Ctx) => Promise<T>) => Promise<T>;

/** How long to wait for every model provider to finish loading before listing what is ready. */
const MODELS_WAIT_MS = 5_000;

type ProviderRow = {
  readonly provider: unknown;
  readonly name: string;
  readonly providerName: string;
  readonly models: readonly { readonly model: unknown; readonly name: string; readonly contextWindow: number; readonly reasoning: boolean }[];
};

/** `rows` with the plain name the app knows each provider by. */
export function namedProviders<T extends { readonly providerName: string }>(rows: readonly T[]) {
  const ids = new Set<string>();
  // Nearest last in Roam's list, and the nearest login of a provider keeps its plain name.
  return rows.toReversed().map((row) => {
    const plain = row.providerName.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-");
    let id = plain;
    for (let count = 2; ids.has(id); count += 1) id = `${plain}-${count}`;
    ids.add(id);
    return { ...row, id };
  });
}

function flattenModels(rows: readonly (ProviderRow & { readonly id: string })[]): Model[] {
  return rows.flatMap((row) =>
    row.models.map((model) => ({
      id: `${row.id}/${model.model}`,
      provider: row.id,
      providerName: row.name,
      thing: row.provider as string,
      model: model.model as string,
      name: model.name,
      contextWindow: model.contextWindow,
      reasoning: model.reasoning,
    })),
  );
}

/** A model choice as Pi Roam's session defaults and agents store it. */
export type ModelChoice = { readonly provider: string; readonly model: string; readonly thinking: string };

/**
 * The model a session starts with where Session defaults say `configured`, matching Roam's own start composer
 * (`defaults.model ?? firstOffered(models)`): theirs if set, else the first model of the nearest provider with models.
 * When `thinking` is named, it applies over the configured default (else the configured level stays, or `"medium"` for
 * the first offered model). `undefined` only when Roam has no model at all.
 */
export function startingModel(
  configured: ModelChoice | null,
  models: readonly Model[],
  thinking?: string,
): { readonly choice: ModelChoice; readonly model: Model | undefined } | undefined {
  if (configured !== null) {
    return {
      choice: thinking === undefined ? configured : { ...configured, thinking },
      model: models.find((each) => each.thing === configured.provider && each.model === configured.model),
    };
  }
  const first = models[0];
  if (first === undefined) return undefined;
  return { choice: { provider: first.thing, model: first.model, thinking: thinking ?? "medium" }, model: first };
}

/** The model a new session or an unchosen chat starts with at `workspace`, by the nearest Session defaults, read as the server. */
export async function defaultModelIn(ctx: Ctx, workspace: WorkspaceId, models: readonly Model[], thinking?: string) {
  return startingModel((await nearestDefaults(workspace, ctx as Ctx<PiRoamPrincipal>)).model, models, thinking);
}

/** What the Session defaults set at one place choose; `from` is null for those of the place asked about itself. */
export type ChosenAt = { readonly from: string | null; readonly choice: ModelChoice | null };

/**
 * The model of a session made on the phone at a place without one named, of what is `chosen` there and above it, the
 * nearest first. As `startingModel`, but a place whose own defaults choose none goes by the nearest one above that
 * chooses one offered here, not by the first model offered: that is the model the app shows before it makes the session,
 * and the one it asks about. `from` is where it is chosen, undefined for the first model offered, which nobody chose.
 */
export function choiceForNew(chosen: readonly ChosenAt[], models: readonly Model[], thinking?: string) {
  for (const { from, choice } of chosen) {
    if (choice === null) continue;
    const model = models.find((each) => each.thing === choice.provider && each.model === choice.model);
    // Its own choice stands also when it isn't offered any more: the app says so.
    if (model || from === null) return { from, choice: thinking === undefined ? choice : { ...choice, thinking }, model };
  }
  const nearest = chosen[0];
  const start = startingModel(nearest?.choice ?? null, models, thinking);
  return start && { ...start, from: nearest?.choice ? nearest.from : undefined };
}

/** `choiceForNew` at `workspace`, its Session defaults read as the server. */
export async function modelForNew(ctx: Ctx, workspace: WorkspaceId, models: readonly Model[], thinking?: string) {
  const { list } = await ctx.get(ThingsList, { workspace, kind: SessionDefaultsKind.name, from: "" });
  const { rows } = await until(list, () => true, ctx);
  const chosen = rows.filter(({ hidden }) => !hidden).reverse().map(async ({ from }) => ({
    from,
    choice: (await nearestDefaults((from ?? workspace) as WorkspaceId, ctx as Ctx<PiRoamPrincipal>)).model,
  }));
  return choiceForNew(await Promise.all(chosen), models, thinking);
}

/**
 * The model providers agents in `workspace` may use, with their models: a session's own agents, or a new session's. `id`
 * is the plain name the app knows a provider by. Read as the server (`ctx`): Roam gives people the same list only in
 * pieces. Call it only for a workspace the person was let in to. Calls `onIncomplete` if providers had not finished loading
 * within `waitMs`.
 */
export async function providersIn(ctx: Ctx, workspace: WorkspaceId, agents: "own" | "new", waitMs = MODELS_WAIT_MS, onIncomplete?: () => void) {
  const models = await ctx.get(SessionModels, { workspace, agents });
  const worker = allowed(withTicks(models, "worker"), "list models");
  const limit = AbortSignal.timeout(waitMs);
  try {
    await until(worker.complete, (done) => done, withAbortSignal(limit, ctx));
  } catch (error) {
    if (!limit.aborted || ctx.abortSignal?.aborted) throw error;
    onIncomplete?.();
  }
  return namedProviders(await worker.list({}, ctx));
}

/** The models of `providersIn`, one list. */
export async function modelsIn(
  ctx: Ctx,
  workspace: WorkspaceId,
  agents: "own" | "new",
  waitMs = MODELS_WAIT_MS,
  onIncomplete?: () => void,
): Promise<Model[]> {
  return flattenModels(await providersIn(ctx, workspace, agents, waitMs, onIncomplete));
}

/** Waits for every model provider in `workspace` to finish loading and returns the complete model list. */
export async function modelsWhenComplete(ctx: Ctx, workspace: WorkspaceId, agents: "own" | "new", signal?: AbortSignal): Promise<Model[]> {
  const models = await ctx.get(SessionModels, { workspace, agents });
  const worker = allowed(withTicks(models, "worker"), "list models");
  const scoped = signal ? withAbortSignal(signal, ctx) : ctx;
  await until(worker.complete, (done) => done, scoped);
  return flattenModels(namedProviders(await worker.list({}, scoped)));
}
