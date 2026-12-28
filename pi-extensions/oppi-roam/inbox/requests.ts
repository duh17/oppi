// Roam's requests as a phone reads and answers them, through Roam's own `RequestInbox` and `Request`, as the signed-in
// person. Roam decides who may answer and takes one settling answer; what is checked here is only what Roam can't know:
// that the request is still the one the phone showed.

import { createHash } from "node:crypto";
import { checkValue, type Ctx, type Host, type PiRoamPrincipal, Question, type Reference, Request, type RequestId, RequestInbox, type RequestView, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { People } from "@earendil-works/pi-roam/v1/server";
import { ConversationChoice } from "@earendil-works/pi-roam/v1/sessions";
import { type AskAnswer, AskedFiles, type AskInput, answerWords } from "../ask/contract.ts";
import { askOf } from "../ask/phone.ts";
import { errorLine, redactLogString } from "../core/oppi.js";
import { DevicePaired } from "../pairing/paired-request.ts";
import { refused } from "../phone/follow.ts";
import { chatLink } from "../phone/link-to.ts";
import { PairDevice } from "../phone/pair-request.ts";
import { type AskedBy, askers } from "./askers.ts";
import { sessionAt } from "../phone/session.ts";
import { SessionFailed } from "./failed-request.ts";

/** What a phone says of a request only Roam's own form can answer. */
export const ELSEWHERE = "Answer it in Pi Roam on your computer.";

/** How Roam names a session's agent: after the session's name. */
const AGENT = "'s agent";
/** How it names every plugin. */
const PLUGIN = "Plugin";
export const askedByPlugin = ({ asker }: RequestView): boolean => asker === PLUGIN;

export const openInbox = (ctx: Ctx) => ctx.get(RequestInbox, {});
export type Inbox = Awaited<ReturnType<typeof openInbox>>;

/** The session `view` comes from, itself or a subagent of its; undefined for what no session asked. */
export const askedIn = ({ conversation }: RequestView): string | undefined => conversation?.session;
/** Whether `view` comes from a session Roam doesn't name to this person. */
export const hidesSession = (view: RequestView) => askedIn(view) === undefined && (view.asker === "Agent" || view.asker.endsWith(AGENT));
/**
 * Whether the phone shows `view`. Not a device that wants to pair, which the app's own sheet asks about, nor the notice of
 * one that was: the phone it is about could answer that away. The app tells each phone of the others itself.
 */
export const onPhone = ({ type }: Pick<RequestView, "type">) => type !== PairDevice.name && type !== DevicePaired.name;
type Here = { readonly workspace: string; readonly name: string; readonly parent?: string };
/** What was found out of one request: the session a plugin asks it for, and the chat that shows it (`due.ts`). */
type Found = { asked?: { readonly session: Here | undefined }; shown?: Promise<string | undefined> };
/**
 * By the ctx it was read with, while the request waits. A ctx keeps every reference it got until it ends, a released one
 * too, and one that follows the Inbox lasts for days: what is looked at again and again is asked for once.
 */
const found = new WeakMap<Ctx, Map<string, Found>>();
export function foundOf({ request }: RequestView, ctx: Ctx): Found {
  const all = found.get(ctx) ?? new Map<string, Found>();
  found.set(ctx, all);
  const one = all.get(request) ?? {};
  all.set(request, one);
  return one;
}
/** What waits for `ctx`'s person, the newest first. */
export async function waitingNow(inbox: Inbox, ctx: Ctx): Promise<RequestView[]> {
  const rows = (await inbox.actionablePage({ limit: 100 }, ctx)).rows.filter(onPhone);
  const [known, open] = [found.get(ctx), new Set<string>(rows.map(({ request }) => request))];
  for (const id of known?.keys() ?? []) if (!open.has(id)) known?.delete(id);
  return rows;
}
/** The sessions something waiting for `ctx`'s person comes from. */
export const sessionsAsking = async (inbox: Inbox, ctx: Ctx): Promise<ReadonlySet<string>> => chatsOf(await waitingNow(inbox, ctx), ctx);
/** The chats `views` belong to (`chatOfRequest`). */
export const chatsOf = async (views: readonly RequestView[], ctx: Ctx): Promise<ReadonlySet<string>> =>
  new Set((await Promise.all(views.map((view) => chatOfRequest(view, ctx)))).flatMap((chat) => chat ?? []));
/** The chat `view` belongs to: the session that asks, or the one a plugin says it asks for. */
export const chatOfRequest = async (view: RequestView, ctx: Ctx): Promise<string | undefined> => askedIn(view) ?? (await askedFor(view, ctx))?.workspace;
/**
 * The session a plugin says it asks `view` for, where `ctx`'s person may open that. Only one in the place the request is
 * about: any other would take the request out from behind that place's lock on the phone.
 */
async function askedFor(view: RequestView, ctx: Ctx) {
  const chat = askedByPlugin(view) ? askers.now(view.request)?.chat : undefined;
  if (chat === undefined) return undefined;
  const found = foundOf(view, ctx);
  if (found.asked === undefined) {
    const session = await sessionHere(chat, ctx);
    // It may open later, as while Roam starts, and a refused one leaves nothing in `ctx`.
    if (session === undefined) return undefined;
    // Asked about the session itself, or about a place it is in.
    found.asked = { session: session.workspace === view.workspace || (await isWithin(session.parent, view.workspace, ctx)) ? session : undefined };
  }
  return found.asked.session;
}
async function isWithin(place: string | undefined, above: string, ctx: Ctx): Promise<boolean> {
  try {
    for (let at = place; at !== undefined; at = (await ctx.get(Workspace, { workspace: at as WorkspaceId })).info.value.parent ?? undefined) if (at === above) return true;
  } catch {
    // Not theirs to see: the request stays where it is.
  }
  return false;
}
/** Whether this sign-in's phone has the Inbox open; set while the Inbox part runs. */
export const inboxOpen: { now: (signIn: string | undefined) => boolean } = { now: () => false };

export type Asked = { readonly question: string; readonly choices?: readonly string[] };
/** What `view` asks when it is Roam's own question; undefined for any other type, whose answer only its own page knows. */
export function questionOf({ type, input }: RequestView): Asked | undefined {
  if (type !== Question.name || checkValue(Question.input, input) !== undefined) return undefined;
  const { question, choices } = input as unknown as Asked;
  return { question, ...(choices ? { choices: [...new Set(choices)] } : {}) };
}

/** Roam's request for a sign-in at an MCP server, which it exports to nobody. */
const MCP_SIGN_IN = "pi.mcp.sign-in";
/** What `view` waits for, in the words of an Oppi server's alerts. */
export const waitsFor = (view: RequestView): "question" | "auth" | "permission" => (questionOf(view) ?? askOf(view) ? "question" : view.type === MCP_SIGN_IN ? "auth" : "permission");

/** Why `view`'s question is asked, in one line, without what looks like a secret; undefined when it doesn't say. */
export const whyOf = (view: RequestView): string | undefined => (questionOf(view) ? errorLine(view.why, redactLogString) : undefined);

/** Changes with anything a person decides by. */
export const printOf = ({ type, description, why, input }: RequestView) =>
  createHash("sha256").update(JSON.stringify([type, description, why, input])).digest("base64url").slice(0, 16);

/** Who asks, in the words of Roam's Inbox: a session, a subagent in it, a person, a plugin (by its own name, `askers.ts`); and where. */
export type Source = {
  readonly who: string;
  readonly place: string;
  readonly session?: string;
  /** What opens that chat in the app. */
  readonly link?: string;
  /** The project it is about, by its id. */
  readonly project?: string;
  /** Whose locks hold it on a phone, by ids; empty when Roam doesn't let this person know. */
  readonly home: { readonly session?: string; readonly workspace?: string };
  readonly plugin?: AskedBy;
};
const STEP = " › ";
/** `server`: this Pi's fingerprint, for the link. */
export async function sourceOf(view: RequestView, ctx: Ctx, server?: string): Promise<Source> {
  const { request, type, asker, place, workspace, conversation } = view;
  // Nobody asks: this plugin tells of a session that failed.
  const failed = asker === PLUGIN && type === SessionFailed.name;
  // Only for what Roam says a plugin asked: its word never hides a person's or an agent's name.
  const plugin = asker === PLUGIN && !failed ? askers.now(request) : undefined;
  const name = asker.endsWith(AGENT) ? asker.slice(0, -AGENT.length) : undefined;
  const steps = place.split(STEP);
  if (steps[0] === "Root") steps.shift();
  const asking = (await askedFor(view, ctx)) ?? (await sessionHere(conversation?.session ?? workspace, ctx));
  // A session's own request waits in the session, as does the word that it failed: its project is the step above.
  const own = failed ? asking?.name : name;
  if (own !== undefined && steps.at(-1) === own) steps.pop();
  const session = conversation?.session ?? asking?.workspace;
  const project = asking ? asking.parent : conversation ? undefined : (workspace as string);
  // What nobody could read as a session is a project, unless a session raised it.
  const home = hidesSession(view) ? {} : { ...(session ? { session } : {}), ...(project ? { workspace: project } : {}) };
  const subagent = conversation && (await subagentOf(conversation, ctx));
  const who = subagent ? `${subagent}, a subagent of ${name ?? asker}` : failed ? "Pi Roam" : (plugin?.title ?? name ?? asker);
  return { who, place: steps.join(STEP) || "Global", home, ...(session ? { session, link: chatLink(session, server) } : {}), ...(project ? { project } : {}), ...(plugin ? { plugin } : {}) };
}
/** `workspace` when it is a session: where a plugin's or a person's request in a chat leads, and the project it is in. */
async function sessionHere(workspace: string, ctx: Ctx): Promise<Here | undefined> {
  try {
    const { workspace: session, name, parent } = (await sessionAt(ctx, workspace)).info.value;
    return { workspace: session, name, ...(parent ? { parent } : {}) };
  } catch {
    return undefined;
  }
}
/** The subagent of conversation `key`, by its name; undefined for a session's main agent. */
export async function subagentOf({ session, key }: NonNullable<RequestView["conversation"]>, ctx: Ctx) {
  try {
    return (await ctx.get(ConversationChoice, { session, conversation: key as never })).name.value ?? undefined;
  } catch {
    return undefined;
  }
}

/** Reads request `id` as the person may read it at that moment, each time by the same reference (`found`); undefined for one gone, or not theirs. */
export function readerOf(id: string, ctx: Ctx): () => Promise<RequestView | undefined> {
  let held: Promise<Reference<typeof Request>> | undefined;
  return async () => {
    try {
      held ??= ctx.get(Request, { request: id as RequestId });
      return await (await held).read?.({}, ctx);
    } catch (error) {
      held = undefined;
      if (refused(error)) return undefined;
      throw error;
    }
  };
}
/** Request `id` as the person may read it now; undefined for one gone, or not theirs. */
export const readRequest = (id: string, ctx: Ctx): Promise<RequestView | undefined> => readerOf(id, ctx)();

/**
 * Closes request `id` of ours, about which nothing is left to ask, by `reply`; one settled already stays as it is. Roam lets
 * nobody but the owner close a plugin's request, so this is done as them.
 */
export async function closeAsOwner(host: Pick<Host<PiRoamPrincipal>, "root">, id: string, reply: { readonly answer: object } | { readonly why?: string }, root: Ctx): Promise<void> {
  const { person, name } = await (await root.get(People, {})).owner({}, root);
  await host.root(async (own) => {
    const as = own as Ctx;
    if (!(await readRequest(id, as))?.canAnswer) return;
    const respond = withTicks(await as.get(Request, { request: id as RequestId }), "respond");
    await ("answer" in reply ? respond?.answer(reply as never, as) : respond?.decline(reply, as));
  }, root, { principal: { kind: "person", person, name } as PiRoamPrincipal });
}

/** An answer in the person's words, the choice at a place of the question's, one to a question of our kind (`ask/`), or a decline. */
export type Reply = { readonly text: string } | { readonly choice: number } | AskAnswer | "decline";

/** Request `id` as it is now, with Roam's own way to answer it; throws, in words the app shows, when it is settled, gone or not theirs. */
export async function openRequest(id: string, ctx: Ctx) {
  const view = await readRequest(id, ctx);
  if (view === undefined) throw new Error("This request is gone.");
  if (!onPhone(view)) throw new Error("Answer this in Pi Roam on your computer.");
  if (view.outcome !== null || view.youAnswered) throw new Error("This is already answered.");
  const respond = withTicks(await ctx.get(Request, { request: id as RequestId }), "respond");
  if (!view.canAnswer || respond === undefined) throw new Error("You can't answer this any more.");
  return { view, respond };
}

/**
 * Answers request `id` once, as `ctx`'s person; throws, in words the app shows, when it can't be or is no more what the
 * phone showed (`print`). `check` may refuse an answer, by its words, not a decline: it is asked last, once the person may give
 * this one.
 */
export async function answer(id: string, print: string | undefined, reply: Reply, ctx: Ctx, check: (view: RequestView, answer: string) => Promise<void> = async () => {}): Promise<void> {
  const { view, respond } = await openRequest(id, ctx);
  if (print !== undefined && print !== printOf(view)) throw new Error("This request changed. Read it again before you answer.");
  if (reply === "decline") return void (await respond.decline({}, ctx));
  if (typeof reply === "object" && "answers" in reply) {
    await check(view, answerWords(view.input as unknown as AskInput, reply));
    const trouble = await (await ctx.get(AskedFiles, { request: view.request })).trouble(reply, ctx);
    if (trouble !== null) throw new Error(trouble);
    return void (await respond.answer({ answer: reply }, ctx));
  }
  const asked = questionOf(view);
  if (asked === undefined) throw new Error("Answer this in Pi Roam on your computer.");
  const text = "choice" in reply ? asked.choices?.[reply.choice] : reply.text;
  if (!text?.trim()) throw new Error("The answer is empty.");
  await check(view, text);
  await respond.answer({ answer: { text } }, ctx);
}
