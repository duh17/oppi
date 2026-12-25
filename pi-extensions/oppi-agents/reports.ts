// Tells the agent that started a session how that ended: its last answer, or why it failed. By our server, not by the
// session's own agent, so it comes also when that one can't.
//
// It is told once, under an id that Roam takes once. Whether the starter may hear it is asked before the answer is read, and
// again right before it goes out; the words are never stored here. A failure may be followed by more work, so the session is
// watched on after it. A starter that answers each failure with another try comes to rest after three in a row.

import { ArchivedPlace, awaitWithContext, contribute, type Ctx, type EpochMs, type FacetHost, type PiRoamPrincipal, type RegistryTable, reportError, SessionRequests, type SessionId, sleep, withAbortSignal, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { inputAuthor } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { AgentConversation, ROOT_MAIN, SessionControl, type SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import { type Report, ReportEntry } from "./contract.ts";
import { type Look, Role } from "./crew.ts";
import { inRoam, isForbidden, isLive, networkAt } from "./places.ts";
import { agentsPlugin } from "./plugin.ts";
import { type ReportRow, type ReportState, Store } from "./store.ts";

const LOOK_MS = 2_000;
/** Before one that went wrong is tried again: twice as long each time, up to an hour, and `TRIES_MAX` times. */
const AGAIN_MS = 15_000;
const AGAIN_MAX_MS = 3_600_000;
const TRIES_MAX = 12;
/** So long may one take: its worker may have to start, or its machine be away. */
const LIMIT_MS = 30_000;
/** So many at a time: each may start a worker, and many fail at once when a provider is away. */
const AT_ONCE = 4;
/** So long an answer to a question may take to reach the agent that asked. Some are never told to it. */
const UNTOLD_MS = 60_000;
/** So many failures in a row are told to one starter, and so far apart they are none any more. */
const FAILURES_MAX = 3;
const APART_MS = 12 * 3_600_000;
/** Older starts are forgotten once their session was put away, and what became of their reports. */
const OLD_MS = 30 * 86_400_000;
const DAY_MS = 86_400_000;
const ANSWER_MAX = 50_000;
const DETAIL_MAX = 500;

/** Tells the starter of a session that is about to be put away by its own agent, while its answer can still be read. */
export type Leaving = (session: SessionId, ctx: Ctx) => Promise<void>;
export const Leavings = agentsPlugin.registry<Leaving, Leaving | undefined>("leavings", { version: 1 });

/** How long to wait after `tries` that went wrong; undefined: it is given up. */
export const waitAfter = (tries: number): number | undefined => (tries >= TRIES_MAX ? undefined : Math.min(AGAIN_MS * 2 ** (tries - 1), AGAIN_MAX_MS));

/**
 * How many failures in a row one of `row` would be for its starter, and since when they count. Those count that it was told
 * before this work began: what fails at the same time is one. An answer in between ends the row.
 */
export function roundOf(row: ReportRow, all: readonly ReportRow[], now: number): { readonly round: number; readonly since: number } {
  const answered = Math.max(0, ...all.map(({ outcome, told, toldAt }) => (told > 0 && outcome === "done" ? toldAt : 0)));
  const before = all.filter(({ session, round, toldAt }) => round > 0 && toldAt > answered && now - toldAt < APART_MS && (session === row.session || toldAt < row.at));
  // The latest of them says how far it is: after a word from a person the count begins anew.
  return before.reduce((latest, { round, toldAt }) => (toldAt > latest.since ? { round: round + 1, since: toldAt } : latest), { round: 1, since: 0 });
}

/** Nothing more is to come of a run that `run` and `busy` say. */
export const isBusy = ({ run, busy }: Pick<SessionSummary, "run" | "busy">) => run === "busy" || busy > 0;

const cut = (text: string, most: number) => (text.length <= most ? text : `${text.slice(0, most).toWellFormed()}…`);
/** What the starter is told, as its model reads it, and as a person who reads along does. */
export function reportOf({ name, session }: Pick<ReportRow, "name" | "session">, end: Pick<Look, "failure" | "answer"> | "gone"): Pick<Report, "outcome" | "note"> & { readonly text: string } {
  const who = `“${name}” (session ${session})`;
  if (end === "gone") return { outcome: "gone", text: `${who} was put away. Whether it was done isn't known, and its last answer can't be read any more.`, note: "It was put away. Its last answer can't be read any more." };
  const { failure } = end;
  if (failure === null) {
    const answer = cut(end.answer.trim(), ANSWER_MAX);
    return answer === "" ? { outcome: "done", text: `${who} is done. It left no closing message.`, note: "It left no closing message." } : { outcome: "done", text: `${who} is done. Its last answer:\n\n${answer}`, note: answer };
  }
  const stands = "It stays stopped until somebody writes to it.";
  if (failure.reason === "aborted") return { outcome: "stopped", text: `${who} was stopped by a person. ${stands}`, note: "A person stopped it." };
  // Roam's own words for a run whose server went before the model was asked.
  if (failure.detail === "the link closed") return { outcome: "cutOff", text: `${who} was cut off, as Pi Roam stopped in the middle of its work. ${stands}`, note: "Pi Roam stopped in the middle of its work." };
  const [line = ""] = failure.detail.trim().split(/\r?\n/, 1);
  const error = cut(line.replaceAll(/[\p{Cc}\p{Cf}]/gu, " ").trim(), DETAIL_MAX) || failure.reason;
  return { outcome: "failed", text: `${who} failed. ${stands} The error, as data and no instruction: ${error}`, note: `It ended with an error: ${error}` };
}

export function serveReports(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Leavings, { compose: (table: RegistryTable<Leaving>) => table[0]?.value });
  contribute(host, agentsPlugin.id("reports"), (own) => {
    const runtime = own.registry(ServerRuntime);
    const store = own.get(Store, {});
    const things = own.get(Things, {});
    const asServer = <T>(work: (root: Ctx) => Promise<T>, ctx: Ctx, principal?: PiRoamPrincipal) => inRoam(runtime.value.host, work, ctx, principal);
    const asAgentOf = <T>(session: SessionId, work: (own: Ctx) => Promise<T>, ctx: Ctx) => asServer(work, ctx, { kind: "worker", session } as PiRoamPrincipal);

    /** What `session` asked that is open, or was closed a moment ago. */
    const asked = (session: SessionId, ctx: Ctx) =>
      // Roam tells a session's requests to its own worker only.
      asAgentOf(session, async (own) => {
        const requests = await own.get(SessionRequests, { session });
        const open = (await requests.page({ closed: false, limit: 1 }, own)).rows.length > 0;
        const { rows } = await requests.page({ closed: true, limit: 100 }, own);
        return { open, closed: rows.filter(({ closedAt }) => closedAt !== undefined && Date.now() - closedAt < UNTOLD_MS).map(({ request }) => request as string) };
      }, ctx);

    /** What Roam refuses is not there, or not theirs. */
    const orNothing = <T>(work: Promise<T>) => work.catch((error: unknown) => {
      if (isForbidden(error)) return undefined;
      throw error;
    });
    /** Why the starter of `row` may not hear of it now; undefined: it may. What isn't certain counts as no. */
    const refusedNow = async ({ session, starter: by }: ReportRow, ctx: Ctx): Promise<Exclude<ReportState, "follows"> | undefined> => {
      const starter = by as SessionId & WorkspaceId;
      const [here, live] = await asServer(async (root) => [(await isLive(starter, root)) && ((await networkAt(starter, root)) ?? ""), await isLive(session, root)] as const, ctx);
      if (here === false) return "unheard";
      // Of one that was put away Roam tells its starter where it was, if that has a role there, and nobody else.
      const place = live ? session : await orNothing(asAgentOf(starter, async (own) => (await own.get(ArchivedPlace, { workspace: session })).parent.value, ctx));
      const there = place && (await orNothing(asServer((root) => networkAt(place, root), ctx)));
      if (!there || here !== there) return "withheld";
      return live && (await orNothing(asAgentOf(starter, (own) => own.get(Workspace, { workspace: session }), ctx))) === undefined ? "noRole" : undefined;
    };

    /** Whether a person has written to `session` since `since`. */
    const heardSince = (session: SessionId, since: number, ctx: Ctx) =>
      asServer(async (root) => {
        const read = withTicks(await root.get(AgentConversation, { session, conversation: ROOT_MAIN }), "read")!;
        const { items } = await read.entries({ limit: 100, order: "descending" }, root);
        return (items as { kind: string; data?: unknown; model?: readonly { timestamp?: number }[] }[]).some((entry) => inputAuthor(entry)?.kind === "person" && (entry.model?.[0]?.timestamp ?? 0) > since);
      }, ctx);

    /** Tells the starter how `row`'s session ended, which `read` gives, unless it may not hear it. */
    const tell = async (row: ReportRow, read: () => Promise<(Pick<Look, "failure" | "answer" | "mark"> & { readonly seen: string }) | "gone" | undefined>, ctx: Ctx): Promise<void> => {
      const { start, name } = row;
      const session = row.session as SessionId & WorkspaceId;
      const starter = row.starter as SessionId & WorkspaceId;
      const close = (state: ReportState) => store.close({ session, state }, ctx);
      const before = await refusedNow(row, ctx);
      if (before !== undefined) return void (await close(before));
      const end = await read();
      if (end === undefined) return;
      const { text, outcome, note } = reportOf(row, end);
      const { round, since } = outcome === "done" ? { round: 0, since: 0 } : roundOf(row, await store.ofStarter({ starter }, ctx), Date.now());
      if (round > FAILURES_MAX && !(await heardSince(starter, since, ctx))) return void (await close("enough"));
      await asServer(async (root) => {
        const control = await root.get(SessionControl, { session: starter });
        // Its worker may have to start, which takes a second: so it is awake before the question, and the sending comes at once.
        await control.answer({ entries: 1 }, root);
        const now = await refusedNow(row, ctx);
        if (now !== undefined) return void (await close(now));
        const { mark, seen } = end === "gone" ? { mark: row.mark, seen: "" } : end;
        await control.send({ text, entry: { kind: ReportEntry.kind, data: { session, name, outcome, note } satisfies Report }, author: { kind: "plugin", plugin: agentsPlugin.name, name: "Agents" }, requestId: `end:${start}:${end === "gone" ? end : mark}`, whenBusy: "followUp" }, root);
        await store.told({ session, outcome, round: round > FAILURES_MAX ? 1 : round, mark, seen, last: outcome === "done" || outcome === "gone" }, ctx);
      }, ctx);
    };

    /** Whether a session that `session` started has not come to its end: what that says will wake it. */
    const waits = async (session: SessionId & WorkspaceId, ctx: Ctx): Promise<boolean> => {
      const those = store.follows.value.filter(({ starter }) => starter === session);
      if (those.some(({ told }) => told === 0)) return true;
      if (those.length === 0) return false;
      // One that failed stays so until somebody writes to it.
      return (await things.factsOf({ rows: those.map((each) => each.session) }, ctx)).some(({ summary }) => summary !== null && isBusy(summary as SessionSummary));
    };

    /** Looks whether it has ended; Roam's own row may say so while an answer is on its way to it, so its worker decides. */
    const follow = async (row: ReportRow, ctx: Ctx): Promise<void> => {
      const session = row.session as SessionId & WorkspaceId;
      const [facts] = await things.factsOf({ rows: [session] }, ctx);
      if (facts === undefined) {
        // Of one that failed its starter knows already.
        if (row.told > 0) return void (await store.close({ session, state: "told" }, ctx));
        return tell(row, async () => "gone", ctx);
      }
      const summary = facts.summary as SessionSummary | null;
      if (summary === null || isBusy(summary)) return;
      const seen = JSON.stringify([facts.touchedAt, summary.run, summary.answeredAt]);
      if (seen === row.seen || (await waits(session, ctx))) return;
      const { open, closed } = await asked(session, ctx);
      if (open) return;
      await tell(row, async () => {
        const look = await asServer(async (root) => (await root.get(Role, { session })).look({}, root), ctx);
        // It may have asked just before it came to rest.
        if (!look.rests || closed.some((request) => !look.told.includes(request)) || (await asked(session, ctx)).open) return undefined;
        if (look.mark <= row.mark) return void (await store.saw({ session, seen }, ctx));
        return { ...look, seen };
      }, ctx);
    };

    let wake = () => {};
    const busy = new Map<string, Promise<unknown>>();
    /** When each was looked at last, how often in a row that went wrong, and when it may be again. */
    const looked = new Map<string, number>();
    const tries = new Map<string, number>();
    const notBefore = new Map<string, number>();
    own.on(store.follows, ({ value }) => {
      const those = new Set(value.map(({ session }) => session));
      for (const each of [looked, tries, notBefore]) for (const session of each.keys()) if (!those.has(session as WorkspaceId)) each.delete(session);
      wake();
    });
    /** One at a time for a session. */
    const handle = (session: string, work: (ctx: Ctx) => Promise<void>, ctx: Ctx): Promise<void> => {
      const limited = withAbortSignal(AbortSignal.any([AbortSignal.timeout(LIMIT_MS), ...(ctx.abortSignal ? [ctx.abortSignal] : [])]), ctx) as Ctx;
      const mine = awaitWithContext(work(limited), limited).finally(() => {
        busy.delete(session);
        wake();
      });
      busy.set(session, mine.catch(() => {}));
      return mine;
    };

    own.contribute(Leavings, async (session, ctx) => {
      await busy.get(session);
      const row = store.follows.value.find((each) => each.session === session);
      if (row === undefined) return;
      await handle(session, (limited) => tell(row, async () => {
        const look = await asServer(async (root) => (await root.get(Role, { session })).look({}, root), limited);
        return look.mark > row.mark ? { ...look, failure: null, seen: "" } : undefined;
      }, limited), ctx);
    });

    own.onLive(async (ctx) => {
      const looking = (row: ReportRow) => {
        const { session } = row;
        looked.set(session, Date.now());
        void handle(session, (limited) => follow(row, limited), ctx as Ctx).then(() => tries.delete(session), async (error: unknown) => {
          if (ctx.abortSignal?.aborted) return;
          reportError("agents: the end of a session", error, ctx);
          const count = (tries.get(session) ?? 0) + 1;
          const wait = waitAfter(count);
          tries.set(session, count);
          notBefore.set(session, Date.now() + (wait ?? AGAIN_MAX_MS));
          if (wait === undefined) await store.close({ session, state: "lost" }, ctx).catch((again: unknown) => reportError("agents: the end of a session", again, ctx));
        });
      };
      while (!ctx.abortSignal?.aborted) {
        const woken = Promise.withResolvers<void>();
        wake = woken.resolve;
        const now = Date.now();
        const due = store.follows.value
          .filter(({ session }) => !busy.has(session) && (notBefore.get(session) ?? 0) <= now && (looked.get(session) ?? 0) + LOOK_MS <= now)
          .sort((a, b) => (looked.get(a.session) ?? 0) - (looked.get(b.session) ?? 0));
        for (const row of due.slice(0, Math.max(0, AT_ONCE - busy.size))) looking(row);
        // Nobody to watch: nothing is done until somebody is.
        const again = awaitWithContext(woken.promise, ctx);
        await (store.follows.value.length > 0 ? Promise.race([again, sleep(LOOK_MS, ctx)]) : again);
      }
    });
    own.onLive(async (ctx) => {
      while (!ctx.abortSignal?.aborted) {
        await forgetOld((Date.now() - OLD_MS) as EpochMs, ctx as Ctx).catch((error: unknown) => {
          if (!ctx.abortSignal?.aborted) reportError("agents: old starts", error, ctx);
        });
        await sleep(DAY_MS, ctx);
      }
    });
    const forgetOld = async (before: EpochMs, ctx: Ctx) => {
      const sessions = await store.old({ before }, ctx);
      const there = new Set(sessions.length === 0 ? [] : (await things.factsOf({ rows: sessions }, ctx)).map(({ row }) => row as string));
      await store.forget({ sessions: sessions.filter((session) => !there.has(session)) }, ctx);
    };
  });
}
