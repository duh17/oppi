// Starts what is due and follows each run to its end. All it knows is in the store: after a stop it goes on from there.

import {
  type Ctx,
  contribute,
  type EpochMs,
  type FacetHost,
  method,
  NO_TIME,
  obj,
  type PiRoamPrincipal,
  reportError,
  sessionOf,
  sleep,
  withCancel,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { People, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionControl } from "@earendil-works/pi-roam/v1/sessions";
import { Book } from "./book.ts";
import { Clock } from "./clock.ts";
import { type Reason, RunId, type RunState } from "./contract.ts";
import { schedulePlugin } from "./plugin.ts";
import { restOf, sessionsOf, within } from "./session.ts";
import { starter } from "./start.ts";
import { type Kept, type OpenRun, type RunOf, type ScheduleId, Store } from "./store.ts";
import { latest } from "./times.ts";

/** Between two looks while nothing is due and nothing runs: a computer that slept wakes with its timers late. */
const IDLE_MS = 15_000;
/** Between two looks at the runs under way. */
const BUSY_MS = 2_000;
/** A look this much later than planned means a sleep. */
const SLEPT_MS = 30_000;
/** How long a session gets to answer when it is stopped or read at a run's end: it may hang. */
const ANSWER_MS = 10_000;
/** How long past its limit a run is tried to be stopped while its session doesn't answer. */
const GRACE_MS = 10 * 60_000;
/** What was dealt with, or began, this far ahead of now was so by a wrong clock. */
const AHEAD_MS = 86_400_000;
const SAID_MAX = 600;
/** The last line of an answer nobody needs to read. */
const QUIET = /(?:^|\n)\W*nothing to report\W*$/i;

/** Roam's codes for a run that ended without an answer, in words. */
export const FAILURES: Readonly<Record<string, string>> = {
  model_error: "The model's answer failed",
  no_model: "Its model isn't available",
  interrupted: "Pi Roam stopped while it was answering",
  restart_limit: "It was cut off too many times",
  turn_limit: "It reached its limit of steps",
};

const dueRun = (schedule: ScheduleId, at: number) => `${schedule}:${at}` as RunId;

/** How many runs that never came to a start `keepTo` remembers. */
const KEPT_TO = 100;

export const Runner = schedulePlugin.local("runner", {
  version: 1,
  params: {},
  members: {
    /** Starts a run asked for by hand at once, not at the next look. */
    look: method(obj({})),
    /** A run about to be asked for uses `model`, which its person allowed, whatever its schedule or project says by its start. A restart of Roam forgets it. */
    keepTo: method(obj({ run: RunId, model: ModelChoice })),
  },
});

export function serveRunner(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(Runner, (_params, self) => {
    const runtime = self.registry(ServerRuntime);
    const clock = self.registry(Clock);
    const store = self.get(Store, {});
    const book = self.registry(Book);
    const people = self.get(People, {});
    const roam = () => runtime.value.host;
    const sessions = sessionsOf({ host: roam, things: self.get(Things, {}), people });
    const { findLeft, start, why } = starter({ host: roam, store, sessions, places: () => book.value, now: () => clock.value() });
    let wake: (() => void) | undefined;
    let looked = false;
    const look = () => {
      looked = true;
      wake?.();
    };
    // A test's clock that is moved looks at once.
    self.on(clock, look);
    self.on(book, look);

    /** What is being done for a run or a schedule now: one thing at a time, and each by itself, so one that hangs or throws holds up no other. */
    const busy = new Map<RunId | ScheduleId, { readonly over: boolean; readonly cancel: () => void }>();
    const handle = (run: RunId | ScheduleId, over: boolean, work: (ctx: Ctx) => Promise<unknown>, ctx: Ctx) => {
      const { context, cancel } = withCancel(ctx);
      const mine = { over, cancel };
      busy.set(run, mine);
      void work(context as Ctx)
        .catch((error: unknown) => void (context.abortSignal?.aborted || reportError("schedule: a run", error, ctx)))
        .finally(() => {
          if (busy.get(run) === mine) busy.delete(run);
        });
    };
    /** Since when a session that may be woken yet is as it is now. */
    const resting = new Map<RunId, { readonly as: string; readonly since: number }>();
    const rested = (run: RunId, as: string, ms: number) => {
      const before = resting.get(run);
      if (before?.as !== as) resting.set(run, { as, since: Date.now() });
      return before?.as === as && Date.now() - before.since >= ms;
    };

    /** A session's state when it was last looked at for a turn a person began. */
    const looks = new Map<RunId, string>();
    /** The runs that are being stopped at their limit. */
    const stopping = new Set<RunId>();
    const keepsTo = new Map<RunId, ModelChoice>();
    /** The starts a stop of Roam cut off, until each is taken up. */
    const cutOff = new Set<RunId>();

    const end = async ({ run }: OpenRun, { person }: Kept, state: RunState, reason: Reason, said: string, ctx: Ctx, quiet = false) => {
      const { session } = run;
      // Gone, it can't be read any more.
      const cost = session === null || reason === "gone" ? null : await within(ANSWER_MS, (own) => sessions.cost(person, session, own), ctx).catch(() => null);
      await store.end({ run: run.run, set: { state, reason, said: said.slice(0, SAID_MAX), session, cost, quiet } }, ctx);
      for (const each of [resting, looks, stopping]) each.delete(run.run);
      look();
    };
    /** Ends a run that never started, and puts away its session, unless a person wrote in it. */
    const drop = async (each: OpenRun, reason: Reason, said: string, ctx: Ctx) => {
      // As the store has it now: the start may have made it since.
      const { session } = (await store.run({ run: each.run.run }, ctx))?.run ?? each.run;
      const written = async () => within(ANSWER_MS, (own) => sessions.written(session!, own), ctx).catch(() => false);
      if (session !== null && (await sessions.facts(session, ctx)) && !(await written())) await sessions.archive(session, ctx);
      await store.end({ run: each.run.run, set: { state: "failed", reason, said: said.slice(0, SAID_MAX), session: null, cost: null, quiet: false } }, ctx);
      look();
    };

    /** A start that a stop cut off, with the session it had made. */
    const takenUp = async (each: OpenRun, { person }: Kept, place: { readonly name: string; readonly workspace: WorkspaceId }, ctx: Ctx): Promise<OpenRun> => {
      const { run } = each;
      let { session } = run;
      if (session === null)
        // Another run may take the one it finds at the same moment: then there may be one more.
        do session = (await within(ANSWER_MS, (own) => findLeft(place, person, each.countsFrom, own), ctx)) ?? null;
        while (session !== null && !(await store.made({ run: run.run, session }, ctx)));
      await store.again({ run: run.run }, ctx);
      cutOff.delete(run.run);
      return { ...each, run: { ...run, session } };
    };
    const begin = async (each: OpenRun, kept: Kept, ctx: Ctx) => {
      const place = book.value?.[each.schedule];
      if (place === undefined) return drop(each, "gone", "", ctx);
      if (place.workspace !== kept.place) return drop(each, "moved", "", ctx);
      try {
        await start(kept, place, cutOff.has(each.run.run) ? await takenUp(each, kept, place, ctx) : each, keepsTo.get(each.run.run), ctx);
        look();
      } catch (error) {
        if (ctx.abortSignal?.aborted) throw error;
        const { reason, said } = await why(error, each, kept, async (person) => (await people.named({ person }, ctx))?.name ?? "Its person");
        // Without words for a person the history says only that it failed.
        if (reason === "failed" && said === "") reportError("schedule: starting a run", error, ctx);
        await drop(each, reason, said, ctx);
      } finally {
        keepsTo.delete(each.run.run);
      }
    };

    /** Ends a run with its last answer. */
    const finish = (each: OpenRun, kept: Kept, said: string, ctx: Ctx) => end(each, kept, "done", "none", said.replace(QUIET, "").trim(), ctx, QUIET.test(said));

    /** Looks at a run under way: whether it has ended, rests and may be woken yet, or works. */
    const follow = async (each: OpenRun, kept: Kept, ctx: Ctx): Promise<"ended" | "rests" | "works"> => {
      const { run } = each.run;
      const session = each.run.session!;
      const ended = async (...how: [state: RunState, reason: Reason, said: string, ctx: Ctx, quiet?: boolean]) => {
        await end(each, kept, ...how);
        return "ended" as const;
      };
      const facts = await sessions.facts(session, ctx);
      if (facts === undefined) return ended("failed", "gone", "", ctx);
      const { summary } = facts;
      const now = JSON.stringify(facts);
      let theirs = false;
      if (summary && summary.answeredAt !== NO_TIME && looks.get(run) !== now) {
        theirs = await sessions.taken(session, summary.main, ctx);
        looks.set(run, now);
      }
      const { waits, closed } = await sessions.asked(session, ctx);
      if (!theirs) {
        await store.follow({ run, state: waits ? "waiting" : "working" }, ctx);
        // Busy: the main agent, or a subagent, whatever became of the main one.
        // Roam knows no time of an answer without a word: whether it hasn't begun or has ended so, its transcript says.
        if (waits || !summary || summary.busy > 0 || (summary.run === "idle" && summary.answeredAt === NO_TIME && !(await sessions.story(session, summary.main, ctx)).answered)) {
          resting.delete(run);
          // Its limit counts on from the answer.
          if (waits) stopping.delete(run);
          return waits ? "rests" : "works";
        }
      }
      const story = await sessions.story(session, summary!.main, ctx);
      // It was being stopped at its limit, and rests: some of its work may have been cut off.
      if (stopping.has(run)) return ended("failed", "limit", "", ctx);
      if (!story.theirs) {
        const { run: state, reason } = summary!;
        const rest = restOf({ untold: closed.some((request) => !story.told.has(request)), open: story.open && state === "idle", subagents: story.subagents });
        if (rest > 0 && !rested(run, now, rest)) return "rests";
        if (state === "failed") return ended("failed", "failed", FAILURES[reason ?? ""] ?? "", ctx);
        if (state === "stopped") return ended("failed", "stopped", "", ctx);
        const answer = await sessions.root(async (own) => (await own.get(SessionControl, { session: sessionOf(session) })).answer({}, own), ctx);
        if (answer.state === "working") return "works";
      }
      await finish(each, kept, story.said, ctx);
      return "ended";
    };

    /**
     * Ends a run at its time limit, once its session rests, but for what a person asked of an agent there: that goes on,
     * without a limit. A session that doesn't answer is tried again at the next look, and given up after `GRACE_MS`.
     */
    const cut = async (each: OpenRun, kept: Kept, ctx: Ctx) => {
      const { run, state } = each.run;
      if (state === "starting") return drop(each, "limit", "", ctx);
      const session = each.run.session!;
      // It may have ended while nobody looked.
      const now = await within(ANSWER_MS, (own) => follow(each, kept, own), ctx).catch(() => "works" as const);
      if (now !== "works") return;
      const hung = stopping.has(run);
      stopping.add(run);
      try {
        const main = (await sessions.facts(session, ctx))?.summary?.main;
        const story = main && (await within(ANSWER_MS, (own) => sessions.story(session, main, own), ctx));
        // It counts as written there, though the stop takes it back.
        if (await within(ANSWER_MS, (own) => sessions.queued(session, own), ctx)) await store.left({ run, chat: "kept" }, ctx);
        const worked = await within(ANSWER_MS, (own) => sessions.stop(session, story ? story.persons : new Set(), own), ctx);
        // All that still works there is a person's.
        if (story && !worked && !hung && (story.theirs || !story.open)) return await finish(each, kept, story.said, ctx);
      } catch (error) {
        if (ctx.abortSignal?.aborted) return;
        // Said once, however often it is tried.
        if (!hung) reportError("schedule: stopping a run", error, ctx);
        if (clock.value() - each.countsFrom <= kept.definition.limitMs + GRACE_MS) return;
      }
      await end(each, kept, "failed", "limit", "", ctx);
    };

    /** Puts away the session of an older run, unless a person wrote in it, or it works or waits for somebody. */
    const putAway = async ({ run, session }: RunOf["run"], ctx: Ctx) => {
      const facts = await sessions.facts(session!, ctx);
      const idle = facts?.attention !== "working" && !(await sessions.asked(session!, ctx)).waits;
      const kept = facts !== undefined && !(idle && !(await sessions.written(session!, ctx)));
      if (facts !== undefined && !kept) await sessions.archive(session!, ctx);
      await store.left({ run, chat: kept ? "kept" : "away" }, ctx);
    };

    /** Deals with what came due, each schedule by itself; answers the next time anything is. */
    const deal = (all: readonly Kept[], ctx: Ctx): number => {
      let soonest = Number.POSITIVE_INFINITY;
      const now = clock.value();
      for (const { schedule, definition, since, anchor, place } of all) {
        const { status, next, trigger, lateMs } = definition;
        const home = book.value?.[schedule]?.workspace;
        const moved = home !== undefined && home !== place && !definition.moved;
        if (!moved && status !== "active") continue;
        const ahead = since - now > AHEAD_MS;
        if (!moved && !ahead && next > now) soonest = Math.min(soonest, next);
        if ((!moved && !ahead && (next === NO_TIME || next > now)) || busy.has(schedule)) continue;
        handle(schedule, false, async (own) => {
          // Roam lets an Admin's agents move it, and tells nobody who did: a person decides anew, whoever it was.
          if (moved) return store.moved({ schedule }, own);
          if (ahead) return store.setBack({ schedule }, own);
          const at = (latest(trigger, since, now, anchor) ?? next) as EpochMs;
          // In an archived project nothing runs, and nothing is missed.
          if (home === undefined) return store.pass({ schedule, at }, own);
          return store.claim({ schedule, run: dueRun(schedule, at), at, late: now - at > Math.max(lateMs, 60_000) }, own);
        }, ctx);
      }
      return soonest;
    };

    self.onLive(async (ctx) => {
      const watch = await store.revision.watch(ctx);
      watch.start(async () => look());
      try {
        let tookUp = false;
        let last = Date.now();
        let wait = 0;
        while (!ctx.abortSignal?.aborted) {
          looked = false;
          // Its timers are this late only when the computer slept meanwhile.
          const slept = Date.now() - last - wait;
          last = Date.now();
          wait = BUSY_MS;
          if (slept > SLEPT_MS) {
            await store.slept({ ms: slept }, ctx);
            resting.clear();
          }
          if (book.value !== undefined) {
            if (!tookUp)
              for (const { run } of await store.open({}, ctx))
                if (run.state === "starting") cutOff.add(run.run);
                else if (run.state === "working") await store.again({ run: run.run }, ctx);
            tookUp = true;
            const all = await store.all({}, ctx);
            const soonest = deal(all, ctx);
            const open = await store.open({}, ctx);
            for (const each of open) {
              const kept = all.find(({ schedule }) => schedule === each.schedule);
              if (kept === undefined) continue;
              const { run, state } = each.run;
              if (each.countsFrom - clock.value() > AHEAD_MS) await store.again({ run }, ctx);
              const over = state !== "waiting" && !cutOff.has(run) && clock.value() - each.countsFrom > kept.definition.limitMs;
              const now = busy.get(run);
              if (now !== undefined && (now.over || !over)) continue;
              now?.cancel();
              handle(run, over, (own) => (over ? cut : state === "starting" ? begin : follow)(each, kept, own), ctx);
            }
            for (const { schedule, run } of await store.leaving({}, ctx))
              if (!busy.has(run.run) && book.value[schedule] !== undefined) handle(run.run, false, (own) => putAway(run, own), ctx);
            wait = Math.min(open.length > 0 ? BUSY_MS : IDLE_MS, soonest - clock.value());
          }
          wait = Math.max(200, wait);
          if (looked) continue;
          const woken = new Promise<void>((resolve) => (wake = resolve));
          await Promise.race([sleep(wait, ctx), woken]);
          wake = undefined;
        }
      } finally {
        await watch.stop();
      }
    });
    return {
      look: async () => {
        look();
        return null;
      },
      keepTo: async ({ run, model }) => {
        keepsTo.set(run, model);
        if (keepsTo.size > KEPT_TO) keepsTo.delete(keepsTo.keys().next().value!);
        return null;
      },
    };
  });
  // Something has to hold it: it runs from Roam's start, whoever looks.
  contribute(host, schedulePlugin.id("runs"), (own) => void own.get(Runner, {}));
}
