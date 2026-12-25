// The Oppi app's Schedules screens, fed with these schedules in the app's own protocol (`server/src/routes/schedules.ts`
// of the Oppi repository), and whose name a run's message has in the app. Given to the Oppi plugin by name: where it isn't
// installed, Pi Roam ignores this.

import { createHash } from "node:crypto";
import { type Ctx, contribute, type EpochMs, type FacetHost, NO_TIME, type PersonId, type PiRoamPrincipal, plugin, reportError, sleep, Workspace, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { People, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { Book } from "./book.ts";
import { calendarOf, MAX_RANGE_MS } from "./calendar.ts";
import { Clock } from "./clock.ts";
import { CheckRefused, consentOf, type RequireAllowed } from "./consent.ts";
import { type Definition, type Draft, type Entry, type Model, type Run, type RunId, type ScheduleAgent, ScheduleKind, type Status, type Trigger } from "./contract.ts";
import { entriesFor, mayRead } from "./entries.ts";
import { messages, whyOf } from "./messages.ts";
import { modelsAt } from "./models.ts";
import { schedulePlugin } from "./plugin.ts";
import { seenOf } from "./proposal-text.ts";
import { Refusal, wordsOf } from "./refusals.ts";
import { type Chats, sessionsOf } from "./session.ts";
import { isRunText } from "./start.ts";
import { type ScheduleId, Store } from "./store.ts";

type Json = Record<string, any>;
type PhoneRequest = { readonly params: Readonly<Record<string, string>>; readonly query: URLSearchParams; readonly json: () => Promise<unknown>; readonly requireAllowed?: RequireAllowed };
type Route = (request: PhoneRequest, ctx: Ctx) => Promise<unknown>;
type RoutesOf = { readonly feature: string; readonly routes: Readonly<Record<string, Route>> };
const PhoneRoutes = plugin("oppi.mobile").registry<RoutesOf, unknown>("routes", { version: 1 });
type Asked = { readonly session: string; readonly messages: readonly { readonly id: number; readonly text: string }[] };
type SendersOf = { readonly names: (asked: Asked, ctx: Ctx) => Promise<Record<number, { name: string; symbol: string }>> };
/** What only an Oppi plugin that takes saved agents has: from then on it answers `GET /agents` itself where nobody else does. */
const PhoneAgents = plugin("oppi.mobile").registry<unknown, unknown>("agents", { version: 1 });
const PhoneSenders = plugin("oppi.mobile").registry<SendersOf, unknown>("senders", { version: 1 });

const RUNS = 2_000;
const UPCOMING = 200;
/** How long the answer to "Run now" waits for the run's session, for the app to link to it at once. */
const SESSION_MS = 5_000;
/** How often it is seen which Oppi plugin is there. */
const LOOK_MS = 5_000;
/** How soon after the first Resume of a moved schedule another is the same tap, and not a yes to what it said. */
const DOUBLE_TAP_MS = 2_000;
/** The app shows what a route throws word for word: only what was written for a person leaves here. */
const worded = (route: Route): Route => async (request, ctx) => {
  try {
    return await route(request, ctx);
  } catch (error) {
    if (error instanceof CheckRefused) throw error.cause;
    const words = wordsOf(error);
    // Once the phone has given up, what breaks off here is no fault.
    if (words === undefined && !ctx.abortSignal?.aborted) reportError("schedule: a route of the phone", error, ctx);
    throw new Refusal(words ?? "Something went wrong in Pi Roam. Try again.");
  }
};
/** The app shows no provider, and with an agent a person decides on that too: it can only leave the schedule the one it `has`. */
const refuseAgent = (action: Json | undefined, has: ScheduleAgent | null) => {
  if (action?.agentId && action.agentId !== has?.id) throw new Refusal("Choose the agent in Pi Roam on your computer.");
};
/** What the app is told went wrong, in words. */
const wrong = (run: Run) => {
  const why = whyOf(messages.in(undefined), run);
  return run.state === "failed" ? why : run.state === "skipped" ? `Skipped: ${why.charAt(0).toLowerCase()}${why.slice(1)}` : undefined;
};
/** For an app that shows it as skipped; one that doesn't know it takes it as failed, with "Skipped: …" as the reason. */
const skippedOf = ({ state }: Run) => (state === "skipped" ? { skipped: true } : {});
/** To the app a run is completed once it has started, however its session ends: "failed" reads as "Didn't start". */
const statusOf = ({ state, session }: Run) => (state === "starting" ? "claimed" : session === null ? "failed" : "completed");
const slotOf = ({ kind, at, run }: Run, trigger: Trigger) => (kind === "due" ? `${trigger.type}:${at}` : `manual:${run}`);
/** Its session if it can be opened. Put away it can't be, on the phone or in Roam, until its person brings it back. */
const sessionOf = ({ session }: Run, { open }: Chats) => (session !== null && open.has(session) ? session : undefined);
const archivedOf = ({ session }: Run, { away }: Chats) => (session !== null && away.has(session) ? { archivedSessionId: session } : {});
const when = (name: string, at: EpochMs) => (at === NO_TIME ? {} : { [name]: at });

const agentOf = ({ definition: { agent } }: Entry) => (agent === null ? {} : { agentId: agent.id });
const action = (entry: Entry) => ({ type: "new_session", workspaceId: entry.workspace, promptChars: entry.definition.prompt.length, ...agentOf(entry) });
const summary = (entry: Entry) => ({
  id: entry.schedule,
  name: entry.name,
  status: entry.definition.status,
  trigger: entry.definition.trigger,
  action: action(entry),
  version: entry.definition.version,
  createdAt: entry.definition.createdAt,
  updatedAt: entry.definition.updatedAt,
  ...(entry.definition.status === "archived" ? { archivedAt: entry.definition.updatedAt } : {}),
});
const runView = (run: Run, entry: Entry, chats: Chats) => {
  const error = wrong(run);
  const session = sessionOf(run, chats);
  return {
    id: run.run,
    scheduleId: entry.schedule,
    kind: run.kind,
    slotKey: slotOf(run, entry.definition.trigger),
    idempotencyKey: run.run,
    status: statusOf(run),
    ...skippedOf(run),
    action: action(entry),
    createdAt: run.at,
    updatedAt: Math.max(run.at, run.startedAt, run.endedAt),
    ...when("startedAt", run.startedAt),
    ...when("completedAt", run.endedAt),
    ...(session ? { sessionId: session } : {}),
    ...archivedOf(run, chats),
    ...(error ? { error } : {}),
  };
};
const PROGRAM: Partial<Record<Run["state"], string>> = { working: "working", waiting: "blocked", done: "done", failed: "error" };
const calendarRun = (run: Run, chats: Chats) => {
  const error = wrong(run);
  const state = PROGRAM[run.state];
  const session = sessionOf(run, chats);
  return {
    id: run.run,
    kind: run.kind,
    status: statusOf(run),
    ...skippedOf(run),
    createdAt: run.at,
    ...when("startedAt", run.startedAt),
    ...when("completedAt", run.endedAt),
    // Its session, which says it too, may be put away.
    ...(error ? { error } : {}),
    ...archivedOf(run, chats),
    ...(session === undefined
      ? {}
      : {
          session: {
            id: session,
            status: run.state === "working" ? "busy" : "ready",
            // Left out while it isn't known: 0 would say it was free.
            ...(run.cost === null ? {} : { cost: run.cost }),
            ...(state ? { programStatus: { state, ...(state === "blocked" ? { kind: "question" } : {}), ...(error ? { message: error } : {}), since: run.endedAt || run.startedAt || run.at } } : {}),
            ...when("settledAt", run.endedAt),
          },
        }),
  };
};

export function servePhone(host: FacetHost<PiRoamPrincipal>): void {
  contribute(host, schedulePlugin.id("phone"), (own) => {
    const store = own.get(Store, {});
    const things = own.get(Things, {});
    const book = own.registry(Book);
    const clock = own.registry(Clock);
    const runtime = own.registry(ServerRuntime);
    const people = own.get(People, {});
    const sessions = sessionsOf({ host: () => runtime.value.host, things, people });
    const requireRunAllowed = consentOf({ host: () => runtime.value.host, store, sessions, people });

    const personOf = (ctx: Ctx) => (ctx.principal as unknown as { person: PersonId }).person;
    const entriesNow = (ctx: Ctx) => entriesFor({ kind: "person", person: personOf(ctx) }, { store, things, places: book.value }, ctx);
    const find = async ({ params }: PhoneRequest, ctx: Ctx) => (await entriesNow(ctx)).find(({ schedule }) => schedule === params.id);
    /** Schedule `entry` as the person holds it, with what they may do. */
    const open = async ({ workspace, schedule }: Entry, ctx: Ctx) => ctx.get(ScheduleKind.contract, { workspace, thing: schedule as ScheduleId });
    /** What to change something with. The phone may have given up meanwhile, and its person tries again: then nothing new is begun. */
    const allowed = <T>(tick: T | undefined, ctx: Ctx, words = "You may not change this schedule."): T => {
      ctx.abortSignal?.throwIfAborted();
      if (tick === undefined) throw new Refusal(words);
      return tick;
    };
    /** Where the sessions of `runs` are, for the person. */
    const chatsIn = (runs: readonly Run[], ctx: Ctx): Promise<Chats> => sessions.chats(personOf(ctx), runs.flatMap(({ session }) => session ?? []), ctx);
    /** Of those of `runs`, all of `entry`, `away` only what `restoreChat` would give them. */
    const chatsOf = async (entry: Entry, runs: readonly Run[], ctx: Ctx, where?: Chats): Promise<Chats> => {
      const { open: there, away } = where ?? (await chatsIn(runs, ctx));
      const may = runs.some(({ session }) => session !== null && away.has(session)) && withTicks(await open(entry, ctx), "edit") !== undefined;
      return { open: there, away: may ? away : new Set() };
    };
    const again = async (request: PhoneRequest, ctx: Ctx) => {
      const entry = await find(request, ctx);
      return entry && { schedule: summary(entry) };
    };

    const offered = (workspace: WorkspaceId, ctx: Ctx) => modelsAt(runtime.value.host, workspace, ctx);
    const choiceOf = async (workspace: WorkspaceId, body: Json, ctx: Ctx): Promise<ModelChoice | null> => {
      if (typeof body.model !== "string" || body.model === "") return null;
      const found = (await offered(workspace, ctx)).find(({ id }) => id === body.model);
      if (found === undefined) throw new Refusal("This project does not have that model any more. Choose another.");
      return { provider: found.provider, model: found.model, thinking: body.thinkingLevel ?? "medium" } as ModelChoice;
    };
    const whole = async (entry: Entry, ctx: Ctx) => {
      const { definition, workspace } = entry;
      const { model } = definition;
      const named = model === null ? undefined : (await offered(workspace, ctx)).find((each) => each.provider === model.provider && each.model === model.model)?.id;
      return {
        ...summary(entry),
        action: { type: "new_session", workspaceId: workspace, prompt: definition.prompt, ...agentOf(entry), ...(named ? { model: named, thinkingLevel: model?.thinking } : {}) },
      };
    };
    const triggerOf = (value: Json): Trigger => {
      const { type, timeZone } = value;
      if (type === "at") return { type, at: value.at, timeZone };
      if (type === "every") return { type, intervalMs: value.intervalMs, timeZone };
      return { type: "cron", expression: value.expression, timeZone };
    };

    /** Makes a schedule, or answers the one the same person asked for in the same words a moment ago, unless it was changed since. */
    const made = async (workspace: WorkspaceId, name: string, input: Draft, ctx: Ctx): Promise<string> => {
      const person = personOf(ctx);
      const place = await ctx.get(Workspace, { workspace });
      for (let after = ""; ; ) {
        const asked = createHash("sha256").update(JSON.stringify([workspace, name, input, after])).digest("base64url");
        const before = await store.asked({ asked, person }, ctx);
        if (before !== null) {
          const at = book.value?.[before];
          if (at === undefined || (at.name === name && at.workspace === workspace)) return before;
          // Renamed or moved: another one is meant, the first after it.
          after = before;
          continue;
        }
        try {
          return (await allowed(place.makeThing, ctx)({ kind: ScheduleKind.name, name, input: { ...input, asked } }, ctx)).thing;
        } catch (error) {
          // The first try may still be under way, and have made it just now.
          if (ctx.abortSignal?.aborted || (await store.asked({ asked, person }, ctx)) === null) throw error;
        }
      }
    };

    /** Who was told of which move: the app has no place to show it, so the first Resume says it, and the next one resumes. */
    const toldOfMove = new Map<string, { readonly workspace: WorkspaceId; readonly at: number }>();
    const setStatus = (status: Status) => async (request: PhoneRequest, ctx: Ctx) => {
      const entry = await find(request, ctx);
      if (entry === undefined) return undefined;
      const { schedule, place, workspace, definition: { moved } } = entry;
      const { setStatus: set } = allowed(withTicks(await open(entry, ctx), "edit"), ctx);
      const key = `${personOf(ctx)}:${schedule}`;
      const told = toldOfMove.get(key);
      const knows = told?.workspace === workspace;
      if (status === "active" && moved && !(knows && Date.now() - told.at >= DOUBLE_TAP_MS)) {
        if (!knows) toldOfMove.set(key, { workspace, at: Date.now() });
        throw new Refusal(messages.in(undefined)("movedTo", place));
      }
      await set({ status, ...(moved ? { movedTo: workspace } : {}) }, ctx);
      toldOfMove.delete(key);
      return again(request, ctx);
    };

    const routes: Record<string, Route> = {
      "GET /schedules": async ({ query }, ctx) => ({
        schedules: (await entriesNow(ctx))
          .filter(({ definition, workspace }) => (query.get("status") ?? definition.status) === definition.status && (query.get("workspaceId") ?? workspace) === workspace)
          .map(summary),
      }),
      "POST /schedules": async (request, ctx) => {
        const { name, trigger, action } = (await request.json()) as Json;
        if (action?.type !== "new_session") throw new Refusal("In Pi Roam a schedule starts a new session each time.");
        refuseAgent(action, null);
        const workspace = action.workspaceId as WorkspaceId;
        // First whether they may see it: what models it has is told to nobody else.
        await ctx.get(Workspace, { workspace });
        const input = { trigger: triggerOf(trigger), prompt: String(action.prompt ?? ""), model: await choiceOf(workspace, action, ctx) };
        const thing = await made(workspace, String(name).trim(), input, ctx);
        // The book hears of it a moment after its make.
        for (let tries = 0; tries < 50; tries += 1) {
          const found = await again({ ...request, params: { id: thing } }, ctx);
          if (found) return found;
          await sleep(100, ctx);
        }
        throw new Refusal("This takes longer than usual. Open Schedules again to see it.");
      },
      "GET /schedules/calendar": async ({ query }, ctx) => {
        const from = Number(query.get("from"));
        const to = Number(query.get("to"));
        if (!Number.isSafeInteger(from) || !Number.isSafeInteger(to) || to <= from || to - from > MAX_RANGE_MS) throw new Refusal("The range may span at most 62 days.");
        const now = clock.value();
        const entries = new Map((await entriesNow(ctx)).map((entry) => [entry.schedule as string, entry]));
        const named = new Map<string, Json>();
        const name = (entry: Entry, more: Json = {}) => {
          const { schedule, definition } = entry;
          named.set(schedule, { ...named.get(schedule), id: schedule, name: entry.name, status: definition.status, trigger: definition.trigger, action: action(entry), ...more });
        };
        const listed: Json[] = [];
        const { ran, planned } = await calendarOf(entries, { from, to, now, runs: RUNS, times: UPCOMING }, store, ctx);
        const where = await chatsIn(ran.map(({ run }) => run), ctx);
        for (const [schedule, rows] of Map.groupBy(ran, ({ schedule }) => schedule as string)) {
          const entry = entries.get(schedule)!;
          name(entry);
          const runs = rows.map(({ run }) => run);
          const chats = await chatsOf(entry, runs, ctx, where);
          for (const run of runs) listed.push({ scheduleId: schedule, slotKey: slotOf(run, entry.definition.trigger), at: run.at, run: calendarRun(run, chats) });
        }
        for (const { entry, at, more } of planned) {
          name(entry, more ? { upcomingTruncated: true } : {});
          for (const time of at) listed.push({ scheduleId: entry.schedule, slotKey: `${entry.definition.trigger.type}:${time}`, at: time });
        }
        return { from, to, now, schedules: [...named.values()], entries: listed.sort((a, b) => a.at - b.at) };
      },
      "GET /schedules/:id": async (request, ctx) => {
        const entry = await find(request, ctx);
        return entry && { schedule: await whole(entry, ctx) };
      },
      "PATCH /schedules/:id": async (request, ctx) => {
        const entry = await find(request, ctx);
        if (entry === undefined) return undefined;
        const body = (await request.json()) as Json;
        const { definition, workspace }: { definition: Definition; workspace: WorkspaceId } = entry;
        refuseAgent(body.action, definition.agent);
        if (body.action?.workspaceId && body.action.workspaceId !== workspace) throw new Refusal("Move a schedule to another project in Pi Roam on your computer.");
        const version = Number(request.query.get("expectedVersion") ?? definition.version);
        const model: Model = body.action !== undefined && "model" in body.action ? await choiceOf(workspace, body.action, ctx) : definition.model;
        await allowed(withTicks(await open(entry, ctx), "edit"), ctx).change(
          // Its agent, unsaid, stays as it was decided, also one that runs on another provider or can't start now.
          { version, draft: { trigger: body.trigger ? triggerOf(body.trigger) : definition.trigger, prompt: body.action?.prompt ?? definition.prompt, model } },
          ctx,
        );
        if (typeof body.name === "string" && body.name.trim() !== "" && body.name !== entry.name)
          await allowed(withTicks(await ctx.get(Workspace, { workspace }), "rename"), ctx).renameThing({ thing: entry.schedule, name: body.name.trim() }, ctx);
        return again(request, ctx);
      },
      "GET /schedules/:id/runs": async (request, ctx) => {
        const entry = await find(request, ctx);
        if (entry === undefined) return undefined;
        const limit = Math.min(200, Math.max(1, Number(request.query.get("limit")) || 50));
        const newest = await store.newest({ schedule: entry.schedule as ScheduleId, limit }, ctx);
        const chats = await chatsOf(entry, newest, ctx);
        const runs = newest.map((run) => runView(run, entry, chats));
        return { runs: request.query.get("order") === "desc" ? runs : runs.reverse() };
      },
      "POST /schedules/:id/run": async (request, ctx) => {
        const entry = await find(request, ctx);
        if (entry === undefined) return undefined;
        const { requestId, sharing } = (await request.json()) as Json;
        const asked = String(requestId).slice(0, 100);
        const held = await open(entry, ctx);
        const edit = () => allowed(withTicks(held, "edit"), ctx);
        edit();
        // An app from before `sharing` sends none, and is asked nothing, as by an Oppi server.
        if (sharing !== undefined) await requireRunAllowed(request.requireAllowed, { schedule: entry.schedule as ScheduleId, workspace: entry.workspace, request: asked, sharing }, ctx);
        const run = await edit().runNow({ request: asked }, ctx);
        for (const end = Date.now() + SESSION_MS; ; await sleep(100, ctx)) {
          const found = await store.run({ run }, ctx);
          if (found === null) return undefined;
          if (found.run.session !== null || found.run.endedAt !== NO_TIME || Date.now() >= end) return { run: runView(found.run, entry, await chatsOf(entry, [found.run], ctx)) };
        }
      },
      "POST /schedules/:id/runs/:run/open": async (request, ctx) => {
        const entry = await find(request, ctx);
        if (entry === undefined) return undefined;
        const run = request.params.run as RunId;
        const read = async () => {
          const found = await store.run({ run }, ctx);
          if (found === null || found.schedule !== entry.schedule) return undefined;
          return { run: found.run, view: runView(found.run, entry, await chatsOf(entry, [found.run], ctx)) };
        };
        const now = await read();
        const edit = withTicks(await open(entry, ctx), "edit");
        // One that is there may have been brought back by a try that was cut off before it said that it stays.
        if (now?.view.sessionId !== undefined && (edit === undefined || now.run.chat === "kept" || now.run.endedAt === NO_TIME)) return { run: now.view };
        await allowed(edit, ctx, messages.in(undefined)("mayNotRestore")).restoreChat({ run }, ctx);
        return { run: (await read())?.view };
      },
      "POST /schedules/:id/pause": setStatus("paused"),
      "POST /schedules/:id/resume": setStatus("active"),
      "POST /schedules/:id/archive": setStatus("archived"),
      // The app's button says "Restore and Activate".
      "POST /schedules/:id/restore": setStatus("active"),
    };
    own.contribute(PhoneSenders, {
      // What the app shows a run's message as from; its agent only ever reads "Schedules". The name of now, for who may see the schedule.
      names: async ({ session, messages }, ctx) => {
        const runs = messages.filter(({ text }) => isRunText(text));
        const found = runs.length > 0 ? await store.runIn({ session: session as WorkspaceId }, ctx) : null;
        const at = found && book.value?.[found.schedule];
        if (!at || !(await mayRead({ kind: "person", person: personOf(ctx) }, at.workspace, found.schedule, things, ctx))) return {};
        const name = seenOf(at.name);
        return name === "" ? {} : Object.fromEntries(runs.map(({ id }) => [id, { name, symbol: "calendar" }]));
      },
    });
    const all: RoutesOf = { feature: "schedules", routes: Object.fromEntries(Object.entries(routes).map(([name, route]) => [name, worded(route)])) };
    // The app's editor asks for saved agents, which an Oppi plugin from before it took any has no answer for.
    const forOlder: RoutesOf = { ...all, routes: { ...all.routes, "GET /agents": async () => ({ agents: [] }) } };
    const given = own.writable(all);
    own.contribute(PhoneRoutes, given);
    own.onLive(async (ctx) => {
      const { host } = runtime.value;
      const isThere = (registry: typeof PhoneRoutes | typeof PhoneAgents) => host.registry(registry, ctx, { readyTimeout: LOOK_MS }).then(() => true, () => false);
      while (!ctx.abortSignal?.aborted) {
        const takesAgents = await isThere(PhoneAgents);
        const now = !takesAgents && (await isThere(PhoneRoutes)) ? forOlder : all;
        if (now !== given.value) given.set(now);
        if (takesAgents) await sleep(LOOK_MS, ctx);
      }
    });
  });
}
