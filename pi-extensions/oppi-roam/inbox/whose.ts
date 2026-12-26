// Whose a session is, read from Roam as the person: Roam tells nobody which agent made one, but gives a person who makes
// one a role of their own there, and says who sent each message in it.

import { type Ctx, type Host, isChordError, type PersonId, type PiRoamPrincipal, ShareList, type SignInId, until, withAbortSignal, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { Things } from "@earendil-works/pi-roam/v1/server";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { Gone, isGone, refused } from "../phone/follow.ts";
import { openSession } from "../phone/session.ts";
import type { Senders } from "../phone/tool-kind.ts";
import { areTheirs, onlyPersonIn } from "../phone/tool-who.ts";
import { READ_MS } from "./lasting.ts";

/** How many entries back a person's own message is looked for. */
const LOOK_BACK = 1000;
type Entries = (query: { order: "descending"; limit: number; maxEntry?: never }, ctx: Ctx) => Promise<{ readonly items: readonly unknown[]; readonly more: boolean }>;
/** What the newest entries of a session say, for one person. */
export type Look = {
  /** Whether they wrote there; undefined when it is too long to tell. */
  readonly wrote: boolean | undefined;
  /** The newest answer's words. */
  readonly answer: string;
  /** The newest answer is to a message of theirs: no answer came between. */
  readonly toThem: boolean;
  /** The entry of the newest whole answer, or of their own message when that is newer; 0 when neither is near. */
  readonly since: number;
  /** The other people, and the sessions whose agents, wrote there; as far as was looked. */
  readonly people: ReadonlySet<string>;
  readonly sessions: ReadonlySet<string>;
};

const textOf = (message: JsonRecord | undefined) =>
  Array.isArray(message?.content) ? (message.content as JsonRecord[]).flatMap(({ type, text }) => (type === "text" ? [String(text)] : [])).join("") : "";
/** Whether `message` ended its run with a whole answer: no step of one, none that broke off. Roam's `answeredAt` counts those too. */
const isAnswer = (message: JsonRecord | undefined) =>
  message?.role === "assistant" &&
  message.stopReason !== "error" &&
  message.stopReason !== "aborted" &&
  Array.isArray(message.content) &&
  !(message.content as JsonRecord[]).some(({ type }) => type === "toolCall");

export async function lookBack(person: string, entriesOf: Entries, ctx: Ctx): Promise<Look> {
  let answer: string | undefined;
  let answers = 0;
  let since = 0;
  const people = new Set<string>();
  const sessions = new Set<string>();
  const look = (wrote: boolean | undefined): Look => ({ wrote, answer: answer ?? "", toThem: wrote === true && answers <= 1, since, people, sessions });
  let maxEntry: number | undefined;
  for (let seen = 0; seen < LOOK_BACK; ) {
    const page = await entriesOf({ order: "descending", limit: 100, ...(maxEntry ? { maxEntry: maxEntry as never } : {}) }, ctx);
    const entries = (page.items as Entry[]).toSorted((a, b) => b.id - a.id);
    for (const entry of entries) {
      const message = entry.model?.[0];
      if (entry.kind === "pi.assistant") {
        answer ??= textOf(message) || undefined;
        if (isAnswer(message)) {
          answers += 1;
          since ||= entry.id;
        }
      }
      const author = inputAuthor(entry);
      if (author === undefined || author.kind === "subagent" || author.kind === "conversation") continue;
      if (author.kind === "person" && author.person === person) {
        since ||= entry.id;
        return look(true);
      }
      if (author.kind === "person") people.add(author.person);
      if (author.kind === "agent") sessions.add(author.session);
    }
    seen += entries.length;
    const oldest = entries.at(-1)?.id ?? 0;
    if (!page.more || oldest <= 1) return look(false);
    maxEntry = oldest - 1;
  }
  return look(undefined);
}

/** What session `id` says, for `person`. It starts the session's process, which runs as long as `ctx` holds it. */
export async function lookAt(id: string, person: string, ctx: Ctx): Promise<Look> {
  const { entries } = (await openSession(ctx, id)).feed;
  if (entries === undefined) throw new Gone("Your role here doesn't let you read it.");
  return lookBack(person, entries as Entries, ctx);
}

/** The people with a role of their own right at session `id`: who made it (`made`), else whom it was shared with. */
async function peopleAt(id: string, ctx: Ctx): Promise<{ readonly made: boolean; readonly people: string[] }> {
  const { list } = await ctx.get(ShareList, { workspace: id as WorkspaceId, thing: "" as never });
  const rows = (await until(list, () => true, ctx)).rows.filter(({ rowHere }) => rowHere);
  const maker = rows.find(({ by }) => by.kind === "system" && by.as === "maker");
  return { made: maker !== undefined, people: (maker ? [maker] : rows).flatMap(({ party }) => (party.kind === "person" ? [party.person as string] : [])) };
}

/** Whether session `id` is still there, and not archived: read as the server, for a person it is closed to. */
const isLive = (id: string, host: Pick<Host<PiRoamPrincipal>, "root">, ctx: Ctx): Promise<boolean> =>
  host.root(async (root) => (await (await root.get(Things, {})).archivedOf({ workspaces: [id as WorkspaceId] }, root)).some(({ archived }) => !archived), ctx);

/** `unknown`: nobody is known to have made it or written in it, or it was a session that is archived or gone. */
export type Whose = "theirs" | "another's" | "unknown";
/**
 * Whose session `id` is, for `person`: theirs when they made it, wrote in it, or an agent of a session of theirs did.
 * One that is there and closed to them is another's. `known`: what the session was already seen to say.
 */
export async function whoseIs(id: string, person: string, host: Pick<Host<PiRoamPrincipal>, "root">, ctx: Ctx, known?: Look, asked: Set<string> = new Set()): Promise<Whose> {
  asked.add(id);
  try {
    const { people: here } = await peopleAt(id, ctx);
    if (here.includes(person)) return "theirs";
    const look = known ?? (await lookAt(id, person, ctx));
    if (look.wrote) return "theirs";
    if (here.length > 0 || look.people.size > 0) return "another's";
    const senders: Whose[] = [];
    for (const session of look.sessions) if (!asked.has(session)) senders.push(await whoseIs(session, person, host, ctx, undefined, asked));
    if (senders.includes("theirs")) return "theirs";
    return senders.length > 0 && !senders.includes("unknown") ? "another's" : "unknown";
  } catch (error) {
    if (!refused(error) && !isGone(error) && !isChordError(error, "gone")) throw error;
    return (await isLive(id, host, ctx)) ? "another's" : "unknown";
  }
}

type Paired = { readonly person: PersonId; readonly name: string; readonly signIn: SignInId };
/**
 * Whom session `id` acts for in a turn that `senders` led to: who wrote there; when nobody did, as in a schedule's run or one
 * another agent began, who made the session; and of one that no person made, the only one of the `paired` whose it is, or the
 * only person let in to it. Nobody when that isn't clear, and nobody whom another's agent wrote to in that turn: a session
 * counts as theirs by the rule of "Oppi Phone" (`areTheirs`).
 */
export async function actsFor(id: string, senders: Senders, paired: readonly Paired[], host: Pick<Host<PiRoamPrincipal>, "root">, ctx: Ctx): Promise<readonly string[]> {
  const reading = withAbortSignal(AbortSignal.timeout(READ_MS), ctx);
  /** As its own agents, or as `principal`. */
  const as = <T>(work: (own: Ctx) => Promise<T>, principal = { kind: "worker", session: id } as unknown as PiRoamPrincipal) => host.root((own) => work(own as Ctx), reading, { principal });
  const each = [...new Map(paired.map((phone) => [phone.person, phone])).values()];
  /** Those of `each` for whom `is` holds, asked as them. */
  const only = async (all: readonly Paired[], is: (person: PersonId, own: Ctx) => Promise<boolean>) => {
    const held = await Promise.all(all.map(({ person, name, signIn }) => as((own) => is(person, own), { kind: "person", person, name, signIn } as PiRoamPrincipal)));
    return all.filter((_, at) => held[at]);
  };
  const candidates = async (): Promise<readonly string[]> => {
    if (senders.people.length > 0) return senders.people;
    const here = await as((own) => peopleAt(id, own));
    if (here.made) return here.people;
    const theirs = await only(each, async (person, own) => (await whoseIs(id, person, host, own)) === "theirs");
    if (theirs.length > 0) return theirs.length === 1 ? [theirs[0]!.person] : [];
    const alone = await as((own) => onlyPersonIn(id, own));
    return alone ? [alone.person] : [];
  };
  const people = await candidates();
  if (senders.sessions.length === 0) return people;
  return (await only(each.filter(({ person }) => people.includes(person)), (person, own) => areTheirs(senders.sessions, person, own))).map(({ person }) => person);
}
