// What Roam tells of a run's session, and what is done to it.

import {
  ArchivedPlace,
  awaitWithContext,
  type Ctx,
  idOf,
  isChordError,
  type PersonId,
  type PiRoamPrincipal,
  type Reference,
  type RequestId,
  RolePlaces,
  SessionRequests,
  sessionOf,
  ShareList,
  sleep,
  ThingsList,
  until,
  withAbortSignal,
  withTicks,
  Workspace,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import type { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import type { People, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { AgentConversation, AgentKind, SessionControl, type SessionSummary, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";

/** So many sessions are looked up in one go: some 10 ms of work, after which Pi Roam gets to do something else. */
const IN_ONE_GO = 20;
/** So many are held at a time: to let go of thousands at once is long work, too. */
const HELD = 200;
/** Does `work` for `most` of `all` at a time. */
async function inTurns<T, R>(all: readonly T[], most: number, work: (some: readonly T[]) => Promise<readonly R[]>, ctx: Ctx): Promise<R[]> {
  const found: R[] = [];
  for (let from = 0; from < all.length; from += most) {
    if (from > 0) await sleep(0, ctx);
    found.push(...(await work(all.slice(from, from + most))));
  }
  return found;
}

/** The person may not start sessions there, or is gone. */
export class NoRight extends Error {}

const readingOf = async (session: WorkspaceId, conversation: ConversationKey, own: Ctx) => withTicks(await own.get(AgentConversation, { session: sessionOf(session), conversation }), "read");
type Transcript = NonNullable<Awaited<ReturnType<typeof readingOf>>>;
type Usage = { readonly totalTokens: number; readonly cost: { readonly total: number } };
/** Between two looks at whether a stopped session rests. */
const REST_MS = 300;
/** How far back a turn that began since the last look is looked for, in entries. */
const RECENT = 20;

/** Runs `work` for at most `ms`, also when it doesn't heed its context: a machine or worker may hang. */
export const within = <T>(ms: number, work: (ctx: Ctx) => Promise<T>, ctx: Ctx): Promise<T> => {
  const limited = withAbortSignal(AbortSignal.timeout(ms), ctx) as Ctx;
  return awaitWithContext(work(limited), limited);
};

/** The sum in dollars. Tokens without a price make it unknown (null), and nothing used says nothing: never 0. */
export function costOf(used: readonly Usage[]): number | null {
  if (used.some(({ totalTokens, cost }) => totalTokens > 0 && !(cost.total > 0))) return null;
  return used.reduce((sum, { cost }) => sum + cost.total, 0) || null;
}

/**
 * How long a session at rest must stay so before its run has ended, as something may wake it yet: an answer to a question
 * that hasn't reached its agent, for which its worker may have to start; an input it hasn't answered; a subagent's report.
 */
export const restOf = ({ untold, open, subagents }: { readonly untold: boolean; readonly open: boolean; readonly subagents: boolean }): number =>
  untold ? 60_000 : open ? 5_000 : subagents ? 1_000 : 0;

/** An entry of a transcript, as far as it is read here. */
export type Line = {
  readonly id: number;
  readonly data?: { readonly author?: { readonly kind: string }; readonly request?: string; readonly status?: string };
  readonly model?: readonly { readonly role: string; readonly stopReason?: string; readonly content: string | readonly { readonly type: string; readonly text?: string }[] }[];
};
const PAGE = 100;
/** The newest `most` entries, oldest first. */
const linesOf = async (read: Transcript, most: number, own: Ctx): Promise<Line[]> => {
  let lines: Line[] = [];
  for (let from = {}; ; from = { maxEntry: lines[0]!.id - 1 }) {
    const { items, more } = await read.entries({ limit: Math.min(PAGE, most - lines.length), ...from }, own);
    lines = [...(items as Line[]), ...lines];
    if (!more || lines.length >= most) return lines;
  }
};
const byPerson = ({ data }: Line) => data?.author?.kind === "person";
/**
 * What went on in a conversation, from its entries: the last answer before a person's own message began a turn
 * (`said`), whether one did (`theirs`; what counts for the run ends there), whether an input waits for its answer
 * (`open`) or the run's own has had one, with words or without (`answered`), and whether a person's message began the last turn (`now`). A person who writes in the middle of a turn, or
 * before the run's own message came, has begun none. `begun`: the first entry stands in the middle of a turn.
 */
export function talkOf(lines: readonly Line[], begun = false): { said: string; theirs: boolean; open: boolean; answered: boolean; now: "own" | "theirs" } {
  let said = "";
  let open = begun;
  let theirs = false;
  let heard = begun;
  let now: "own" | "theirs" = "own";
  for (const line of lines)
    for (const { role, stopReason, content } of line.model ?? []) {
      if (role === "user" && (line.data?.author ?? line.data?.request) !== undefined) {
        if (!open) {
          now = heard && byPerson(line) ? "theirs" : "own";
          theirs ||= now === "theirs";
          open = true;
        }
        heard ||= !byPerson(line);
      } else if (role === "assistant" && (stopReason === "stop" || stopReason === "length")) {
        open = false;
        if (!theirs) said = (typeof content === "string" ? content : content.map(({ text }) => text ?? "").join("")).trim() || said;
      }
    }
  return { said, theirs, open, answered: heard && !open, now };
}

/** Where sessions are, for one person; one in neither is gone, or not theirs to bring back. */
export type Chats = { readonly open: ReadonlySet<WorkspaceId>; readonly away: ReadonlySet<WorkspaceId> };

export function sessionsOf(roam: { readonly host: () => ServerRuntime["host"]; readonly things: Reference<typeof Things>; readonly people: Reference<typeof People> }) {
  const root = <T>(work: (ctx: Ctx) => Promise<T>, ctx: Ctx, principal?: PiRoamPrincipal): Promise<T> =>
    roam.host().root((own) => work(own as Ctx), ctx, ...(principal ? [{ principal }] : []));
  /** Runs `work` as `person`, with what Roam lets them do now. */
  const as = async <T>(person: PersonId, work: (ctx: Ctx) => Promise<T>, ctx: Ctx): Promise<T> => {
    const named = await roam.people.named({ person }, ctx);
    if (named === null) throw new NoRight();
    return root(work, ctx, { kind: "person", person, name: named.name } as PiRoamPrincipal);
  };

  /** The main conversation and every subagent, archived ones too. */
  const conversations = async (session: WorkspaceId, own: Ctx) => {
    const { list } = await own.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
    const { rows } = await until(list, (now) => now.rows.length > 0, own);
    const agent = await own.get(AgentKind.contract, { workspace: session, thing: idOf(AgentKind, rows[0]!)! });
    // The first list leaves out the archived ones, as a helper started for one answer is after it.
    const [live, archived] = await Promise.all([until(agent.conversations, () => true, own), until(agent.archivedSubagents, () => true, own)]);
    return [...live.rows, ...archived.rows];
  };
  /** Reads every conversation's transcript with `one`. */
  const transcripts = async <T>(session: WorkspaceId, one: (read: Transcript, own: Ctx, conversation: ConversationKey) => Promise<T>, own: Ctx): Promise<T[]> =>
    Promise.all(
      (await conversations(session, own)).map(async ({ conversation }) => {
        const read = await readingOf(session, conversation, own);
        if (read === undefined) throw new NoRight();
        return one(read, own, conversation);
      }),
    );
  const usageOf = async (read: Transcript, own: Ctx): Promise<Usage[]> => {
    const { docs } = (await until(read.view, (now) => now !== null, own)) as { docs: Record<string, unknown> };
    const { models = {}, tools = {} } = (docs["pi.usage"] ?? {}) as { models?: Record<string, Usage>; tools?: Record<string, Usage> };
    return [...Object.values(models), ...Object.values(tools)];
  };

  const holding = async (workspace: WorkspaceId, own: Ctx) => withTicks(await own.get(Workspace, { workspace }), "move");
  /** The place archived `session` would come back to, held by whoever may bring it back there and then sees it; else undefined. */
  const placeOf = async (session: WorkspaceId, own: Ctx, hold: (workspace: WorkspaceId) => ReturnType<typeof holding> = (workspace) => holding(workspace, own)) => {
    try {
      const { parent } = await own.get(ArchivedPlace, { workspace: session });
      return await hold(parent.value);
    } catch (error) {
      if (isChordError(error, "forbidden")) return undefined;
      throw error;
    }
  };

  return {
    root,
    as,
    /** What a person knows a project or session by: to agents and logs, Roam calls Global "Root". */
    nameOf: (workspace: WorkspaceId, ctx: Ctx): Promise<string> =>
      root(async (own) => {
        const { name, parent } = (await own.get(Workspace, { workspace })).info.value;
        return parent === null ? "Global" : name;
      }, ctx),
    /** What a refusal calls `person`. */
    called: async (person: PersonId, ctx: Ctx): Promise<string> => (await roam.people.named({ person }, ctx))?.name ?? "Its person",
    /** Whether `person` may make a `kind` in `place` themselves, by Roam's own rule. */
    mayMake: (person: PersonId, place: WorkspaceId, kind: string, ctx: Ctx): Promise<boolean> =>
      as(person, async (own) => {
        const { list } = await own.get(RolePlaces, { under: place, kind: "", containers: false, makes: kind, activity: false });
        return (await until(list, () => true, own)).rows.some(({ workspace }) => workspace === place);
      }, ctx).catch((error: unknown) => {
        if (error instanceof NoRight || isChordError(error, "forbidden")) return false;
        throw error;
      }),
    /** The sessions right in `place` that `person` made after `since`; none once they are gone. */
    madeBy: (person: PersonId, place: WorkspaceId, since: number, ctx: Ctx) =>
      as(person, async (own) => {
        const { list } = await own.get(RolePlaces, { under: place, kind: SessionWorkspace.name, containers: false, makes: "", activity: true });
        const { rows } = await until(list, () => true, own);
        const found: typeof rows[number][] = [];
        for (const row of rows) {
          if (row.path.at(-2)?.workspace !== place || (row.activity?.madeAt ?? 0) < since) continue;
          const shares = await until((await own.get(ShareList, { workspace: row.workspace, thing: "" as never })).list, () => true, own);
          // Roam gives whoever makes a session a role of their own there; it names no maker.
          if (shares.rows.some(({ party, rowHere }) => rowHere && party.kind === "person" && party.person === person)) found.push(row);
        }
        return found;
      }, ctx).catch((error: unknown) => {
        if (error instanceof NoRight || isChordError(error, "forbidden")) return [];
        throw error;
      }),
    /** Undefined: it is archived or removed. */
    facts: async (session: WorkspaceId, ctx: Ctx) => {
      const [facts] = await roam.things.factsOf({ rows: [session as never] }, ctx);
      return facts && { ...facts, summary: facts.summary as SessionSummary | null };
    },
    /** Whether anything asked in it waits for an answer, whoever asked and whoever may answer; and what closed last. */
    asked: (session: WorkspaceId, ctx: Ctx): Promise<{ waits: boolean; closed: RequestId[] }> =>
      // Roam tells a session's requests to its own worker only.
      root(async (own) => {
        const requests = await own.get(SessionRequests, { session: sessionOf(session) });
        // One after the other: a question that closes in between is in both, never in neither.
        const open = await requests.page({ closed: false, limit: 1 }, own);
        const closed = await requests.page({ closed: true, limit: PAGE }, own);
        return { waits: open.rows.length > 0, closed: closed.rows.map(({ request }) => request) };
      }, ctx, { kind: "worker", session: sessionOf(session) } as PiRoamPrincipal),
    /** What its transcripts say it used, as `person` may read them; null: not known. */
    cost: async (person: PersonId, session: WorkspaceId, ctx: Ctx): Promise<number | null> =>
      as(person, async (own) => costOf((await transcripts(session, usageOf, own)).flat()), ctx),
    /** Whether a person's own message began a turn lately. */
    taken: (session: WorkspaceId, main: ConversationKey, ctx: Ctx): Promise<boolean> =>
      root(async (own) => {
        const read = await readingOf(session, main, own);
        const lines = read === undefined ? [] : await linesOf(read, RECENT, own);
        return talkOf(lines, lines.length === RECENT).theirs;
      }, ctx),
    /** All that went on in it: `talkOf` its main conversation, and of every one, those at a turn a person began (`persons`), and the questions whose end was told. */
    story: (session: WorkspaceId, main: ConversationKey, ctx: Ctx) =>
      root(async (own) => {
        const all = await transcripts(session, async (read, inner, conversation) => ({ conversation, lines: await linesOf(read, Number.POSITIVE_INFINITY, inner) }), own);
        const lines = all.flatMap((each) => each.lines);
        const talks = all.map((each) => ({ conversation: each.conversation, ...talkOf(each.lines) }));
        return {
          ...(talks.find(({ conversation }) => conversation === main) ?? talkOf([])),
          subagents: all.length > 1,
          persons: new Set(talks.flatMap(({ conversation, now }) => (now === "theirs" ? [conversation] : []))),
          told: new Set(lines.flatMap(({ data }) => (data?.request !== undefined && data.status !== undefined ? [data.request] : []))),
        };
      }, ctx),
    /** Whether a person ever wrote in it, to an agent or to the people there. */
    written: (session: WorkspaceId, ctx: Ctx) => root(async (own) => (await transcripts(session, async (read, inner) => (await linesOf(read, Number.POSITIVE_INFINITY, inner)).some(byPerson), own)).some(Boolean), ctx),
    /** Whether a person's message waits there for an agent: a stop takes it back, and no transcript has it. */
    queued: (session: WorkspaceId, ctx: Ctx) =>
      root(async (own) => (await transcripts(session, async (read, inner) => {
        const { docs } = (await until(read.view, (now) => now !== null, inner)) as { docs: { "pi.inbox"?: { items: { entry?: Line }[] } } };
        return docs["pi.inbox"]?.items.some(({ entry }) => entry !== undefined && byPerson(entry)) === true;
      }, own)).some(Boolean), ctx),
    /** Stops the main agent and its subagents, but those in `spared`, until they rest; answers whether any worked. Roam tells the main one of each it stops, which wakes it. */
    stop: (session: WorkspaceId, spared: ReadonlySet<ConversationKey>, ctx: Ctx): Promise<boolean> =>
      root(async (own) => {
        const control = await own.get(SessionControl, { session: sessionOf(session) });
        let worked = false;
        for (let rested = 0; rested < 2; ) {
          const busy = (await conversations(session, own)).filter(({ conversation, run }) => run.kind === "busy" && !spared.has(conversation));
          worked ||= busy.length > 0;
          for (const { conversation } of busy) await control.stop({ conversation }, own);
          rested = busy.length > 0 ? 0 : rested + 1;
          await sleep(REST_MS, own);
        }
        return worked;
      }, ctx),
    /** Puts it away. */
    archive: (session: WorkspaceId, ctx: Ctx): Promise<void> =>
      root(async (own) => {
        const { parent } = (await own.get(Workspace, { workspace: session })).info.value;
        if (parent !== null) await withTicks(await own.get(Workspace, { workspace: parent }), "move")?.archiveWorkspace({ workspace: session, archived: true }, own);
      }, ctx),
    /** Which of `sessions` are there (`open`), and which are put away and `person` may bring back (`away`). */
    chats: async (person: PersonId, sessions: readonly WorkspaceId[], ctx: Ctx): Promise<Chats> => {
      const found = await inTurns(sessions, IN_ONE_GO, async (some) => roam.things.archivedOf({ workspaces: [...some] }, ctx), ctx);
      const put = found.filter(({ archived }) => archived).map(({ workspace }) => workspace);
      const theirs = await inTurns(put, HELD, (held) => as(person, async (own) => {
        // Most come back to the same few places.
        const places = new Map<WorkspaceId, ReturnType<typeof holding>>();
        const hold = (workspace: WorkspaceId) => {
          let place = places.get(workspace);
          if (place === undefined) places.set(workspace, (place = holding(workspace, own)));
          return place;
        };
        return inTurns(held, IN_ONE_GO, async (some) => (await Promise.all(some.map(async (session) => ((await placeOf(session, own, hold)) === undefined ? [] : [session])))).flat(), own);
      }, ctx), ctx);
      return { open: new Set(found.filter(({ archived }) => !archived).map(({ workspace }) => workspace)), away: new Set(theirs) };
    },
    /** Brings it back as `person`; one that is there stays as it is. False: it is gone. */
    restore: (person: PersonId, session: WorkspaceId, ctx: Ctx): Promise<boolean> =>
      as(person, async (own) => {
        await (await placeOf(session, own))?.archiveWorkspace({ workspace: session, archived: false }, own);
        // Read last: somebody else may have brought it back meanwhile.
        const [now] = await roam.things.archivedOf({ workspaces: [session] }, ctx);
        if (now?.archived) throw new NoRight();
        return now !== undefined;
      }, ctx),
  };
}
export type Sessions = ReturnType<typeof sessionsOf>;
